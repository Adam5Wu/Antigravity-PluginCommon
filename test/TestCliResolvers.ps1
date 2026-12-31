#Requires -Version 5.1
<#
.SYNOPSIS
    Shared CLI executable and SDK loader discovery helpers for Antigravity test runners.
#>

Set-StrictMode -Version Latest

function Format-NativeCommandArgument {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [AllowEmptyString()]
        [string]$Argument
    )

    if ($Argument.Length -eq 0) {
        return '""'
    }
    if ($Argument -notmatch '[\s"]') {
        return $Argument
    }

    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append('"')
    $backslashCount = 0

    foreach ($ch in $Argument.ToCharArray()) {
        if ($ch -eq '\') {
            $backslashCount++
        }
        elseif ($ch -eq '"') {
            if ($backslashCount -gt 0) {
                [void]$sb.Append('\', $backslashCount * 2)
                $backslashCount = 0
            }
            [void]$sb.Append('\"')
        }
        else {
            if ($backslashCount -gt 0) {
                [void]$sb.Append('\', $backslashCount)
                $backslashCount = 0
            }
            [void]$sb.Append($ch)
        }
    }

    if ($backslashCount -gt 0) {
        [void]$sb.Append('\', $backslashCount * 2)
    }
    [void]$sb.Append('"')
    return $sb.ToString()
}

function Join-NativeCommandArgs {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowEmptyCollection()]
        [AllowNull()]
        [string[]]$Arguments = @()
    )

    if ($null -eq $Arguments -or $Arguments.Count -eq 0) {
        return ''
    }
    $quoted = New-Object System.Collections.Generic.List[string]
    foreach ($arg in $Arguments) {
        $safeArg = if ($null -eq $arg) { '' } else { [string]$arg }
        $quoted.Add((Format-NativeCommandArgument -Argument $safeArg))
    }
    return ($quoted.ToArray() -join ' ')
}

function Resolve-AgyNodeCommand {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [switch]$AllowSystemNodeFallback,

        [Parameter(Mandatory = $false)]
        [switch]$Optional
    )

    if (-not [string]::IsNullOrWhiteSpace($env:AGY_NODE_PATH) -and [System.IO.File]::Exists($env:AGY_NODE_PATH)) {
        return $env:AGY_NODE_PATH
    }

    $agyCmd = Get-Command 'agy-node.cmd' -ErrorAction SilentlyContinue
    if ($null -ne $agyCmd -and (-not [string]::IsNullOrWhiteSpace($agyCmd.Source)) -and [System.IO.File]::Exists($agyCmd.Source)) {
        return $agyCmd.Source
    }

    if (-not [string]::IsNullOrWhiteSpace($env:APPDATA)) {
        $appDataAgy = Join-Path $env:APPDATA 'Antigravity\bin\agy-node.cmd'
        if ([System.IO.File]::Exists($appDataAgy)) {
            return $appDataAgy
        }
    }

    if ($AllowSystemNodeFallback) {
        foreach ($nodeName in @('node.exe', 'node')) {
            $nodeCmd = Get-Command $nodeName -ErrorAction SilentlyContinue
            if ($null -ne $nodeCmd -and (-not [string]::IsNullOrWhiteSpace($nodeCmd.Source)) -and [System.IO.File]::Exists($nodeCmd.Source)) {
                return $nodeCmd.Source
            }
        }
    }

    if ($Optional) {
        return $null
    }
    $fallbackDesc = if ($AllowSystemNodeFallback) { ' or system node' } else { '' }
    throw "agy-node.cmd$fallbackDesc was not found (checked AGY_NODE_PATH, PATH, and APPDATA)."
}

function Resolve-NodeLaunchSpec {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$NodePath
    )

    $ext = [System.IO.Path]::GetExtension($NodePath).ToLowerInvariant()
    if ($ext -in @('.cmd', '.bat') -and [System.IO.File]::Exists($NodePath)) {
        $cmdText = [System.IO.File]::ReadAllText($NodePath)
        $envVars = @{}
        foreach ($m in [regex]::Matches($cmdText, '(?im)^\s*set\s+([A-Za-z_][A-Za-z0-9_]*)=([^\r\n]*)')) {
            $envVars[$m.Groups[1].Value] = $m.Groups[2].Value.Trim()
        }
        $exeMatch = [regex]::Match($cmdText, '(?im)^\s*(?:"([^"]+\.exe)"|([^\s"]+\.exe))\s+%\*')
        if ($exeMatch.Success) {
            $candidate = if ($exeMatch.Groups[1].Success) { $exeMatch.Groups[1].Value } else { $exeMatch.Groups[2].Value }
            if ([System.IO.File]::Exists($candidate)) {
                return [pscustomobject]@{
                    FilePath = $candidate
                    UseCmd   = $false
                    CmdPath  = $NodePath
                    Env      = $envVars
                }
            }
        }
        return [pscustomobject]@{
            FilePath = 'cmd.exe'
            UseCmd   = $true
            CmdPath  = $NodePath
            Env      = @{}
        }
    }

    return [pscustomobject]@{
        FilePath = $NodePath
        UseCmd   = $false
        CmdPath  = $NodePath
        Env      = @{}
    }
}

function Resolve-SidecarSdkLoaderUri {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [switch]$Optional
    )

    $candidates = New-Object System.Collections.Generic.List[string]
    if (-not [string]::IsNullOrWhiteSpace($env:SIDECAR_SDK_LOADER)) {
        $candidates.Add($env:SIDECAR_SDK_LOADER)
    }
    if (-not [string]::IsNullOrWhiteSpace($env:ANTIGRAVITY_APP_DATA_DIR)) {
        $candidates.Add((Join-Path $env:ANTIGRAVITY_APP_DATA_DIR 'lib\node_modules\sidecar_sdk\register_loader.js'))
    }
    $candidates.Add((Join-Path $HOME '.gemini\antigravity\lib\node_modules\sidecar_sdk\register_loader.js'))

    foreach ($lp in $candidates) {
        if (-not [string]::IsNullOrWhiteSpace($lp) -and [System.IO.File]::Exists($lp)) {
            return ([System.Uri]$lp).AbsoluteUri
        }
    }

    if ($Optional) {
        return $null
    }
    throw 'sidecar_sdk register_loader.js was not found (checked SIDECAR_SDK_LOADER, ANTIGRAVITY_APP_DATA_DIR, and standard user path).'
}

function Resolve-SidecarSdkLoaderOrMockUri {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$RepoRoot,

        [Parameter(Mandatory = $false)]
        [switch]$ForceMock
    )

    if (-not $ForceMock) {
        $hostUri = Resolve-SidecarSdkLoaderUri -Optional
        if (-not [string]::IsNullOrWhiteSpace($hostUri)) {
            return $hostUri
        }
    }

    $candidates = @(
        (Join-Path $RepoRoot 'shared\test\mockSidecarLoader.mjs'),
        (Join-Path $RepoRoot 'test\mockSidecarLoader.mjs')
    )
    foreach ($cand in $candidates) {
        if ([System.IO.File]::Exists($cand)) {
            return ([System.Uri]$cand).AbsoluteUri
        }
    }
    throw "Neither host sidecar_sdk nor mockSidecarLoader.mjs was found under '$RepoRoot'."
}

function Resolve-ChromiumCommand {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [switch]$Optional
    )

    foreach ($envName in @('ANTIGRAVITY_TEST_BROWSER', 'CHROME_BIN', 'CHROME_PATH')) {
        $val = [System.Environment]::GetEnvironmentVariable($envName, 'Process')
        if (-not [string]::IsNullOrWhiteSpace($val) -and [System.IO.File]::Exists($val)) {
            return $val
        }
    }

    $candidates = New-Object System.Collections.Generic.List[string]
    $pf = if (-not [string]::IsNullOrWhiteSpace($env:ProgramFiles)) { $env:ProgramFiles } else { 'C:\Program Files' }
    $pf86Var = [System.Environment]::GetEnvironmentVariable('ProgramFiles(x86)', 'Process')
    $pf86 = if (-not [string]::IsNullOrWhiteSpace($pf86Var)) { $pf86Var } else { 'C:\Program Files (x86)' }

    $candidates.Add((Join-Path $pf 'Google\Chrome\Application\chrome.exe'))
    $candidates.Add((Join-Path $pf86 'Google\Chrome\Application\chrome.exe'))
    if (-not [string]::IsNullOrWhiteSpace($env:LOCALAPPDATA)) {
        $candidates.Add((Join-Path $env:LOCALAPPDATA 'Google\Chrome\Application\chrome.exe'))
    }
    $candidates.Add((Join-Path $pf86 'Microsoft\Edge\Application\msedge.exe'))
    $candidates.Add((Join-Path $pf 'Microsoft\Edge\Application\msedge.exe'))

    foreach ($cand in $candidates) {
        if ([System.IO.File]::Exists($cand)) {
            return $cand
        }
    }

    foreach ($cmdName in @('chrome.exe', 'msedge.exe', 'google-chrome', 'chromium', 'chromium-browser', 'microsoft-edge')) {
        $cmd = Get-Command $cmdName -ErrorAction SilentlyContinue
        if ($null -ne $cmd -and (-not [string]::IsNullOrWhiteSpace($cmd.Source)) -and [System.IO.File]::Exists($cmd.Source)) {
            return $cmd.Source
        }
    }

    if ($Optional) {
        return $null
    }
    throw 'No Chromium/Chrome/Edge executable found (checked ANTIGRAVITY_TEST_BROWSER, CHROME_BIN, CHROME_PATH, standard install paths, and PATH).'
}

function Get-PythonToolCandidates {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowEmptyCollection()]
        [AllowNull()]
        [string[]]$ExtraEnvVars = @(),

        [Parameter(Mandatory = $false)]
        [AllowEmptyCollection()]
        [AllowNull()]
        [string[]]$ExtraCandidates = @()
    )

    $candidates = New-Object System.Collections.Generic.List[string]
    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)

    $addCand = {
        param([string]$PathValue)
        if (-not [string]::IsNullOrWhiteSpace($PathValue) -and $seen.Add($PathValue)) {
            $candidates.Add($PathValue)
        }
    }

    if (-not [string]::IsNullOrWhiteSpace($env:AGY_PYTHON_PATH)) {
        & $addCand $env:AGY_PYTHON_PATH
    }
    foreach ($ev in @($ExtraEnvVars)) {
        if ([string]::IsNullOrWhiteSpace($ev)) { continue }
        $evVal = [System.Environment]::GetEnvironmentVariable($ev.Trim(), 'Process')
        if (-not [string]::IsNullOrWhiteSpace($evVal)) {
            & $addCand $evVal
        }
    }
    foreach ($ec in @($ExtraCandidates)) {
        if (-not [string]::IsNullOrWhiteSpace($ec)) {
            & $addCand $ec
        }
    }

    $uvPythonRoots = New-Object System.Collections.Generic.List[string]
    if (-not [string]::IsNullOrWhiteSpace($env:APPDATA)) {
        $uvPythonRoots.Add((Join-Path $env:APPDATA 'uv\python'))
    }
    if (-not [string]::IsNullOrWhiteSpace($env:USERPROFILE)) {
        $uvPythonRoots.Add((Join-Path $env:USERPROFILE 'scoop\persist\uv\python\versions'))
    }
    foreach ($uvPyRoot in $uvPythonRoots) {
        if ([System.IO.Directory]::Exists($uvPyRoot)) {
            foreach ($pyExe in @(Get-ChildItem -LiteralPath $uvPyRoot -Filter 'python.exe' -Recurse -File -ErrorAction SilentlyContinue)) {
                & $addCand $pyExe.FullName
            }
        }
    }

    foreach ($cmdName in @('python.exe', 'python', 'py')) {
        $cmd = Get-Command $cmdName -ErrorAction SilentlyContinue
        if ($null -ne $cmd -and (-not [string]::IsNullOrWhiteSpace($cmd.Source))) {
            & $addCand $cmd.Source
        }
    }

    return [string[]]@($candidates.ToArray())
}

function Resolve-PythonToolCommand {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [switch]$Optional,

        [Parameter(Mandatory = $false)]
        [string]$RequireModule = '',

        [Parameter(Mandatory = $false)]
        [AllowEmptyCollection()]
        [AllowNull()]
        [string[]]$ExtraEnvVars = @(),

        [Parameter(Mandatory = $false)]
        [AllowEmptyCollection()]
        [AllowNull()]
        [string[]]$ExtraCandidates = @()
    )

    $needsModule = -not [string]::IsNullOrWhiteSpace($RequireModule)
    foreach ($c in @(Get-PythonToolCandidates -ExtraEnvVars $ExtraEnvVars -ExtraCandidates $ExtraCandidates)) {
        if ([string]::IsNullOrWhiteSpace($c) -or (-not [System.IO.File]::Exists($c))) {
            continue
        }
        if (-not $needsModule) {
            return $c
        }

        $prevEap = $ErrorActionPreference
        try {
            $ErrorActionPreference = 'Continue'
            $global:LASTEXITCODE = 0
            $null = & $c -B -c "import $RequireModule" 2>$null
            if ($null -eq $LASTEXITCODE -or [int]$LASTEXITCODE -eq 0) {
                return $c
            }
        }
        catch {}
        finally {
            $ErrorActionPreference = $prevEap
        }
    }

    if ($Optional) {
        return $null
    }

    $checkedSources = New-Object System.Collections.Generic.List[string]
    $checkedSources.Add('AGY_PYTHON_PATH')
    foreach ($ev in @($ExtraEnvVars)) {
        if (-not [string]::IsNullOrWhiteSpace($ev)) {
            $checkedSources.Add($ev.Trim())
        }
    }
    $hasExtraCandidates = $false
    foreach ($ec in @($ExtraCandidates)) {
        if (-not [string]::IsNullOrWhiteSpace($ec)) {
            $hasExtraCandidates = $true
            break
        }
    }
    if ($hasExtraCandidates) {
        $checkedSources.Add('extra candidates')
    }
    $checkedSources.Add('uv Python')
    $checkedSources.Add('PATH')
    $checkedDesc = if ($checkedSources.Count -gt 1) {
        (($checkedSources.GetRange(0, $checkedSources.Count - 1) -join ', ') + ', and ' + $checkedSources[$checkedSources.Count - 1])
    }
    else {
        $checkedSources[0]
    }

    if ($needsModule) {
        throw "No Python executable with module '$RequireModule' found (checked $checkedDesc)."
    }
    throw "No Python executable found (checked $checkedDesc)."
}

function Resolve-RuffCommand {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [switch]$Optional
    )

    if (-not [string]::IsNullOrWhiteSpace($env:RUFF_PATH) -and [System.IO.File]::Exists($env:RUFF_PATH)) {
        return $env:RUFF_PATH
    }
    foreach ($cmdName in @('ruff.exe', 'ruff')) {
        $cmd = Get-Command $cmdName -ErrorAction SilentlyContinue
        if ($null -ne $cmd -and (-not [string]::IsNullOrWhiteSpace($cmd.Source)) -and [System.IO.File]::Exists($cmd.Source)) {
            return $cmd.Source
        }
    }
    $scoopRuff = Join-Path $HOME 'scoop\shims\ruff.exe'
    if ([System.IO.File]::Exists($scoopRuff)) {
        return $scoopRuff
    }
    if ($Optional) {
        return $null
    }
    throw 'ruff executable was not found (checked RUFF_PATH, PATH, and Scoop shims).'
}

function Resolve-EslintCommand {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [switch]$Optional,

        [Parameter(Mandatory = $false)]
        [string]$EslintPath = ''
    )

    if (-not [string]::IsNullOrWhiteSpace($EslintPath) -and [System.IO.File]::Exists($EslintPath)) {
        return $EslintPath
    }
    foreach ($cand in @('eslint.cmd', 'eslint.exe', 'eslint')) {
        $found = Get-Command $cand -ErrorAction SilentlyContinue
        if ($null -ne $found -and (-not [string]::IsNullOrWhiteSpace($found.Source)) -and [System.IO.File]::Exists($found.Source)) {
            return $found.Source
        }
    }
    if (-not [string]::IsNullOrWhiteSpace($env:RUNNER_TEMP)) {
        $runnerEslint = Join-Path $env:RUNNER_TEMP 'eslint-runner\node_modules\.bin\eslint.cmd'
        if ([System.IO.File]::Exists($runnerEslint)) {
            return $runnerEslint
        }
    }
    if ($Optional) {
        return $null
    }
    throw 'eslint command was not found on PATH.'
}

function Invoke-NodeEslint {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$ConfigPath,

        [Parameter(Mandatory = $false)]
        [string[]]$Targets = @('.'),

        [Parameter(Mandatory = $false)]
        [string]$WorkingDirectory = '',

        [Parameter(Mandatory = $false)]
        [string]$EslintPath = ''
    )

    $eslintCmd = Resolve-EslintCommand -EslintPath $EslintPath

    $pushed = $false
    if (-not [string]::IsNullOrWhiteSpace($WorkingDirectory)) {
        Push-Location -LiteralPath $WorkingDirectory
        $pushed = $true
    }
    try {
        $prevEap = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try {
            $global:LASTEXITCODE = 0
            $argsList = @('--config', $ConfigPath, '--no-error-on-unmatched-pattern') + $Targets
            & $eslintCmd @argsList
            $ec = if ($null -ne $LASTEXITCODE) { [int]$LASTEXITCODE } else { 0 }
        }
        finally {
            $ErrorActionPreference = $prevEap
        }
        return $ec
    }
    finally {
        if ($pushed) { Pop-Location }
    }
}
