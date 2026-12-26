#Requires -Version 5.1
<#
.SYNOPSIS
    Shared runtime/lint discovery and performance-budget reporting helpers for test runners.
#>

Set-StrictMode -Version Latest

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

function Resolve-PythonToolCommand {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [switch]$Optional
    )

    $candidates = New-Object System.Collections.Generic.List[string]
    if (-not [string]::IsNullOrWhiteSpace($env:SERIAL_MONITOR_PYTHON)) {
        $candidates.Add($env:SERIAL_MONITOR_PYTHON)
    }
    if (-not [string]::IsNullOrWhiteSpace($env:USERPROFILE)) {
        $candidates.Add((Join-Path $env:USERPROFILE '.platformio\penv\Scripts\python.exe'))
        $candidates.Add((Join-Path $env:USERPROFILE 'scoop\persist\uv\tools\versions\platformio\Scripts\python.exe'))
        $candidates.Add((Join-Path $env:USERPROFILE 'scoop\persist\uv\tools\platformio\Scripts\python.exe'))
        $candidates.Add((Join-Path $env:USERPROFILE 'pipx\venvs\platformio\Scripts\python.exe'))
    }
    if (-not [string]::IsNullOrWhiteSpace($env:APPDATA)) {
        $candidates.Add((Join-Path $env:APPDATA 'uv\tools\platformio\Scripts\python.exe'))
    }

    foreach ($c in $candidates) {
        if (-not [string]::IsNullOrWhiteSpace($c) -and [System.IO.File]::Exists($c)) {
            return $c
        }
    }

    if (-not [string]::IsNullOrWhiteSpace($env:USERPROFILE)) {
        $uvPyRoot = Join-Path $env:USERPROFILE 'scoop\persist\uv\python\versions'
        if ([System.IO.Directory]::Exists($uvPyRoot)) {
            $pyExe = Get-ChildItem -LiteralPath $uvPyRoot -Filter 'python.exe' -Recurse -File -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($null -ne $pyExe) {
                return $pyExe.FullName
            }
        }
    }

    foreach ($cmdName in @('python.exe', 'python', 'py')) {
        $cmd = Get-Command $cmdName -ErrorAction SilentlyContinue
        if ($null -ne $cmd -and (-not [string]::IsNullOrWhiteSpace($cmd.Source)) -and [System.IO.File]::Exists($cmd.Source)) {
            return $cmd.Source
        }
    }

    if ($Optional) {
        return $null
    }
    throw 'No Python executable found (checked SERIAL_MONITOR_PYTHON, PlatformIO penv, uv Python, and PATH).'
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

function Invoke-NodeEslint {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$ConfigPath,

        [Parameter(Mandatory = $false)]
        [string[]]$Targets = @('.'),

        [Parameter(Mandatory = $false)]
        [string]$WorkingDirectory = ''
    )

    $eslintCmd = $null
    foreach ($cand in @('eslint.cmd', 'eslint.exe', 'eslint')) {
        $found = Get-Command $cand -ErrorAction SilentlyContinue
        if ($null -ne $found -and (-not [string]::IsNullOrWhiteSpace($found.Source))) {
            $eslintCmd = $found.Source
            break
        }
    }
    if (-not $eslintCmd) {
        throw 'eslint command was not found on PATH.'
    }

    $pushed = $false
    if (-not [string]::IsNullOrWhiteSpace($WorkingDirectory)) {
        Push-Location -LiteralPath $WorkingDirectory
        $pushed = $true
    }
    try {
        $global:LASTEXITCODE = 0
        $argsList = @('--config', $ConfigPath) + $Targets
        & $eslintCmd @argsList
        $ec = if ($null -ne $LASTEXITCODE) { [int]$LASTEXITCODE } else { 0 }
        return $ec
    }
    finally {
        if ($pushed) { Pop-Location }
    }
}

function Write-PerfBudgetSummary {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [object[]]$Results,

        [Parameter(Mandatory = $false)]
        [double]$TotalBudgetSeconds = 180.0,

        [Parameter(Mandatory = $false)]
        [double]$SuiteBudgetSeconds = 30.0,

        [Parameter(Mandatory = $false)]
        [double]$TotalElapsedSeconds = -1.0,

        [Parameter(Mandatory = $false)]
        [string]$JsonReport = '',

        [Parameter(Mandatory = $false)]
        [switch]$QuietPass
    )

    $normalized = @(
        foreach ($r in $Results) {
            if ($null -eq $r) { continue }
            $name = if ($r.PSObject.Properties['Name']) { [string]$r.Name } elseif ($r.PSObject.Properties['Suite']) { [string]$r.Suite } else { 'Unknown' }
            $status = if ($r.PSObject.Properties['Status']) { [string]$r.Status } else { 'PASS' }
            $elapsed = if ($r.PSObject.Properties['ElapsedSeconds']) { [double]$r.ElapsedSeconds } else { 0.0 }
            $details = if ($r.PSObject.Properties['Details']) { [string]$r.Details } else { '' }
            $passed = if ($r.PSObject.Properties['Passed']) { [int]$r.Passed } else { $(if ($status -eq 'PASS') { 1 } else { 0 }) }
            $failed = if ($r.PSObject.Properties['Failed']) { [int]$r.Failed } else { $(if ($status -eq 'FAIL') { 1 } else { 0 }) }
            $skipped = if ($r.PSObject.Properties['Skipped']) { [int]$r.Skipped } else { $(if ($status -eq 'SKIP') { 1 } else { 0 }) }

            [pscustomobject]@{
                Name           = $name
                Status         = $status
                ElapsedSeconds = [math]::Round($elapsed, 3)
                Details        = $details
                Passed         = $passed
                Failed         = $failed
                Skipped        = $skipped
            }
        }
    )

    $sorted = @($normalized | Sort-Object ElapsedSeconds -Descending)
    $sumElapsed = 0.0
    $totalPassed = 0
    $totalFailed = 0
    $totalSkipped = 0
    $slowSuites = New-Object System.Collections.Generic.List[object]

    foreach ($item in $sorted) {
        $sumElapsed += $item.ElapsedSeconds
        $totalPassed += $item.Passed
        $totalFailed += $item.Failed
        $totalSkipped += $item.Skipped
        if ($item.ElapsedSeconds -gt $SuiteBudgetSeconds) {
            $slowSuites.Add($item)
        }
    }

    $wallSeconds = if ($TotalElapsedSeconds -ge 0.0) { [math]::Round($TotalElapsedSeconds, 3) } else { [math]::Round($sumElapsed, 3) }
    $totalBreached = $wallSeconds -gt $TotalBudgetSeconds
    $budgetBreached = $totalBreached -or ($slowSuites.Count -gt 0)

    if (-not $QuietPass -or $totalFailed -gt 0 -or $budgetBreached) {
        Write-Host ''
        Write-Host '=== Sub-Suite Timing Summary (Slowest-First) ===' -ForegroundColor Cyan
        Write-Host ('{0,-32} {1,-8} {2,10}  {3}' -f 'Sub-Suite', 'Status', 'Elapsed(s)', 'Details')
        Write-Host ('{0,-32} {1,-8} {2,10}  {3}' -f ('-' * 32), ('-' * 8), ('-' * 10), ('-' * 24))
        foreach ($row in $sorted) {
            $color = switch ($row.Status) {
                'FAIL' { 'Red' }
                'SKIP' { 'Yellow' }
                default { if ($row.ElapsedSeconds -gt $SuiteBudgetSeconds) { 'Yellow' } else { 'Gray' } }
            }
            Write-Host ('{0,-32} {1,-8} {2,10:F2}  {3}' -f $row.Name, $row.Status, $row.ElapsedSeconds, $row.Details) -ForegroundColor $color
        }
        Write-Host ('Total wall time: {0:F2}s (budget <= {1:F0}s) | Passed: {2} | Failed: {3} | Skipped: {4}' -f $wallSeconds, $TotalBudgetSeconds, $totalPassed, $totalFailed, $totalSkipped) -ForegroundColor Cyan
    }

    if ($slowSuites.Count -gt 0) {
        $offenders = ($slowSuites | ForEach-Object { "$($_.Name) ($('{0:F2}' -f $_.ElapsedSeconds)s)" }) -join ', '
        Write-Warning "[PERF-BUDGET] Sub-suite(s) exceeded ${SuiteBudgetSeconds}s budget: $offenders"
    }
    if ($totalBreached) {
        Write-Warning "[PERF-BUDGET] Total run time ($('{0:F2}' -f $wallSeconds)s) exceeded ${TotalBudgetSeconds}s budget."
    }

    if (-not [string]::IsNullOrWhiteSpace($JsonReport)) {
        $reportFull = [System.IO.Path]::GetFullPath($JsonReport)
        $reportParent = [System.IO.Path]::GetDirectoryName($reportFull)
        if (-not [string]::IsNullOrWhiteSpace($reportParent) -and -not [System.IO.Directory]::Exists($reportParent)) {
            [void][System.IO.Directory]::CreateDirectory($reportParent)
        }
        $payload = [ordered]@{
            totalElapsedSeconds = $wallSeconds
            totalBudgetSeconds  = $TotalBudgetSeconds
            suiteBudgetSeconds  = $SuiteBudgetSeconds
            budgetBreached      = $budgetBreached
            totalPassed         = $totalPassed
            totalFailed         = $totalFailed
            totalSkipped        = $totalSkipped
            suites              = @($sorted)
        }
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        [System.IO.File]::WriteAllText($reportFull, ($payload | ConvertTo-Json -Depth 6) + "`n", $utf8NoBom)
    }

    return [pscustomobject]@{
        TotalElapsedSeconds = $wallSeconds
        BudgetBreached      = $budgetBreached
        SlowSuites          = @($slowSuites.ToArray())
        TotalPassed         = $totalPassed
        TotalFailed         = $totalFailed
        TotalSkipped        = $totalSkipped
    }
}
