#Requires -Version 5.1
<#
.SYNOPSIS
    Lightweight process creation, tree termination, and captured execution helpers for tests and gates.
#>

Set-StrictMode -Version Latest

if ((-not (Get-Command 'Join-NativeCommandArgs' -ErrorAction SilentlyContinue)) -or
    (-not (Get-Command 'Format-NativeCommandArgument' -ErrorAction SilentlyContinue))) {
    $_agyPsPrimitivesPath = Join-Path (Split-Path -Parent $PSScriptRoot) 'ps\PsPrimitives.ps1'
    if (-not [System.IO.File]::Exists($_agyPsPrimitivesPath)) {
        throw "Required shared PsPrimitives helper not found: '$_agyPsPrimitivesPath'."
    }
    . $_agyPsPrimitivesPath
    Remove-Variable -Name _agyPsPrimitivesPath -ErrorAction SilentlyContinue
}

function New-AgyProcessStartInfo {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$FilePath,
        [Parameter(Mandatory = $false)][string[]]$Arguments = @(),
        [Parameter(Mandatory = $false)][string]$RawArguments = '',
        [Parameter(Mandatory = $false)][string]$WorkingDirectory = '',
        [Parameter(Mandatory = $false)][AllowNull()][System.Collections.IDictionary]$Environment = $null,
        [Parameter(Mandatory = $false)][switch]$RedirectStandardInput,
        [Parameter(Mandatory = $false)][AllowNull()][System.Text.Encoding]$OutputEncoding = $null
    )

    $effEncoding = if ($null -ne $OutputEncoding) {
        $OutputEncoding
    }
    else {
        New-Object System.Text.UTF8Encoding($false)
    }

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $FilePath
    $psi.Arguments = if (-not [string]::IsNullOrEmpty($RawArguments)) { $RawArguments } else { Join-NativeCommandArgs -Arguments $Arguments }
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardInput = [bool]$RedirectStandardInput
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = $effEncoding
    $psi.StandardErrorEncoding = $effEncoding
    if (-not [string]::IsNullOrWhiteSpace($WorkingDirectory)) {
        $psi.WorkingDirectory = $WorkingDirectory
    }

    if ($null -ne $Environment) {
        foreach ($kv in $Environment.GetEnumerator()) {
            $k = [string]$kv.Key
            if ($null -eq $kv.Value) {
                if ($psi.EnvironmentVariables.ContainsKey($k)) {
                    $psi.EnvironmentVariables.Remove($k)
                }
            }
            else {
                $psi.EnvironmentVariables[$k] = [string]$kv.Value
            }
        }
    }
    return $psi
}

function Stop-ProcessTreeForce {
    param([Parameter(Mandatory = $true)][System.Diagnostics.Process]$Process)

    try {
        if (-not $Process.HasExited) {
            $null = & taskkill.exe /F /T /PID $Process.Id 2>&1
            if (-not $Process.HasExited) {
                try { $Process.Kill() } catch {}
            }
            $null = $Process.WaitForExit(5000)
        }
    }
    catch {}
}

function Invoke-AgyCapturedProcess {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$FilePath,
        [Parameter(Mandatory = $false)][string[]]$Arguments = @(),
        [Parameter(Mandatory = $false)][string]$RawArguments = '',
        [Parameter(Mandatory = $false)][string]$WorkingDirectory = '',
        [Parameter(Mandatory = $false)][AllowNull()][System.Collections.IDictionary]$Environment = $null,
        [Parameter(Mandatory = $false)][int]$TimeoutMs = 240000,
        [Parameter(Mandatory = $false)][AllowNull()][string]$StdIn = $null,
        [Parameter(Mandatory = $false)][AllowNull()][System.Text.Encoding]$OutputEncoding = $null,
        [Parameter(Mandatory = $false)][switch]$ThrowOnTimeout
    )

    $hasStdIn = $PSBoundParameters.ContainsKey('StdIn') -and ($null -ne $StdIn)
    $psiParams = @{
        FilePath              = $FilePath
        Arguments             = $Arguments
        RawArguments          = $RawArguments
        WorkingDirectory      = $WorkingDirectory
        Environment           = $Environment
        RedirectStandardInput = $hasStdIn
    }
    if ($PSBoundParameters.ContainsKey('OutputEncoding') -and ($null -ne $OutputEncoding)) {
        $psiParams['OutputEncoding'] = $OutputEncoding
    }
    $psi = New-AgyProcessStartInfo @psiParams

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $timedOut = $false

    try {
        if (-not $proc.Start()) {
            throw "Failed to start process '$FilePath'."
        }

        $outTask = $proc.StandardOutput.ReadToEndAsync()
        $errTask = $proc.StandardError.ReadToEndAsync()

        if ($hasStdIn) {
            try {
                $stdinBytes = (New-Object System.Text.UTF8Encoding($false)).GetBytes($StdIn)
                if ($stdinBytes.Length -gt 0) {
                    $proc.StandardInput.BaseStream.Write($stdinBytes, 0, $stdinBytes.Length)
                    $proc.StandardInput.BaseStream.Flush()
                }
                $proc.StandardInput.Close()
            }
            catch {}
        }

        if ($TimeoutMs -gt 0) {
            $exited = $proc.WaitForExit($TimeoutMs)
            if (-not $exited) {
                $timedOut = $true
                Stop-ProcessTreeForce -Process $proc
                if ($ThrowOnTimeout) {
                    $partialOut = if ($outTask.Wait(2000)) { $outTask.Result } else { '' }
                    throw ("Process timed out after {0} ms: {1} {2}`nstdout: {3}" -f $TimeoutMs, $psi.FileName, $psi.Arguments, $partialOut)
                }
            }
        }
        else {
            $proc.WaitForExit()
        }

        if (-not $timedOut) {
            $proc.WaitForExit()
        }
        $sw.Stop()

        $stdout = if ($outTask.Wait(2000)) { $outTask.Result } else { '' }
        $stderr = if ($errTask.Wait(2000)) { $errTask.Result } else { '' }
        $exitCode = if ($timedOut) { 124 } else { [int]$proc.ExitCode }

        return [pscustomobject]@{
            ExitCode  = $exitCode
            Stdout    = $stdout
            Stderr    = $stderr
            TimedOut  = $timedOut
            ElapsedMs = $sw.ElapsedMilliseconds
        }
    }
    finally {
        Stop-ProcessTreeForce -Process $proc
        try { $proc.Dispose() } catch {}
    }
}
