#Requires -Version 5.1
<#
.SYNOPSIS
    Runs all Antigravity-PluginCommon verification suites with aligned flags and budget reporting.
#>
[CmdletBinding(PositionalBinding = $false)]
param(
    [Parameter(Mandatory = $false)]
    [string[]]$Only = @(),

    [Parameter(Mandatory = $false)]
    [Alias('Serial')]
    [switch]$Sequential,

    [Parameter(Mandatory = $false)]
    [string]$JsonReport = '',

    [Parameter(Mandatory = $false)]
    [switch]$QuietPass,

    [Parameter(Mandatory = $false)]
    [switch]$CiOnly,

    [Parameter(Mandatory = $false)]
    [ValidateSet('shuffle', 'reverse', 'canonical')]
    [string]$Order = 'shuffle',

    [Parameter(Mandatory = $false)]
    [Nullable[int]]$OrderSeed = $null,

    [Parameter(Mandatory = $false)]
    [switch]$NoRamTemp
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repoRoot = Split-Path -Parent $PSScriptRoot
. (Join-Path $repoRoot 'ps\TestEnvResolvers.ps1')

$allSuites = @('EncodingAndSyntax', 'PsUnit', 'JsUnit', 'PyUnit', 'BrowserHarness', 'Lint')
$selectedSuites = if ($Only.Count -gt 0) {
    $normOnly = @($Only | ForEach-Object { $_.Split(',') } | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    foreach ($o in $normOnly) {
        if ($allSuites -notcontains $o) {
            throw "Unknown suite '$o'. Valid suites: $($allSuites -join ', ')"
        }
    }
    $normOnly
}
else {
    $allSuites
}

function Invoke-EncodingAndSyntaxCheck {
    $utf8Strict = New-Object System.Text.UTF8Encoding($false, $true)
    $errors = New-Object System.Collections.Generic.List[string]

    $files = Get-ChildItem -LiteralPath $repoRoot -Recurse -File | Where-Object {
        $rel = $_.FullName.Substring($repoRoot.Length).TrimStart('\')
        (-not $rel.StartsWith('.git\')) -and (-not $rel.StartsWith('dist\')) -and (-not $rel.StartsWith('node_modules\'))
    }

    $checkedCount = 0
    foreach ($f in $files) {
        $rel = $f.FullName.Substring($repoRoot.Length).TrimStart('\')
        $ext = $f.Extension.ToLowerInvariant()
        if ($ext -notin @('.ps1', '.psd1', '.psm1', '.json', '.mjs', '.js', '.py', '.md', '.yml', '.yaml', '.toml')) {
            continue
        }
        $checkedCount++
        $bytes = [System.IO.File]::ReadAllBytes($f.FullName)
        $hasBom = ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF)

        if ($ext -in @('.ps1', '.psd1', '.psm1')) {
            if (-not $hasBom) {
                $errors.Add("${rel}: expected UTF-8 BOM")
            }
            else {
                $payload = New-Object byte[] ($bytes.Length - 3)
                [Array]::Copy($bytes, 3, $payload, 0, $payload.Length)
                try { [void]$utf8Strict.GetString($payload) } catch { $errors.Add("${rel}: invalid UTF-8") }
            }

            $parseErrors = $null
            $tokens = $null
            [void][System.Management.Automation.Language.Parser]::ParseFile($f.FullName, [ref]$tokens, [ref]$parseErrors)
            if ($null -ne $parseErrors -and $parseErrors.Count -gt 0) {
                foreach ($pe in $parseErrors) {
                    $errors.Add("${rel}:$($pe.Extent.StartLineNumber): $($pe.Message)")
                }
            }
        }
        else {
            if ($hasBom) {
                $errors.Add("${rel}: unexpected UTF-8 BOM")
            }
            try { [void]$utf8Strict.GetString($bytes) } catch { $errors.Add("${rel}: invalid UTF-8") }
        }
    }

    if ($errors.Count -gt 0) {
        throw ($errors -join "`n")
    }
    return "Checked $checkedCount files"
}

function Invoke-NativeToolCaptured {
    param(
        [Parameter(Mandatory = $true)][string]$FilePath,
        [Parameter(Mandatory = $false)][string[]]$Arguments = @()
    )

    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $global:LASTEXITCODE = 0
        $out = & $FilePath @Arguments 2>&1
        $ec = if ($null -ne $LASTEXITCODE) { [int]$LASTEXITCODE } else { 0 }
    }
    finally {
        $ErrorActionPreference = $prevEap
    }

    if (-not $QuietPass -or $ec -ne 0) {
        foreach ($line in @($out)) {
            if ($null -ne $line) {
                $msg = if ($line -is [System.Management.Automation.ErrorRecord]) {
                    $line.Exception.Message
                }
                else {
                    $line.ToString()
                }
                Write-Host $msg
            }
        }
    }
    return $ec
}

function Invoke-PsUnitSuite {
    $psScript = Join-Path $PSScriptRoot 'Test-PluginCommon.ps1'
    $ec = Invoke-NativeToolCaptured -FilePath 'powershell.exe' -Arguments @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $psScript)
    if ($ec -ne 0) {
        throw "Test-PluginCommon.ps1 exited with code $ec"
    }
    return 'PS unit suite passed'
}

function Invoke-JsUnitSuite {
    $nodeExe = Resolve-AgyNodeCommand -AllowSystemNodeFallback
    $jsTest = Join-Path $PSScriptRoot 'Test-PluginCommonJs.mjs'
    $ec = Invoke-NativeToolCaptured -FilePath $nodeExe -Arguments @('--test', $jsTest)
    if ($ec -ne 0) {
        throw "Test-PluginCommonJs.mjs exited with code $ec"
    }
    return "Node ($nodeExe) unit suite passed"
}

function Invoke-PyUnitSuite {
    $pyExe = Resolve-PythonToolCommand
    $orderRunner = Join-Path $repoRoot 'test\test_order.py'
    $pyTest = Join-Path $PSScriptRoot 'Test-PluginCommonPy.py'
    $ec = Invoke-NativeToolCaptured -FilePath $pyExe -Arguments @('-B', $orderRunner, '-v', $pyTest)
    if ($ec -ne 0) {
        throw "Test-PluginCommonPy.py exited with code $ec"
    }
    return "Python ($pyExe) unit suite passed"
}

function Invoke-BrowserHarnessSuite {
    $browserExe = Resolve-ChromiumCommand -Optional
    if ([string]::IsNullOrWhiteSpace($browserExe)) {
        if ($CiOnly -or $env:CI -eq 'true' -or $env:GITHUB_ACTIONS -eq 'true') {
            throw 'No Chromium/Chrome/Edge executable found for BrowserHarness in CI.'
        }
        return 'SKIP: no local Chromium/Chrome/Edge executable found'
    }
    $nodeExe = Resolve-AgyNodeCommand -AllowSystemNodeFallback
    $testFile = Join-Path $PSScriptRoot 'Test-PluginCommonBrowser.mjs'
    $savedBrowser = $env:ANTIGRAVITY_TEST_BROWSER
    $savedHostLoader = $env:AGY_HOST_SIDECAR_SDK_LOADER
    try {
        if ([string]::IsNullOrWhiteSpace($env:ANTIGRAVITY_TEST_BROWSER)) {
            $env:ANTIGRAVITY_TEST_BROWSER = $browserExe
        }
        $hostLoader = Resolve-SidecarSdkLoaderUri -Optional
        if (-not [string]::IsNullOrWhiteSpace($hostLoader) -and -not $CiOnly) {
            $env:AGY_HOST_SIDECAR_SDK_LOADER = $hostLoader
        }
        $ec = Invoke-NativeToolCaptured -FilePath $nodeExe -Arguments @('--test', $testFile)
    }
    finally {
        if ($null -eq $savedBrowser) { Remove-Item Env:\ANTIGRAVITY_TEST_BROWSER -ErrorAction SilentlyContinue } else { $env:ANTIGRAVITY_TEST_BROWSER = $savedBrowser }
        if ($null -eq $savedHostLoader) { Remove-Item Env:\AGY_HOST_SIDECAR_SDK_LOADER -ErrorAction SilentlyContinue } else { $env:AGY_HOST_SIDECAR_SDK_LOADER = $savedHostLoader }
    }
    if ($ec -ne 0) {
        throw "Test-PluginCommonBrowser.mjs exited with code $ec"
    }
    return "Browser harness suite passed ($browserExe)"
}

function Invoke-LintSuite {
    $ran = New-Object System.Collections.Generic.List[string]
    $skipped = New-Object System.Collections.Generic.List[string]

    $psaMod = Get-Module -ListAvailable -Name 'PSScriptAnalyzer' | Select-Object -First 1
    if ($null -ne $psaMod) {
        Import-Module PSScriptAnalyzer
        $psFiles = Get-ChildItem -LiteralPath $repoRoot -Include *.ps1,*.psd1,*.psm1 -Recurse -File | Where-Object {
            $rel = $_.FullName.Substring($repoRoot.Length).TrimStart('\')
            (-not $rel.StartsWith('dist\')) -and (-not $rel.StartsWith('node_modules\'))
        }
        $findings = @()
        $settings = Join-Path $repoRoot 'lint\PSScriptAnalyzerSettings.psd1'
        foreach ($pf in $psFiles) {
            $findings += Invoke-ScriptAnalyzer -Path $pf.FullName -Settings $settings
        }
        $blocking = @($findings | Where-Object { $_.Severity -in @('Error', 'Warning') })
        if ($blocking.Count -gt 0) {
            $blocking | Format-Table -AutoSize | Out-String | Write-Host
            throw "PSScriptAnalyzer reported $($blocking.Count) finding(s)"
        }
        $ran.Add('PSScriptAnalyzer')
    }
    else {
        $skipped.Add('PSScriptAnalyzer')
    }

    $eslintCmd = Get-Command 'eslint' -ErrorAction SilentlyContinue
    if ($null -ne $eslintCmd) {
        $ec = Invoke-NodeEslint -ConfigPath (Join-Path $repoRoot 'lint\eslint.config.mjs') -Targets @('js', 'ui', 'test', 'tests') -WorkingDirectory $repoRoot
        if ($ec -ne 0) {
            throw "eslint exited with code $ec"
        }
        $ran.Add('eslint')
    }
    else {
        $skipped.Add('eslint')
    }

    $ruffCmd = Resolve-RuffCommand -Optional
    if ($null -ne $ruffCmd) {
        $global:LASTEXITCODE = 0
        & $ruffCmd check --config (Join-Path $repoRoot 'lint\ruff.toml') (Join-Path $repoRoot 'py') (Join-Path $repoRoot 'test') (Join-Path $repoRoot 'tests')
        if ($LASTEXITCODE -ne 0) {
            throw "ruff exited with code $LASTEXITCODE"
        }
        $ran.Add('ruff')
    }
    else {
        $skipped.Add('ruff')
    }

    if ($ran.Count -eq 0 -and $CiOnly) {
        return "SKIP: linters run in dedicated CI steps"
    }
    if ($ran.Count -eq 0) {
        return "SKIP: local linters not installed ($($skipped -join ', '))"
    }
    $skipNote = if ($skipped.Count -gt 0) { "; skipped: $($skipped -join ', ')" } else { '' }
    return "Ran: $($ran -join ', ')$skipNote"
}

$savedOrderEnv = [System.Environment]::GetEnvironmentVariable('AGY_TEST_ORDER', 'Process')
$savedSeedEnv = [System.Environment]::GetEnvironmentVariable('AGY_TEST_SEED', 'Process')
$orderCfg = Resolve-TestOrderConfig `
    -Order $Order `
    -OrderExplicit:($PSBoundParameters.ContainsKey('Order')) `
    -OrderSeed $OrderSeed `
    -SeedExplicit:($PSBoundParameters.ContainsKey('OrderSeed')) `
    -Quiet:$QuietPass

$orderedSuites = Get-OrderedTestItems -Items $selectedSuites -Mode $orderCfg.Mode -Seed $orderCfg.Seed -Salt 'Run-PluginCommonChecks'
$ramScratch = $null
$totalSw = [System.Diagnostics.Stopwatch]::StartNew()
$results = New-Object System.Collections.Generic.List[object]

try {
    $ramScratch = Enter-TestRamScratch -ProjectName 'Antigravity-PluginCommon' -NoRamTemp:($NoRamTemp -or $CiOnly) -Quiet:$QuietPass

    foreach ($suite in $orderedSuites) {
        if (-not $QuietPass) {
            Write-Host ("==> Running {0}..." -f $suite) -ForegroundColor Cyan
        }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $status = 'PASS'
        $details = ''
        try {
            $details = switch ($suite) {
                'EncodingAndSyntax' { Invoke-EncodingAndSyntaxCheck }
                'PsUnit'            { Invoke-PsUnitSuite }
                'JsUnit'            { Invoke-JsUnitSuite }
                'PyUnit'            { Invoke-PyUnitSuite }
                'BrowserHarness'    { Invoke-BrowserHarnessSuite }
                'Lint'              { Invoke-LintSuite }
            }
            if ($details -like 'SKIP:*') {
                $status = 'SKIP'
            }
        }
        catch {
            $status = 'FAIL'
            $details = $_.Exception.Message
            Write-Host ("  [FAIL] {0}: {1}" -f $suite, $details) -ForegroundColor Red
        }
        $sw.Stop()
        $results.Add([pscustomobject]@{
            Name           = $suite
            Status         = $status
            ElapsedSeconds = $sw.Elapsed.TotalSeconds
            Details        = $details
        })
    }
}
finally {
    Exit-TestRamScratch -Handle $ramScratch -Quiet:$QuietPass
    if ($null -eq $savedOrderEnv) { Remove-Item Env:\AGY_TEST_ORDER -ErrorAction SilentlyContinue } else { $env:AGY_TEST_ORDER = $savedOrderEnv }
    if ($null -eq $savedSeedEnv) { Remove-Item Env:\AGY_TEST_SEED -ErrorAction SilentlyContinue } else { $env:AGY_TEST_SEED = $savedSeedEnv }
}

$totalSw.Stop()
$summary = Write-PerfBudgetSummary `
    -Results @($results.ToArray()) `
    -TotalElapsedSeconds $totalSw.Elapsed.TotalSeconds `
    -JsonReport $JsonReport `
    -OrderMode $orderCfg.Mode `
    -OrderSeed $orderCfg.Seed `
    -QuietPass:$QuietPass

if ($summary.TotalFailed -gt 0) {
    exit 1
}
