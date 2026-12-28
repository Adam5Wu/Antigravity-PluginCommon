#Requires -Version 5.1
<#
.SYNOPSIS
    Shared parallel/sequential process test runner with LPT scheduling, bounded MaxWorkers,
    taskkill /F /T cleanup, drive-quota leasing, and unified PASS/FAIL/SKIP reporting.
#>

Set-StrictMode -Version Latest

. (Join-Path $PSScriptRoot 'TestCliResolvers.ps1')
. (Join-Path $PSScriptRoot 'TestOrder.ps1')
. (Join-Path $PSScriptRoot 'TestPerfBudget.ps1')

$script:TestRunnerRamScratchPath = Join-Path (Split-Path -Parent $PSScriptRoot) 'ps\TestRamScratch.ps1'
if ([System.IO.File]::Exists($script:TestRunnerRamScratchPath)) {
    . $script:TestRunnerRamScratchPath
}

function Get-RunnerPropValue {
    param(
        [AllowNull()][object]$Object,
        [Parameter(Mandatory = $true)][string]$Name,
        [AllowNull()][object]$DefaultValue = $null
    )

    if ($null -eq $Object) { return $DefaultValue }
    if ($Object -is [System.Collections.IDictionary]) {
        if ($Object.Contains($Name)) { return $Object[$Name] }
        return $DefaultValue
    }
    $prop = $Object.PSObject.Properties[$Name]
    if ($null -ne $prop) { return $prop.Value }
    return $DefaultValue
}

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

function New-AgyProcessStartInfo {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$FilePath,
        [Parameter(Mandatory = $false)][string[]]$Arguments = @(),
        [Parameter(Mandatory = $false)][string]$RawArguments = '',
        [Parameter(Mandatory = $false)][string]$WorkingDirectory = '',
        [Parameter(Mandatory = $false)][AllowNull()][System.Collections.IDictionary]$Environment = $null,
        [Parameter(Mandatory = $false)][switch]$RedirectStandardInput
    )

    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $FilePath
    $psi.Arguments = if (-not [string]::IsNullOrEmpty($RawArguments)) { $RawArguments } else { Join-NativeCommandArgs -Arguments $Arguments }
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardInput = [bool]$RedirectStandardInput
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = $utf8NoBom
    $psi.StandardErrorEncoding = $utf8NoBom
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
        [Parameter(Mandatory = $false)][string]$StdIn = $null
    )

    $psi = New-AgyProcessStartInfo `
        -FilePath $FilePath `
        -Arguments $Arguments `
        -RawArguments $RawArguments `
        -WorkingDirectory $WorkingDirectory `
        -Environment $Environment `
        -RedirectStandardInput:($null -ne $StdIn)

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $timedOut = $false

    try {
        if (-not $proc.Start()) {
            throw "Failed to start process '$FilePath'."
        }
        if ($null -ne $StdIn) {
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

        $outTask = $proc.StandardOutput.ReadToEndAsync()
        $errTask = $proc.StandardError.ReadToEndAsync()

        if ($TimeoutMs -gt 0) {
            $exited = $proc.WaitForExit($TimeoutMs)
            if (-not $exited) {
                $timedOut = $true
                Stop-ProcessTreeForce -Process $proc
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

function Resolve-SelectedTestSuites {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][object[]]$Suites,
        [Parameter(Mandatory = $false)][string[]]$Only = @(),
        [Parameter(Mandatory = $false)][hashtable]$AliasMap = @{},
        [Parameter(Mandatory = $false)][string[]]$ExcludeNames = @(),
        [Parameter(Mandatory = $false)][switch]$CiOnly
    )

    $onlyTokens = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($item in @($Only)) {
        if ([string]::IsNullOrWhiteSpace([string]$item)) { continue }
        foreach ($part in ([string]$item -split ',')) {
            $trimmed = $part.Trim()
            if ([string]::IsNullOrWhiteSpace($trimmed)) { continue }
            if ($AliasMap.ContainsKey($trimmed)) {
                foreach ($aliasTarget in @($AliasMap[$trimmed])) {
                    [void]$onlyTokens.Add([string]$aliasTarget)
                }
            }
            else {
                [void]$onlyTokens.Add($trimmed)
            }
        }
    }

    $excludeSet = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($ex in @($ExcludeNames)) {
        if (-not [string]::IsNullOrWhiteSpace($ex)) {
            [void]$excludeSet.Add($ex.Trim())
        }
    }

    $selected = New-Object System.Collections.Generic.List[object]
    foreach ($suite in $Suites) {
        $name = [string](Get-RunnerPropValue $suite 'Name' '')
        if ([string]::IsNullOrWhiteSpace($name)) {
            throw 'Each suite entry must define a non-empty Name.'
        }
        if ($excludeSet.Contains($name)) { continue }

        $ciSafe = [bool](Get-RunnerPropValue $suite 'CiSafe' $true)
        if ($CiOnly -and (-not $ciSafe)) { continue }

        if ($onlyTokens.Count -gt 0) {
            $group = [string](Get-RunnerPropValue $suite 'Group' '')
            $suitePath = [string](Get-RunnerPropValue $suite 'Path' '')
            $stem = if (-not [string]::IsNullOrWhiteSpace($suitePath)) { [System.IO.Path]::GetFileNameWithoutExtension($suitePath) } else { '' }
            $fileName = if (-not [string]::IsNullOrWhiteSpace($suitePath)) { [System.IO.Path]::GetFileName($suitePath) } else { '' }

            $matched = $onlyTokens.Contains($name) -or
                (-not [string]::IsNullOrWhiteSpace($group) -and $onlyTokens.Contains($group)) -or
                (-not [string]::IsNullOrWhiteSpace($stem) -and $onlyTokens.Contains($stem)) -or
                (-not [string]::IsNullOrWhiteSpace($fileName) -and $onlyTokens.Contains($fileName))
            if (-not $matched) { continue }
        }

        $selected.Add($suite)
    }

    if ($selected.Count -eq 0) {
        $avail = (@($Suites | ForEach-Object { [string](Get-RunnerPropValue $_ 'Name' '') }) -join ', ')
        throw "No suites matched filters (-Only '$($Only -join ', ')', -CiOnly:$CiOnly). Available: $avail"
    }

    return ,($selected.ToArray())
}

function Resolve-DefaultSuiteLaunchSpec {
    param(
        [Parameter(Mandatory = $true)][object]$Suite,
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [Parameter(Mandatory = $true)][bool]$CiOnly,
        [Parameter(Mandatory = $false)][AllowNull()][scriptblock]$CustomResolver = $null,
        [Parameter(Mandatory = $false)][hashtable]$Context = @{}
    )

    $name = [string](Get-RunnerPropValue $Suite 'Name' '')
    $suitePath = [string](Get-RunnerPropValue $Suite 'Path' '')
    $timeoutMs = [int](Get-RunnerPropValue $Suite 'TimeoutMs' 240000)

    if ($null -ne $CustomResolver) {
        $custom = & $CustomResolver $Suite $Context
        if ($null -ne $custom) {
            return $custom
        }
    }

    $skipReason = [string](Get-RunnerPropValue $Suite 'SkipReason' '')
    if (-not [string]::IsNullOrWhiteSpace($skipReason)) {
        return [pscustomobject]@{ SkipReason = $skipReason }
    }

    $explicitFilePath = [string](Get-RunnerPropValue $Suite 'FilePath' '')
    $kind = [string](Get-RunnerPropValue $Suite 'Kind' '')
    if ([string]::IsNullOrWhiteSpace($kind)) {
        if (-not [string]::IsNullOrWhiteSpace($explicitFilePath)) {
            $kind = 'custom'
        }
        elseif (-not [string]::IsNullOrWhiteSpace($suitePath)) {
            $ext = [System.IO.Path]::GetExtension($suitePath).ToLowerInvariant()
            $kind = switch ($ext) {
                '.ps1' { 'ps1' }
                '.mjs' { 'mjs' }
                '.js'  { 'mjs' }
                '.py'  { 'py' }
                default { 'custom' }
            }
        }
    }

    $extraEnv = @{}
    $suiteEnv = Get-RunnerPropValue $Suite 'Environment' $null
    if ($suiteEnv -is [System.Collections.IDictionary]) {
        foreach ($ek in $suiteEnv.Keys) {
            $extraEnv[[string]$ek] = $suiteEnv[$ek]
        }
    }

    $workDir = [string](Get-RunnerPropValue $Suite 'WorkingDirectory' $RepoRoot)
    $suiteArgs = [string[]]@(Get-RunnerPropValue $Suite 'Arguments' @())

    if ($kind -eq 'custom') {
        if ([string]::IsNullOrWhiteSpace($explicitFilePath)) {
            throw "Custom suite '$name' must specify FilePath."
        }
        return [pscustomobject]@{
            FilePath         = $explicitFilePath
            Arguments        = $suiteArgs
            RawArguments     = [string](Get-RunnerPropValue $Suite 'RawArguments' '')
            WorkingDirectory = $workDir
            Environment      = $extraEnv
            TimeoutMs        = $timeoutMs
            SkipReason       = ''
        }
    }

    if ([string]::IsNullOrWhiteSpace($suitePath) -or (-not [System.IO.File]::Exists($suitePath))) {
        throw "Test file not found for suite '$name': '$suitePath'"
    }

    if ($kind -eq 'ps1') {
        $psExe = Join-Path $PSHOME 'powershell.exe'
        $psArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $suitePath) + $suiteArgs
        if ([bool](Get-RunnerPropValue $Suite 'ForwardCiOnly' $false) -and $CiOnly) {
            $psArgs += '-CiOnly'
        }
        return [pscustomobject]@{
            FilePath         = $psExe
            Arguments        = $psArgs
            RawArguments     = ''
            WorkingDirectory = $workDir
            Environment      = $extraEnv
            TimeoutMs        = $timeoutMs
            SkipReason       = ''
        }
    }

    if ($kind -eq 'mjs') {
        $requiresBrowser = [bool](Get-RunnerPropValue $Suite 'RequiresBrowser' $false)
        if ($requiresBrowser) {
            $browserExe = Resolve-ChromiumCommand -Optional
            if ([string]::IsNullOrWhiteSpace($browserExe)) {
                if ($CiOnly -or $env:CI -eq 'true' -or $env:GITHUB_ACTIONS -eq 'true') {
                    throw "No Chromium/Chrome/Edge executable found for $name in CI."
                }
                return [pscustomobject]@{ SkipReason = 'no local Chromium/Chrome/Edge executable found' }
            }
            $extraEnv['ANTIGRAVITY_TEST_BROWSER'] = $browserExe
            if ($CiOnly -or $env:CI -eq 'true' -or $env:GITHUB_ACTIONS -eq 'true') {
                $extraEnv['AGY_BROWSER_REQUIRED'] = '1'
            }
            if (-not [string]::IsNullOrWhiteSpace($env:AGY_BROWSER_ARTIFACT_DIR)) {
                $extraEnv['AGY_BROWSER_ARTIFACT_DIR'] = $env:AGY_BROWSER_ARTIFACT_DIR
            }
        }

        $nodeCmd = Resolve-AgyNodeCommand -AllowSystemNodeFallback
        $launch = Resolve-NodeLaunchSpec -NodePath $nodeCmd
        foreach ($lk in $launch.Env.Keys) {
            if (-not $extraEnv.ContainsKey($lk)) {
                $extraEnv[$lk] = $launch.Env[$lk]
            }
        }

        $nodeArgs = New-Object System.Collections.Generic.List[string]
        foreach ($na in @(Get-RunnerPropValue $Suite 'NodeArgs' @())) {
            $nodeArgs.Add([string]$na)
        }
        if ([bool](Get-RunnerPropValue $Suite 'UseSidecarLoader' $false)) {
            $loaderUri = Resolve-SidecarSdkLoaderOrMockUri -RepoRoot $RepoRoot -ForceMock:$CiOnly
            $nodeArgs.Add("--import=$loaderUri")
        }
        if ([bool](Get-RunnerPropValue $Suite 'ExposeHostLoaderEnv' $false) -and (-not $CiOnly)) {
            $hostLoader = Resolve-SidecarSdkLoaderUri -Optional
            if (-not [string]::IsNullOrWhiteSpace($hostLoader)) {
                $extraEnv['AGY_HOST_SIDECAR_SDK_LOADER'] = $hostLoader
            }
        }
        if (-not [bool](Get-RunnerPropValue $Suite 'OmitNodeTestFlag' $false)) {
            $nodeArgs.Add('--test')
        }
        $nodeArgs.Add($suitePath)
        foreach ($sa in $suiteArgs) {
            $nodeArgs.Add([string]$sa)
        }

        $rawArgs = ''
        $filePath = $launch.FilePath
        $finalArgs = @($nodeArgs.ToArray())
        if ($launch.UseCmd) {
            $filePath = 'cmd.exe'
            $rawArgs = '/d /c "' + (Join-NativeCommandArgs -Arguments (@($launch.CmdPath) + $finalArgs)) + '"'
            $finalArgs = @()
        }

        return [pscustomobject]@{
            FilePath         = $filePath
            Arguments        = $finalArgs
            RawArguments     = $rawArgs
            WorkingDirectory = $workDir
            Environment      = $extraEnv
            TimeoutMs        = $timeoutMs
            SkipReason       = ''
        }
    }

    if ($kind -eq 'py') {
        $pyExe = Resolve-PythonToolCommand
        $pyArgs = New-Object System.Collections.Generic.List[string]
        $pyArgs.Add('-B')
        $useDirect = [bool](Get-RunnerPropValue $Suite 'DirectPython' $false)
        if (-not $useDirect) {
            $orderPy = Join-Path $PSScriptRoot 'test_order.py'
            if (-not [System.IO.File]::Exists($orderPy)) {
                throw "Missing test_order.py at '$orderPy'."
            }
            $pyArgs.Add($orderPy)
            $pyArgs.Add('-v')
        }
        $targetArg = [string](Get-RunnerPropValue $Suite 'PythonTarget' $suitePath)
        $pyArgs.Add($targetArg)
        foreach ($sa in $suiteArgs) {
            $pyArgs.Add([string]$sa)
        }
        return [pscustomobject]@{
            FilePath         = $pyExe
            Arguments        = @($pyArgs.ToArray())
            RawArguments     = ''
            WorkingDirectory = $workDir
            Environment      = $extraEnv
            TimeoutMs        = $timeoutMs
            SkipReason       = ''
        }
    }

    throw "Unsupported suite Kind '$kind' for '$name'."
}

function Get-SuiteOutcomeStatus {
    param(
        [Parameter(Mandatory = $true)][int]$ExitCode,
        [Parameter(Mandatory = $false)][string]$OutputText = ''
    )

    if ($ExitCode -ne 0) {
        return 'FAIL'
    }

    $sawSkip = $false
    $sawPassOrFail = $false
    $nodeTests = -1
    $nodePass = -1
    $nodeFail = -1
    $nodeSkipped = -1

    if (-not [string]::IsNullOrEmpty($OutputText)) {
        foreach ($line in ($OutputText -split "\r?\n")) {
            $trim = $line.Trim()
            if ($trim -match '^(?:\[SKIP\]|SKIP:)') { $sawSkip = $true }
            if ($trim -match '^\[(?:PASS|FAIL)\]') { $sawPassOrFail = $true }
            if ($trim -match '^# tests (\d+)$') { $nodeTests = [int]$Matches[1] }
            elseif ($trim -match '^# pass (\d+)$') { $nodePass = [int]$Matches[1] }
            elseif ($trim -match '^# fail (\d+)$') { $nodeFail = [int]$Matches[1] }
            elseif ($trim -match '^# skipped (\d+)$') { $nodeSkipped = [int]$Matches[1] }
        }
    }

    if ($sawSkip -and (-not $sawPassOrFail)) {
        return 'SKIP'
    }
    if ($nodeTests -gt 0 -and $nodeSkipped -eq $nodeTests -and $nodePass -eq 0 -and $nodeFail -eq 0) {
        return 'SKIP'
    }
    return 'PASS'
}

function Invoke-AgyTestSuiteMatrix {
    [CmdletBinding(PositionalBinding = $false)]
    param(
        [Parameter(Mandatory = $true)][object[]]$Suites,
        [Parameter(Mandatory = $true)][string]$ProjectName,
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [Parameter(Mandatory = $false)][string[]]$Only = @(),
        [Parameter(Mandatory = $false)][hashtable]$AliasMap = @{},
        [Parameter(Mandatory = $false)][string[]]$ExcludeNames = @(),
        [Parameter(Mandatory = $false)][Alias('Serial')][switch]$Sequential,
        [Parameter(Mandatory = $false)][ValidateSet('shuffle', 'reverse', 'canonical')][string]$Order = 'shuffle',
        [Parameter(Mandatory = $false)][switch]$OrderExplicit,
        [Parameter(Mandatory = $false)][Nullable[int]]$OrderSeed = $null,
        [Parameter(Mandatory = $false)][switch]$SeedExplicit,
        [Parameter(Mandatory = $false)][switch]$NoRamTemp,
        [Parameter(Mandatory = $false)][switch]$SkipRamScratch,
        [Parameter(Mandatory = $false)][string]$JsonReport = '',
        [Parameter(Mandatory = $false)][switch]$QuietPass,
        [Parameter(Mandatory = $false)][switch]$CiOnly,
        [Parameter(Mandatory = $false)][int]$MaxWorkers = 0,
        [Parameter(Mandatory = $false)][string]$OrderSalt = 'runner-outer',
        [Parameter(Mandatory = $false)][double]$SuiteBudgetSeconds = 60.0,
        [Parameter(Mandatory = $false)][double]$TotalBudgetSeconds = 180.0,
        [Parameter(Mandatory = $false)][double]$MinParallelUtilization = 0.85,
        [Parameter(Mandatory = $false)][switch]$FailFast,
        [Parameter(Mandatory = $false)][string[]]$DrivePool = @(),
        [Parameter(Mandatory = $false)][string]$DrivePoolEnvVar = 'CRB_TEST_DRIVE_POOL',
        [Parameter(Mandatory = $false)][AllowNull()][scriptblock]$ResolveSuiteCommand = $null,
        [Parameter(Mandatory = $false)][AllowNull()][scriptblock]$OnBeforeRun = $null,
        [Parameter(Mandatory = $false)][AllowNull()][scriptblock]$OnSuiteComplete = $null
    )

    $selectedSuites = Resolve-SelectedTestSuites `
        -Suites $Suites `
        -Only $Only `
        -AliasMap $AliasMap `
        -ExcludeNames $ExcludeNames `
        -CiOnly:$CiOnly

    $savedOrder = [System.Environment]::GetEnvironmentVariable('AGY_TEST_ORDER', 'Process')
    $savedSeed = [System.Environment]::GetEnvironmentVariable('AGY_TEST_SEED', 'Process')
    $savedModCache = [System.Environment]::GetEnvironmentVariable('PSModuleAnalysisCachePath', 'Process')
    $savedDrivePool = if (-not [string]::IsNullOrWhiteSpace($DrivePoolEnvVar)) { [System.Environment]::GetEnvironmentVariable($DrivePoolEnvVar, 'Process') } else { $null }
    $savedBrowser = [System.Environment]::GetEnvironmentVariable('ANTIGRAVITY_TEST_BROWSER', 'Process')

    $ramScratch = $null
    $orderCfg = $null
    $results = New-Object System.Collections.Generic.List[object]
    $runningWorkers = New-Object System.Collections.Generic.List[object]
    $slotCacheDirs = New-Object System.Collections.Generic.List[string]
    $parallelWorkersUsed = 1
    $overallSw = [System.Diagnostics.Stopwatch]::StartNew()

    try {
        $orderCfg = Resolve-TestOrderConfig `
            -Order $Order `
            -OrderExplicit:$OrderExplicit `
            -OrderSeed $OrderSeed `
            -SeedExplicit:$SeedExplicit `
            -Quiet:$QuietPass

        if ((-not $SkipRamScratch) -and (Get-Command 'Enter-TestRamScratch' -ErrorAction SilentlyContinue)) {
            $ramScratch = Enter-TestRamScratch `
                -ProjectName $ProjectName `
                -NoRamTemp:($NoRamTemp -or $CiOnly) `
                -Quiet:$QuietPass
        }

        $context = @{
            RepoRoot   = $RepoRoot
            CiOnly     = [bool]$CiOnly
            QuietPass  = [bool]$QuietPass
            OrderCfg   = $orderCfg
            RamScratch = $ramScratch
            Selected   = $selectedSuites
        }

        if ($null -ne $OnBeforeRun) {
            & $OnBeforeRun $context
        }

        $freeDrives = New-Object System.Collections.Generic.List[string]
        foreach ($d in @($DrivePool)) {
            if (-not [string]::IsNullOrWhiteSpace($d)) {
                $freeDrives.Add($d.Trim().ToUpperInvariant())
            }
        }

        $maxDriveQuota = 0
        foreach ($s in $selectedSuites) {
            $dq = [int](Get-RunnerPropValue $s 'DriveQuota' 0)
            if ($dq -gt $maxDriveQuota) { $maxDriveQuota = $dq }
        }
        if ($maxDriveQuota -gt 0 -and $freeDrives.Count -lt $maxDriveQuota) {
            throw "Insufficient drive pool letters ($($freeDrives.Count) available) for maximum required DriveQuota ($maxDriveQuota)."
        }

        $runId = [Guid]::NewGuid().ToString('N').Substring(0, 8)
        $tempRoot = [System.IO.Path]::GetTempPath()
        $useParallel = (-not $Sequential) -and ($selectedSuites.Count -gt 1)

        $parallelQueue = New-Object System.Collections.Generic.List[object]
        $serialQueue = New-Object System.Collections.Generic.List[object]

        if ($useParallel) {
            $parList = New-Object System.Collections.Generic.List[object]
            $serList = New-Object System.Collections.Generic.List[object]
            foreach ($s in $selectedSuites) {
                if ([bool](Get-RunnerPropValue $s 'SerialOnly' $false)) {
                    $serList.Add($s)
                }
                else {
                    $parList.Add($s)
                }
            }
            foreach ($item in @($parList | Sort-Object -Property @{ Expression = { -[double](Get-RunnerPropValue $_ 'Weight' 0) } })) {
                $parallelQueue.Add($item)
            }
            if ($serList.Count -gt 0) {
                $orderedSerial = Get-OrderedTestItems -Items @($serList.ToArray()) -Mode $orderCfg.Mode -Seed $orderCfg.Seed -Salt "$OrderSalt-serial" -Quiet
                foreach ($item in $orderedSerial) {
                    $serialQueue.Add($item)
                }
            }
        }
        else {
            $orderedAll = Get-OrderedTestItems -Items $selectedSuites -Mode $orderCfg.Mode -Seed $orderCfg.Seed -Salt $OrderSalt -Quiet
            foreach ($item in $orderedAll) {
                $serialQueue.Add($item)
            }
        }

        $defaultMaxWorkers = if ($env:CI -eq 'true' -or $env:GITHUB_ACTIONS -eq 'true') { 3 } else { 4 }
        $effMaxWorkers = if ($MaxWorkers -gt 0) { $MaxWorkers } else { [Math]::Min([Math]::Max(1, [Environment]::ProcessorCount), $defaultMaxWorkers) }
        if ($effMaxWorkers -lt 1) { $effMaxWorkers = 1 }
        if ($MaxWorkers -le 0 -and $maxDriveQuota -gt 0 -and $freeDrives.Count -gt 0) {
            $effMaxWorkers = [Math]::Min($effMaxWorkers, [Math]::Max(1, $freeDrives.Count))
        }
        $parallelWorkersUsed = if ($useParallel -and $parallelQueue.Count -gt 1) {
            [Math]::Max(1, [Math]::Min($effMaxWorkers, $parallelQueue.Count))
        }
        else {
            1
        }

        $warmModCacheSrc = $null
        if (-not [string]::IsNullOrWhiteSpace($savedModCache) -and [System.IO.File]::Exists($savedModCache)) {
            $warmModCacheSrc = $savedModCache
        }
        elseif (-not [string]::IsNullOrWhiteSpace($env:LOCALAPPDATA)) {
            $defaultModCache = Join-Path $env:LOCALAPPDATA 'Microsoft\Windows\PowerShell\ModuleAnalysisCache'
            if ([System.IO.File]::Exists($defaultModCache)) {
                $warmModCacheSrc = $defaultModCache
            }
        }

        $availableSlots = New-Object System.Collections.Generic.List[int]
        $slotCount = if ($parallelQueue.Count -gt 0) { [Math]::Max(1, $effMaxWorkers) } else { 1 }
        for ($slotIdx = 0; $slotIdx -lt $slotCount; $slotIdx++) {
            $availableSlots.Add($slotIdx)
            if ($null -ne $warmModCacheSrc) {
                $cPath = Join-Path $tempRoot ("agy_ps_cache_{0}_{1}" -f $runId, $slotIdx)
                try {
                    [System.IO.File]::Copy($warmModCacheSrc, $cPath, $true)
                    $slotCacheDirs.Add($cPath)
                }
                catch {}
            }
        }

        $recordCompletion = {
            param($Suite, [int]$ExitCode, [double]$ElapsedSec, [string]$StdoutText, [string]$StderrText, [string]$ExplicitSkip)

            $combinedOut = if (-not [string]::IsNullOrEmpty($StdoutText) -and -not [string]::IsNullOrEmpty($StderrText)) {
                $StdoutText.TrimEnd("`r", "`n") + "`n" + $StderrText
            }
            elseif (-not [string]::IsNullOrEmpty($StdoutText)) {
                $StdoutText
            }
            else {
                $StderrText
            }

            $status = if (-not [string]::IsNullOrWhiteSpace($ExplicitSkip)) {
                'SKIP'
            }
            else {
                Get-SuiteOutcomeStatus -ExitCode $ExitCode -OutputText $combinedOut
            }

            $details = if (-not [string]::IsNullOrWhiteSpace($ExplicitSkip)) {
                "SKIP: $ExplicitSkip"
            }
            elseif ($status -eq 'SKIP') {
                $skipLines = @($combinedOut -split "\r?\n" | Where-Object { $_ -match '^(?:\[SKIP\]|SKIP:)' } | Select-Object -First 1)
                if ($skipLines.Count -gt 0) { $skipLines[0].Trim() } else { 'SKIP: skipped' }
            }
            elseif ($status -eq 'FAIL') {
                $errTail = @($combinedOut -split "\r?\n" | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -Last 3)
                if ($errTail.Count -gt 0) { ($errTail -join ' | ') } else { "exit=$ExitCode" }
            }
            else {
                "exit=0"
            }

            $suiteName = [string](Get-RunnerPropValue $Suite 'Name' '')
            if ((-not $QuietPass) -or ($status -eq 'FAIL')) {
                $color = switch ($status) { 'FAIL' { 'Red' }; 'SKIP' { 'Yellow' }; default { 'Cyan' } }
                Write-Host ("==> {0} [{1}] ({2:F2}s)" -f $suiteName, $status, $ElapsedSec) -ForegroundColor $color
                if (-not [string]::IsNullOrWhiteSpace($combinedOut)) {
                    Write-Host ($combinedOut.TrimEnd("`r", "`n"))
                }
            }

            $row = [pscustomobject]@{
                Name           = $suiteName
                Status         = $status
                ElapsedSeconds = $ElapsedSec
                ExitCode       = $ExitCode
                Details        = $details
                Stdout         = $StdoutText
                Stderr         = $StderrText
            }
            $results.Add($row)

            if ($null -ne $OnSuiteComplete) {
                & $OnSuiteComplete $Suite $row $context
            }
            return $row
        }

        if ($parallelQueue.Count -gt 0) {
            if (-not $QuietPass) {
                Write-Host ("Parallel mode: MaxWorkers={0}, Suites={1}" -f $effMaxWorkers, $parallelQueue.Count) -ForegroundColor Cyan
            }
            $stopScheduling = $false
            while ($runningWorkers.Count -gt 0 -or ((-not $stopScheduling) -and $parallelQueue.Count -gt 0)) {
                while ((-not $stopScheduling) -and $availableSlots.Count -gt 0 -and $parallelQueue.Count -gt 0) {
                    $pickedIndex = -1
                    for ($i = 0; $i -lt $parallelQueue.Count; $i++) {
                        $dq = [int](Get-RunnerPropValue $parallelQueue[$i] 'DriveQuota' 0)
                        if ($dq -le $freeDrives.Count) {
                            $pickedIndex = $i
                            break
                        }
                    }
                    if ($pickedIndex -lt 0) {
                        if ($runningWorkers.Count -eq 0) {
                            $needQuota = [int](Get-RunnerPropValue $parallelQueue[0] 'DriveQuota' 0)
                            throw "Insufficient drives ($($freeDrives.Count) available) for suite '$(Get-RunnerPropValue $parallelQueue[0] 'Name' '')' (DriveQuota $needQuota)."
                        }
                        break
                    }

                    $suite = $parallelQueue[$pickedIndex]
                    $parallelQueue.RemoveAt($pickedIndex)

                    $spec = Resolve-DefaultSuiteLaunchSpec -Suite $suite -RepoRoot $RepoRoot -CiOnly:$CiOnly -CustomResolver $ResolveSuiteCommand -Context $context
                    $skipReason = [string](Get-RunnerPropValue $spec 'SkipReason' '')
                    if (-not [string]::IsNullOrWhiteSpace($skipReason)) {
                        $null = & $recordCompletion $suite 0 0.0 '' '' $skipReason
                        continue
                    }

                    $slotId = $availableSlots[0]
                    $availableSlots.RemoveAt(0)

                    $dq = [int](Get-RunnerPropValue $suite 'DriveQuota' 0)
                    $leasedDrives = @()
                    if ($dq -gt 0) {
                        $leasedDrives = [string[]]@($freeDrives.GetRange(0, $dq))
                        $freeDrives.RemoveRange(0, $dq)
                    }

                    $procEnv = @{
                        AGY_TEST_ORDER = $orderCfg.Mode
                        AGY_TEST_SEED  = [string]$orderCfg.Seed
                    }
                    if ($slotId -lt $slotCacheDirs.Count) {
                        $procEnv['PSModuleAnalysisCachePath'] = $slotCacheDirs[$slotId]
                    }
                    if (-not [string]::IsNullOrWhiteSpace($DrivePoolEnvVar)) {
                        $procEnv[$DrivePoolEnvVar] = if ($leasedDrives.Count -gt 0) { $leasedDrives -join ',' } else { $null }
                    }
                    $specEnv = Get-RunnerPropValue $spec 'Environment' $null
                    if ($specEnv -is [System.Collections.IDictionary]) {
                        foreach ($ek in $specEnv.Keys) {
                            $procEnv[[string]$ek] = $specEnv[$ek]
                        }
                    }

                    $psi = New-AgyProcessStartInfo `
                        -FilePath ([string]$spec.FilePath) `
                        -Arguments ([string[]]@(Get-RunnerPropValue $spec 'Arguments' @())) `
                        -RawArguments ([string](Get-RunnerPropValue $spec 'RawArguments' '')) `
                        -WorkingDirectory ([string](Get-RunnerPropValue $spec 'WorkingDirectory' $RepoRoot)) `
                        -Environment $procEnv

                    $proc = New-Object System.Diagnostics.Process
                    $proc.StartInfo = $psi
                    $started = $false
                    try {
                        $started = $proc.Start()
                        if (-not $started) { throw "Failed starting worker process for '$(Get-RunnerPropValue $suite 'Name' '')'." }
                    }
                    catch {
                        try { $proc.Dispose() } catch {}
                        foreach ($ld in $leasedDrives) { $freeDrives.Add($ld) }
                        $availableSlots.Add($slotId)
                        throw
                    }

                    $runningWorkers.Add([pscustomobject]@{
                        Suite        = $suite
                        Process      = $proc
                        OutTask      = $proc.StandardOutput.ReadToEndAsync()
                        ErrTask      = $proc.StandardError.ReadToEndAsync()
                        SlotId       = $slotId
                        LeasedDrives = $leasedDrives
                        TimeoutMs    = [int](Get-RunnerPropValue $spec 'TimeoutMs' 240000)
                        Stopwatch    = [System.Diagnostics.Stopwatch]::StartNew()
                    })
                }

                if ($runningWorkers.Count -gt 0) {
                    $doneAny = $false
                    for ($i = $runningWorkers.Count - 1; $i -ge 0; $i--) {
                        $w = $runningWorkers[$i]
                        $timedOut = ($w.TimeoutMs -gt 0) -and ($w.Stopwatch.ElapsedMilliseconds -gt $w.TimeoutMs)
                        if ($w.Process.HasExited -or $timedOut) {
                            if ($timedOut) {
                                Stop-ProcessTreeForce -Process $w.Process
                            }
                            else {
                                $w.Process.WaitForExit()
                            }
                            $w.Stopwatch.Stop()
                            $exitCode = if ($timedOut) { 124 } else { [int]$w.Process.ExitCode }
                            $stdoutText = if ($w.OutTask.Wait(2000)) { $w.OutTask.Result } else { '' }
                            $stderrText = if ($w.ErrTask.Wait(2000)) { $w.ErrTask.Result } else { '' }
                            if ($timedOut) {
                                $stderrText = "$stderrText`nTimed out after $($w.TimeoutMs) ms"
                            }
                            try { $w.Process.Dispose() } catch {}
                            $runningWorkers.RemoveAt($i)
                            foreach ($ld in $w.LeasedDrives) { $freeDrives.Add($ld) }
                            $availableSlots.Add($w.SlotId)
                            $availableSlots.Sort()

                            $row = & $recordCompletion $w.Suite $exitCode $w.Stopwatch.Elapsed.TotalSeconds $stdoutText $stderrText ''
                            if ($FailFast -and $row.Status -eq 'FAIL') {
                                $stopScheduling = $true
                            }
                            $doneAny = $true
                        }
                    }
                    if (-not $doneAny -and $runningWorkers.Count -gt 0) {
                        Start-Sleep -Milliseconds 30
                    }
                }
            }
        }

        $hadFail = (@($results | Where-Object { $_.Status -eq 'FAIL' })).Count -gt 0
        if ((-not ($FailFast -and $hadFail)) -and $serialQueue.Count -gt 0) {
            foreach ($suite in $serialQueue) {
                $spec = Resolve-DefaultSuiteLaunchSpec -Suite $suite -RepoRoot $RepoRoot -CiOnly:$CiOnly -CustomResolver $ResolveSuiteCommand -Context $context
                $skipReason = [string](Get-RunnerPropValue $spec 'SkipReason' '')
                if (-not [string]::IsNullOrWhiteSpace($skipReason)) {
                    $null = & $recordCompletion $suite 0 0.0 '' '' $skipReason
                    continue
                }

                $dq = [int](Get-RunnerPropValue $suite 'DriveQuota' 0)
                $leasedDrives = @()
                if ($dq -gt 0) {
                    if ($freeDrives.Count -lt $dq) {
                        throw "Insufficient drives ($($freeDrives.Count) available) for suite '$(Get-RunnerPropValue $suite 'Name' '')' (DriveQuota $dq)."
                    }
                    $leasedDrives = [string[]]@($freeDrives.GetRange(0, $dq))
                    $freeDrives.RemoveRange(0, $dq)
                }

                try {
                    $procEnv = @{
                        AGY_TEST_ORDER = $orderCfg.Mode
                        AGY_TEST_SEED  = [string]$orderCfg.Seed
                    }
                    if ($slotCacheDirs.Count -gt 0) {
                        $procEnv['PSModuleAnalysisCachePath'] = $slotCacheDirs[0]
                    }
                    if (-not [string]::IsNullOrWhiteSpace($DrivePoolEnvVar)) {
                        $procEnv[$DrivePoolEnvVar] = if ($leasedDrives.Count -gt 0) { $leasedDrives -join ',' } else { $null }
                    }
                    $specEnv = Get-RunnerPropValue $spec 'Environment' $null
                    if ($specEnv -is [System.Collections.IDictionary]) {
                        foreach ($ek in $specEnv.Keys) {
                            $procEnv[[string]$ek] = $specEnv[$ek]
                        }
                    }

                    $res = Invoke-AgyCapturedProcess `
                        -FilePath ([string]$spec.FilePath) `
                        -Arguments ([string[]]@(Get-RunnerPropValue $spec 'Arguments' @())) `
                        -RawArguments ([string](Get-RunnerPropValue $spec 'RawArguments' '')) `
                        -WorkingDirectory ([string](Get-RunnerPropValue $spec 'WorkingDirectory' $RepoRoot)) `
                        -Environment $procEnv `
                        -TimeoutMs ([int](Get-RunnerPropValue $spec 'TimeoutMs' 240000))

                    $row = & $recordCompletion $suite $res.ExitCode ($res.ElapsedMs / 1000.0) $res.Stdout $res.Stderr ''
                    if ($FailFast -and $row.Status -eq 'FAIL') {
                        break
                    }
                }
                finally {
                    foreach ($ld in $leasedDrives) { $freeDrives.Add($ld) }
                }
            }
        }
    }
    finally {
        $overallSw.Stop()
        foreach ($w in $runningWorkers) {
            Stop-ProcessTreeForce -Process $w.Process
            try { $w.Process.Dispose() } catch {}
        }
        foreach ($cDir in $slotCacheDirs) {
            if ([System.IO.File]::Exists($cDir)) {
                try { [System.IO.File]::Delete($cDir) } catch {}
            }
            elseif ([System.IO.Directory]::Exists($cDir)) {
                if (Get-Command 'Remove-DirectoryReparseSafe' -ErrorAction SilentlyContinue) {
                    try { Remove-DirectoryReparseSafe -Path $cDir } catch {}
                }
                else {
                    try { [System.IO.Directory]::Delete($cDir, $true) } catch {}
                }
            }
        }
        if ($null -ne $ramScratch -and (Get-Command 'Exit-TestRamScratch' -ErrorAction SilentlyContinue)) {
            Exit-TestRamScratch -Handle $ramScratch -Quiet:$QuietPass
        }
        [System.Environment]::SetEnvironmentVariable('AGY_TEST_ORDER', $savedOrder, 'Process')
        [System.Environment]::SetEnvironmentVariable('AGY_TEST_SEED', $savedSeed, 'Process')
        [System.Environment]::SetEnvironmentVariable('PSModuleAnalysisCachePath', $savedModCache, 'Process')
        if (-not [string]::IsNullOrWhiteSpace($DrivePoolEnvVar)) {
            [System.Environment]::SetEnvironmentVariable($DrivePoolEnvVar, $savedDrivePool, 'Process')
        }
        [System.Environment]::SetEnvironmentVariable('ANTIGRAVITY_TEST_BROWSER', $savedBrowser, 'Process')
    }

    $effOrderMode = if ($null -ne $orderCfg) { $orderCfg.Mode } else { $Order.ToLowerInvariant() }
    $effOrderSeed = if ($null -ne $orderCfg) { $orderCfg.Seed } else { $OrderSeed }
    $summary = Write-PerfBudgetSummary `
        -Results @($results.ToArray()) `
        -TotalBudgetSeconds $TotalBudgetSeconds `
        -SuiteBudgetSeconds $SuiteBudgetSeconds `
        -TotalElapsedSeconds $overallSw.Elapsed.TotalSeconds `
        -ParallelWorkers $parallelWorkersUsed `
        -MinParallelUtilization $MinParallelUtilization `
        -JsonReport $JsonReport `
        -OrderMode $effOrderMode `
        -OrderSeed $effOrderSeed `
        -QuietPass:$QuietPass

    return [pscustomobject]@{
        Summary = $summary
        Results = @($results.ToArray())
    }
}
