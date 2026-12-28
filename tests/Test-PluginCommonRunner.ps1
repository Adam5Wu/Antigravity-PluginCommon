#Requires -Version 5.1
<#
.SYNOPSIS
    Unit tests for test/TestRunnerCore.ps1 (CPU/SMT worker sizing and persistent ps1 worker reuse/isolation).
#>
[CmdletBinding(PositionalBinding = $false)]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repoRoot = Split-Path -Parent $PSScriptRoot
. (Join-Path $repoRoot 'ps\SafeDelete.ps1')
. (Join-Path $repoRoot 'test\TestRunnerCore.ps1')

$script:Passed = 0
$script:Failed = 0

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) {
        throw "Assertion failed: $Message"
    }
}

function Assert-Equal {
    param($Actual, $Expected, [string]$Message)
    if ($Actual -ne $Expected) {
        throw "Assertion failed ($Message): expected '$Expected', got '$Actual'."
    }
}

function Invoke-TestCase {
    param([string]$Name, [scriptblock]$Body)
    try {
        & $Body
        $script:Passed++
        Write-Host ("  [PASS] {0}" -f $Name) -ForegroundColor Green
    }
    catch {
        $script:Failed++
        Write-Host ("  [FAIL] {0}: {1}" -f $Name, $_.Exception.Message) -ForegroundColor Red
    }
}

function Register-TestCase {
    param([string]$Name, [scriptblock]$Body)
    $script:RegisteredCases.Add([pscustomobject]@{
        Name = $Name
        Body = $Body
    })
}

$script:RegisteredCases = New-Object System.Collections.Generic.List[object]

$tempRoot = Join-Path ([System.IO.Path]::GetTempPath()) ('pc_ps_runner_' + [Guid]::NewGuid().ToString('N'))
[void][System.IO.Directory]::CreateDirectory($tempRoot)

try {
    Register-TestCase 'TestRunnerCore: Resolve-AgyTestMaxWorkers CPU/SMT auto-detection and precedence' {
        # 1. Bare-metal 8c/16t HT local -> floor(8 + 0.5*8) - 1 = 11
        $bmHt = @([pscustomobject]@{ NumberOfCores = 8; NumberOfLogicalProcessors = 16; Name = 'AMD Ryzen 7 5800X' })
        Assert-Equal (Resolve-AgyTestMaxWorkers -Processors $bmHt -HypervisorPresent $false -EnvMaxWorkers '' -EnvCpuSmt '' -IsCi:$false) 11 'Bare-metal 8c/16t local'

        # 2. Bare-metal 8c/8t non-HT local -> 8 - 1 = 7
        $bmNonHt = @([pscustomobject]@{ NumberOfCores = 8; NumberOfLogicalProcessors = 8; Name = 'Intel(R) Core(TM) i7-9700K CPU' })
        Assert-Equal (Resolve-AgyTestMaxWorkers -Processors $bmNonHt -HypervisorPresent $false -EnvMaxWorkers '' -EnvCpuSmt '' -IsCi:$false) 7 'Bare-metal 8c/8t non-HT local'

        # 3. Hybrid 6P+8E HT+non-HT (14c/20t) local -> floor(14 + 0.5*6) - 1 = 16
        $hybrid = @([pscustomobject]@{ NumberOfCores = 14; NumberOfLogicalProcessors = 20; Name = '12th Gen Intel(R) Core(TM) i5-12600K' })
        Assert-Equal (Resolve-AgyTestMaxWorkers -Processors $hybrid -HypervisorPresent $false -EnvMaxWorkers '' -EnvCpuSmt '' -IsCi:$false) 16 'Hybrid 14c/20t local'

        # 4. Flat Hyper-V SMT fallback: Xeon D-1521 8/8 local -> floor(4*1.5) - 1 = 5
        $vmXeon = @([pscustomobject]@{ NumberOfCores = 8; NumberOfLogicalProcessors = 8; Name = 'Intel(R) Xeon(R) CPU D-1521 @ 2.40GHz' })
        Assert-Equal (Resolve-AgyTestMaxWorkers -Processors $vmXeon -HypervisorPresent $true -EnvMaxWorkers '' -EnvCpuSmt '' -IsCi:$false) 5 'Hyper-V Xeon 8vCPU local'

        # 5. Flat Hyper-V non-HT exclusion: Celeron VM 8/8 local -> 8 - 1 = 7
        $vmCeleron = @([pscustomobject]@{ NumberOfCores = 8; NumberOfLogicalProcessors = 8; Name = 'Intel(R) Celeron(R) J4125' })
        Assert-Equal (Resolve-AgyTestMaxWorkers -Processors $vmCeleron -HypervisorPresent $true -EnvMaxWorkers '' -EnvCpuSmt '' -IsCi:$false) 7 'Hyper-V Celeron 8vCPU local'

        # 6. AGY_CPU_SMT override (1 vs 0) on flat topology
        Assert-Equal (Resolve-AgyTestMaxWorkers -Processors $vmCeleron -HypervisorPresent $true -EnvMaxWorkers '' -EnvCpuSmt '1' -IsCi:$false) 5 'AGY_CPU_SMT=1 forces SMT sizing'
        Assert-Equal (Resolve-AgyTestMaxWorkers -Processors $vmXeon -HypervisorPresent $true -EnvMaxWorkers '' -EnvCpuSmt '0' -IsCi:$false) 7 'AGY_CPU_SMT=0 forces non-HT sizing'

        # 7. CI (reserve=0) vs local (reserve=1): 4-vCPU Xeon CI -> 3; WMI failure fallback
        $ciXeon = @([pscustomobject]@{ NumberOfCores = 4; NumberOfLogicalProcessors = 4; Name = 'AMD EPYC 7763 64-Core Processor' })
        Assert-Equal (Resolve-AgyTestMaxWorkers -Processors $ciXeon -HypervisorPresent $true -EnvMaxWorkers '' -EnvCpuSmt '' -IsCi:$true) 3 'CI 4-vCPU EPYC uses 0 reserve'
        Assert-Equal (Resolve-AgyTestMaxWorkers -Processors $ciXeon -HypervisorPresent $true -EnvMaxWorkers '' -EnvCpuSmt '' -IsCi:$false) 2 'Local 4-vCPU EPYC reserves 1 core'
        Assert-Equal (Resolve-AgyTestMaxWorkers -Processors @() -HypervisorPresent $false -LogicalProcessorFallback 6 -EnvMaxWorkers '' -EnvCpuSmt '' -IsCi:$true) 6 'WMI failure fallback uses logical count'

        # 8. AGY_TEST_MAX_WORKERS override & explicit -MaxWorkers precedence
        Assert-Equal (Resolve-AgyTestMaxWorkers -Processors $vmXeon -HypervisorPresent $true -EnvMaxWorkers '9' -EnvCpuSmt '' -IsCi:$false) 9 'AGY_TEST_MAX_WORKERS overrides auto-detection'
        Assert-Equal (Resolve-AgyTestMaxWorkers -MaxWorkers 2 -Processors $vmXeon -HypervisorPresent $true -EnvMaxWorkers '9' -EnvCpuSmt '' -IsCi:$false) 2 'Explicit -MaxWorkers overrides AGY_TEST_MAX_WORKERS'
    }

    Register-TestCase 'TestRunnerCore: persistent ps1 worker pool reuse, Runspace/env/CWD isolation, and IsolatedProcess opt-out' {
        $utf8Bom = New-Object System.Text.UTF8Encoding($true)
        $reuseDir = Join-Path $tempRoot 'ps_pool_reuse'
        $subDir = Join-Path $reuseDir 'nested_cwd'
        [void][System.IO.Directory]::CreateDirectory($subDir)

        $suiteA = Join-Path $reuseDir 'SuiteA.ps1'
        $suiteB = Join-Path $reuseDir 'SuiteB.ps1'
        $suiteC = Join-Path $reuseDir 'SuiteC.ps1'

        [System.IO.File]::WriteAllText($suiteA, @"
#Requires -Version 5.1
Set-StrictMode -Version Latest
Write-Host ("PID=" + `$PID)
`$env:AGY_LEAK_VAR = 'leaked_val'
`$env:AGY_KEEP_VAR = 'mutated'
Remove-Item Env:\AGY_DROP_VAR -ErrorAction SilentlyContinue
Set-Location -LiteralPath '$subDir'
function global:Get-AgyLeakedFn { return 'leaked' }
`$global:AgyLeakedVar = 99
& cmd.exe /d /c "exit 7" | Out-Null
Write-Output '[PASS] suite_a_eof'
"@, $utf8Bom)

        [System.IO.File]::WriteAllText($suiteB, @'
#Requires -Version 5.1
param(
    [string]$ModeTag = '',
    [switch]$FlagSwitch
)
Set-StrictMode -Version Latest
if ($null -ne $env:AGY_LEAK_VAR) { throw "AGY_LEAK_VAR leaked: $($env:AGY_LEAK_VAR)" }
if ($env:AGY_KEEP_VAR -ne 'keep_orig') { throw "AGY_KEEP_VAR corrupted: $($env:AGY_KEEP_VAR)" }
if ($env:AGY_DROP_VAR -ne 'drop_orig') { throw "AGY_DROP_VAR not restored: $($env:AGY_DROP_VAR)" }
if ((Get-Location).ProviderPath -ne $PSScriptRoot) { throw "CWD leaked: $((Get-Location).ProviderPath)" }
if ($null -ne (Get-Command 'Get-AgyLeakedFn' -ErrorAction SilentlyContinue)) { throw 'Function leaked across Runspaces' }
if (Test-Path 'Variable:\global:AgyLeakedVar') { throw 'Global variable leaked across Runspaces' }
if ($ModeTag -ne 'named_ok' -or (-not $FlagSwitch)) { throw "Params failed: ModeTag=$ModeTag FlagSwitch=$FlagSwitch" }
Write-Host ("PID=" + $PID)
Write-Host '[PASS] suite_b_isolated'
exit 0
'@, $utf8Bom)

        [System.IO.File]::WriteAllText($suiteC, @'
Write-Host ("PID=" + $PID)
Write-Host '[PASS] suite_c_isolated_process'
exit 0
'@, $utf8Bom)

        $savedKeep = [System.Environment]::GetEnvironmentVariable('AGY_KEEP_VAR', 'Process')
        $savedDrop = [System.Environment]::GetEnvironmentVariable('AGY_DROP_VAR', 'Process')
        $savedLeak = [System.Environment]::GetEnvironmentVariable('AGY_LEAK_VAR', 'Process')
        try {
            $env:AGY_KEEP_VAR = 'keep_orig'
            $env:AGY_DROP_VAR = 'drop_orig'
            Remove-Item Env:\AGY_LEAK_VAR -ErrorAction SilentlyContinue

            $reuseOut = Invoke-AgyTestSuiteMatrix `
                -Suites @(
                    [pscustomobject]@{ Name = 'SuiteA'; Kind = 'ps1'; Path = $suiteA; WorkingDirectory = $reuseDir; Weight = 100; CiSafe = $true },
                    [pscustomobject]@{ Name = 'SuiteB'; Kind = 'ps1'; Path = $suiteB; WorkingDirectory = $reuseDir; Arguments = @('-ModeTag', 'named_ok', '-FlagSwitch'); Weight = 80; CiSafe = $true },
                    [pscustomobject]@{ Name = 'SuiteC'; Kind = 'ps1'; Path = $suiteC; WorkingDirectory = $reuseDir; IsolatedProcess = $true; Weight = 60; CiSafe = $true }
                ) `
                -ProjectName 'PsPoolReuse' `
                -RepoRoot $reuseDir `
                -MaxWorkers 1 `
                -NoRamTemp `
                -SkipRamScratch `
                -QuietPass

            Assert-Equal $reuseOut.Summary.TotalPassed 3 'Reuse & isolation suites pass'
            Assert-Equal $reuseOut.Summary.TotalFailed 0 'Reuse & isolation suites zero failures'
            $rA = $reuseOut.Results | Where-Object { $_.Name -eq 'SuiteA' } | Select-Object -First 1
            $rB = $reuseOut.Results | Where-Object { $_.Name -eq 'SuiteB' } | Select-Object -First 1
            $rC = $reuseOut.Results | Where-Object { $_.Name -eq 'SuiteC' } | Select-Object -First 1
            Assert-True ($rA.Stdout -match 'PID=(\d+)') 'SuiteA reports PID'
            $pidA = $Matches[1]
            Assert-True ($rB.Stdout -match 'PID=(\d+)') 'SuiteB reports PID'
            $pidB = $Matches[1]
            Assert-True ($rC.Stdout -match 'PID=(\d+)') 'SuiteC reports PID'
            $pidC = $Matches[1]
            Assert-Equal $pidB $pidA 'SuiteA and SuiteB reuse the same persistent worker PID'
            Assert-True ($pidC -ne $pidA) 'IsolatedProcess=true runs in a distinct OS process PID'
        }
        finally {
            [System.Environment]::SetEnvironmentVariable('AGY_KEEP_VAR', $savedKeep, 'Process')
            [System.Environment]::SetEnvironmentVariable('AGY_DROP_VAR', $savedDrop, 'Process')
            [System.Environment]::SetEnvironmentVariable('AGY_LEAK_VAR', $savedLeak, 'Process')
        }
    }

    Invoke-OrderedTestCases -Cases @($script:RegisteredCases.ToArray()) -Salt 'Test-PluginCommonRunner' -InvokeCase {
        param($caseItem)
        Invoke-TestCase -Name $caseItem.Name -Body $caseItem.Body
    }
}
finally {
    if (Test-Path -LiteralPath $tempRoot) {
        Remove-DirectoryReparseSafe -Path $tempRoot
    }
}

Write-Host ''
Write-Host ("Test-PluginCommonRunner.ps1: {0} passed, {1} failed." -f $script:Passed, $script:Failed) -ForegroundColor $(if ($script:Failed -eq 0) { 'Green' } else { 'Red' })
if ($script:Failed -gt 0) {
    exit 1
}
