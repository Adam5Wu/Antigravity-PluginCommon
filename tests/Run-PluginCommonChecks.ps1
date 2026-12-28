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
. (Join-Path $repoRoot 'test\TestRunnerCore.ps1')

$psExe = Join-Path $PSHOME 'powershell.exe'
$encodingScript = Join-Path $repoRoot 'test\Invoke-RepoEncodingAndDocsCheck.ps1'
$lintScript = Join-Path $repoRoot 'test\Invoke-PluginLint.ps1'

$suites = @(
    [pscustomobject]@{
        Name       = 'BrowserHarness'
        Kind       = 'mjs'
        Path       = Join-Path $PSScriptRoot 'Test-PluginCommonBrowser.mjs'
        RequiresBrowser     = $true
        ExposeHostLoaderEnv = $true
        Weight     = 50
        CiSafe     = $true
    },
    [pscustomobject]@{
        Name   = 'PsUnitRunner'
        Kind   = 'ps1'
        Path   = Join-Path $PSScriptRoot 'Test-PluginCommonRunner.ps1'
        Weight = 45
        CiSafe = $true
    },
    [pscustomobject]@{
        Name   = 'PsUnitRunnerPool'
        Kind   = 'ps1'
        Path   = Join-Path $PSScriptRoot 'Test-PluginCommonRunnerPool.ps1'
        Weight = 42
        CiSafe = $true
    },
    [pscustomobject]@{
        Name   = 'PsUnitRunnerTimeout'
        Kind   = 'ps1'
        Path   = Join-Path $PSScriptRoot 'Test-PluginCommonRunnerTimeout.ps1'
        Weight = 41
        CiSafe = $true
    },
    [pscustomobject]@{
        Name   = 'PsUnitRunnerCrash'
        Kind   = 'ps1'
        Path   = Join-Path $PSScriptRoot 'Test-PluginCommonRunnerCrash.ps1'
        Weight = 40
        CiSafe = $true
    },
    [pscustomobject]@{
        Name   = 'PsUnitCore'
        Kind   = 'ps1'
        Path   = Join-Path $PSScriptRoot 'Test-PluginCommon.ps1'
        Weight = 40
        CiSafe = $true
    },
    [pscustomobject]@{
        Name   = 'PsUnitScratch'
        Kind   = 'ps1'
        Path   = Join-Path $PSScriptRoot 'Test-PluginCommonScratch.ps1'
        Weight = 35
        CiSafe = $true
    },
    [pscustomobject]@{
        Name   = 'JsUnit'
        Kind   = 'mjs'
        Path   = Join-Path $PSScriptRoot 'Test-PluginCommonJs.mjs'
        Weight = 20
        CiSafe = $true
    },
    [pscustomobject]@{
        Name   = 'PyUnit'
        Kind   = 'py'
        Path   = Join-Path $PSScriptRoot 'Test-PluginCommonPy.py'
        Weight = 15
        CiSafe = $true
    },
    [pscustomobject]@{
        Name       = 'EncodingAndSyntax'
        Kind       = 'custom'
        FilePath   = $psExe
        Arguments  = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $encodingScript, '-RepoRoot', $repoRoot, '-IncludeShared')
        Weight     = 10
        CiSafe     = $true
    },
    [pscustomobject]@{
        Name       = 'Lint'
        Kind       = 'custom'
        FilePath   = $psExe
        Arguments  = @(
            '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $lintScript,
            '-RepoRoot', $repoRoot,
            '-PsPaths', 'ps,test,tests',
            '-EslintTargets', 'js,ui,test,tests',
            '-HasPython',
            '-PythonPaths', 'py,test,tests',
            '-IncludeShared',
            '-AllowMissingTools'
        )
        SerialOnly = $true
        Weight     = 5
        CiSafe     = $true
    }
)

$runOut = Invoke-AgyTestSuiteMatrix `
    -Suites $suites `
    -ProjectName 'Antigravity-PluginCommon' `
    -RepoRoot $repoRoot `
    -Only $Only `
    -Sequential:$Sequential `
    -Order $Order `
    -OrderExplicit:($PSBoundParameters.ContainsKey('Order')) `
    -OrderSeed $OrderSeed `
    -SeedExplicit:($PSBoundParameters.ContainsKey('OrderSeed')) `
    -NoRamTemp:$NoRamTemp `
    -JsonReport $JsonReport `
    -QuietPass:$QuietPass `
    -CiOnly:$CiOnly `
    -OrderSalt 'Run-PluginCommonChecks'

if ($runOut.Summary.TotalFailed -gt 0) {
    exit 1
}
exit 0
