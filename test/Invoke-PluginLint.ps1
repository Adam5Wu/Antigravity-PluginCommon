#Requires -Version 5.1
<#
.SYNOPSIS
    Shared PSScriptAnalyzer (*.ps1, *.psm1, *.psd1), ESLint, and Ruff lint driver
    for local verification and reusable GitHub Actions CI/Release workflows.
#>
[CmdletBinding(PositionalBinding = $false)]
param(
    [Parameter(Mandatory = $false)]
    [string]$RepoRoot = '.',

    [Parameter(Mandatory = $false)]
    [string]$EslintConfig = '',

    [Parameter(Mandatory = $false)]
    [string[]]$EslintTargets = @('.'),

    [Parameter(Mandatory = $false)]
    [switch]$HasPython,

    [Parameter(Mandatory = $false)]
    [string[]]$PythonPaths = @('tools', 'tests'),

    [Parameter(Mandatory = $false)]
    [string[]]$PsPaths = @(),

    [Parameter(Mandatory = $false)]
    [string]$PsaSettingsPath = '',

    [Parameter(Mandatory = $false)]
    [string]$RuffConfigPath = '',

    [Parameter(Mandatory = $false)]
    [switch]$InstallMissingTools,

    [Parameter(Mandatory = $false)]
    [switch]$AllowMissingTools,

    [Parameter(Mandatory = $false)]
    [switch]$IncludeShared
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestCliResolvers.ps1')

$resolvedRoot = (Resolve-Path -LiteralPath $RepoRoot).Path.TrimEnd('\', '/')
$sharedRoot = Split-Path -Parent $PSScriptRoot

function ConvertTo-TokenArray {
    param([string[]]$RawValues, [string[]]$DefaultValues)
    $list = New-Object System.Collections.Generic.List[string]
    foreach ($val in @($RawValues)) {
        if ([string]::IsNullOrWhiteSpace($val)) { continue }
        foreach ($part in ($val -split '[,\s]+')) {
            $trimmed = $part.Trim()
            if (-not [string]::IsNullOrWhiteSpace($trimmed)) {
                $list.Add($trimmed)
            }
        }
    }
    if ($list.Count -eq 0) {
        return ,([string[]]@($DefaultValues))
    }
    return ,([string[]]$list.ToArray())
}

$ran = New-Object System.Collections.Generic.List[string]
$skipped = New-Object System.Collections.Generic.List[string]

# 1. PSScriptAnalyzer (*.ps1, *.psm1, *.psd1)
$psaSettings = if (-not [string]::IsNullOrWhiteSpace($PsaSettingsPath)) {
    $PsaSettingsPath
}
elseif ([System.IO.File]::Exists((Join-Path $resolvedRoot 'shared\lint\PSScriptAnalyzerSettings.psd1'))) {
    Join-Path $resolvedRoot 'shared\lint\PSScriptAnalyzerSettings.psd1'
}
else {
    Join-Path $sharedRoot 'lint\PSScriptAnalyzerSettings.psd1'
}

$psaMod = Get-Module -ListAvailable -Name 'PSScriptAnalyzer' | Select-Object -First 1
if ($null -eq $psaMod -and $InstallMissingTools) {
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    Install-PackageProvider -Name NuGet -MinimumVersion 2.8.5.201 -Force -Scope CurrentUser | Out-Null
    Install-Module -Name PSScriptAnalyzer -Scope CurrentUser -Force -AllowClobber -SkipPublisherCheck
    $psaMod = Get-Module -ListAvailable -Name 'PSScriptAnalyzer' | Select-Object -First 1
}

if ($null -ne $psaMod) {
    Import-Module PSScriptAnalyzer
    [string[]]$psTargetRoots = @(ConvertTo-TokenArray -RawValues $PsPaths -DefaultValues @('.'))
    $psFiles = New-Object System.Collections.Generic.List[System.IO.FileInfo]
    $seenPs = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)

    foreach ($pt in $psTargetRoots) {
        $fullTarget = if ([System.IO.Path]::IsPathRooted($pt)) { $pt } else { Join-Path $resolvedRoot $pt }
        if (-not (Test-Path -LiteralPath $fullTarget)) { continue }
        $found = @(Get-ChildItem -LiteralPath $fullTarget -Include *.ps1,*.psd1,*.psm1 -Recurse -File | Where-Object {
            $rel = $_.FullName.Substring($resolvedRoot.Length).TrimStart('\')
            $isExcluded = ($rel -match '(^|\\)(\.git|dist|node_modules)(\\|$)') -or ((-not $IncludeShared) -and ($rel -match '(^|\\)shared(\\|$)' ))
            -not $isExcluded
        })
        foreach ($pf in $found) {
            if ($seenPs.Add($pf.FullName)) {
                $psFiles.Add($pf)
            }
        }
    }

    $findings = @()
    foreach ($pf in $psFiles) {
        $findings += Invoke-ScriptAnalyzer -Path $pf.FullName -Settings $psaSettings
    }
    if ($findings.Count -gt 0) {
        $findings | Format-Table -AutoSize | Out-String | Write-Host
    }
    $blocking = @($findings | Where-Object { $_.Severity -in @('Error', 'Warning') })
    if ($blocking.Count -gt 0) {
        throw "PSScriptAnalyzer reported $($blocking.Count) blocking finding(s)."
    }
    $ran.Add('PSScriptAnalyzer')
}
elseif ($AllowMissingTools) {
    $skipped.Add('PSScriptAnalyzer')
}
else {
    throw 'PSScriptAnalyzer module is not installed.'
}

# 2. ESLint
$effEslintConfig = if (-not [string]::IsNullOrWhiteSpace($EslintConfig)) {
    $EslintConfig
}
elseif ([System.IO.File]::Exists((Join-Path $resolvedRoot 'eslint.config.mjs'))) {
    Join-Path $resolvedRoot 'eslint.config.mjs'
}
elseif ([System.IO.File]::Exists((Join-Path $resolvedRoot 'shared\lint\eslint.config.mjs'))) {
    Join-Path $resolvedRoot 'shared\lint\eslint.config.mjs'
}
else {
    Join-Path $sharedRoot 'lint\eslint.config.mjs'
}

[string[]]$effEslintTargets = @(ConvertTo-TokenArray -RawValues $EslintTargets -DefaultValues @('.'))
$eslintBin = $null
foreach ($cand in @('eslint.cmd', 'eslint.exe', 'eslint')) {
    $cmd = Get-Command $cand -ErrorAction SilentlyContinue
    if ($null -ne $cmd -and (-not [string]::IsNullOrWhiteSpace($cmd.Source))) {
        $eslintBin = $cmd.Source
        break
    }
}
if (-not $eslintBin -and (-not [string]::IsNullOrWhiteSpace($env:RUNNER_TEMP))) {
    $runnerBin = Join-Path $env:RUNNER_TEMP 'eslint-runner\node_modules\.bin\eslint.cmd'
    if ([System.IO.File]::Exists($runnerBin)) {
        $eslintBin = $runnerBin
    }
}
if (-not $eslintBin -and $InstallMissingTools) {
    $runnerTempRoot = if (-not [string]::IsNullOrWhiteSpace($env:RUNNER_TEMP)) { $env:RUNNER_TEMP } else { [System.IO.Path]::GetTempPath() }
    $eslintDir = Join-Path $runnerTempRoot 'eslint-runner'
    New-Item -ItemType Directory -Path $eslintDir -Force | Out-Null
    $global:LASTEXITCODE = 0
    & npm --prefix $eslintDir install --no-save --no-package-lock eslint@9 | Out-Null
    if ($LASTEXITCODE -ne 0) {
        throw 'Failed installing eslint@9'
    }
    $eslintBin = Join-Path $eslintDir 'node_modules\.bin\eslint.cmd'
}

if (-not [string]::IsNullOrWhiteSpace($eslintBin) -and [System.IO.File]::Exists($eslintBin)) {
    $ec = Invoke-NodeEslint -ConfigPath $effEslintConfig -Targets $effEslintTargets -WorkingDirectory $resolvedRoot -EslintPath $eslintBin
    if ($ec -ne 0) {
        throw "eslint exited with code $ec"
    }
    $ran.Add('eslint')
}
elseif ($AllowMissingTools) {
    $skipped.Add('eslint')
}
else {
    throw 'eslint executable was not found.'
}

# 3. Ruff (when -HasPython)
if ($HasPython) {
    $effRuffConfig = if (-not [string]::IsNullOrWhiteSpace($RuffConfigPath)) {
        $RuffConfigPath
    }
    elseif ([System.IO.File]::Exists((Join-Path $resolvedRoot 'shared\lint\ruff.toml'))) {
        Join-Path $resolvedRoot 'shared\lint\ruff.toml'
    }
    else {
        Join-Path $sharedRoot 'lint\ruff.toml'
    }
    [string[]]$effPyTargets = @(ConvertTo-TokenArray -RawValues $PythonPaths -DefaultValues @('tools', 'tests'))
    $ruffExe = Resolve-RuffCommand -Optional
    if ([string]::IsNullOrWhiteSpace($ruffExe) -and $InstallMissingTools) {
        $pyExe = Resolve-PythonToolCommand
        $global:LASTEXITCODE = 0
        & $pyExe -m pip install --quiet ruff
        if ($LASTEXITCODE -ne 0) {
            throw 'Failed installing ruff'
        }
        $ruffExe = Resolve-RuffCommand -Optional
        if ([string]::IsNullOrWhiteSpace($ruffExe)) {
            $ruffExe = 'python'
        }
    }

    if (-not [string]::IsNullOrWhiteSpace($ruffExe)) {
        Push-Location -LiteralPath $resolvedRoot
        $prevEap = $ErrorActionPreference
        try {
            $ErrorActionPreference = 'Continue'
            $global:LASTEXITCODE = 0
            if ($ruffExe -eq 'python') {
                $pyExe = Resolve-PythonToolCommand
                & $pyExe -m ruff check --config $effRuffConfig @effPyTargets
            }
            else {
                & $ruffExe check --config $effRuffConfig @effPyTargets
            }
            $ruffEc = if ($null -ne $LASTEXITCODE) { [int]$LASTEXITCODE } else { 0 }
            if ($ruffEc -ne 0) {
                throw "ruff exited with code $ruffEc"
            }
        }
        finally {
            $ErrorActionPreference = $prevEap
            Pop-Location
        }
        $ran.Add('ruff')
    }
    elseif ($AllowMissingTools) {
        $skipped.Add('ruff')
    }
    else {
        throw 'ruff executable was not found.'
    }
}

if ($ran.Count -eq 0) {
    Write-Host ("SKIP: linters not installed ({0})" -f ($skipped -join ', ')) -ForegroundColor Yellow
    exit 0
}

$skipNote = if ($skipped.Count -gt 0) { "; skipped: $($skipped -join ', ')" } else { '' }
Write-Host ("Invoke-PluginLint: Ran: {0}{1}" -f ($ran -join ', '), $skipNote) -ForegroundColor Green
exit 0
