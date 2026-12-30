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
. (Join-Path $repoRoot 'test\TestAssertions.ps1')
. (Join-Path $repoRoot 'test\TestRunnerCore.ps1')

Initialize-TestSuiteState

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

    Register-TestCase 'TestRunnerCore: PSModuleAnalysisCachePath slot seeding, propagation, and temp cleanup' {
        $utf8Bom = New-Object System.Text.UTF8Encoding($true)
        $cacheProbeDir = Join-Path $tempRoot 'mod_cache_probe'
        [void][System.IO.Directory]::CreateDirectory($cacheProbeDir)

        $seedCacheFile = Join-Path $cacheProbeDir 'seed_mod_cache.bin'
        [System.IO.File]::WriteAllText($seedCacheFile, 'seed-cache-content', (New-Object System.Text.UTF8Encoding($false)))

        $cacheScriptA = Join-Path $cacheProbeDir 'CacheA.ps1'
        $cacheScriptB = Join-Path $cacheProbeDir 'CacheB.ps1'
        $cacheBody = @'
#Requires -Version 5.1
Start-Sleep -Milliseconds 350
$p = $env:PSModuleAnalysisCachePath
$exists = (-not [string]::IsNullOrWhiteSpace($p)) -and [System.IO.File]::Exists($p)
Write-Host ("SLOT_CACHE=" + $p)
Write-Host ("CACHE_EXISTS=" + $exists)
exit 0
'@
        [System.IO.File]::WriteAllText($cacheScriptA, $cacheBody, $utf8Bom)
        [System.IO.File]::WriteAllText($cacheScriptB, $cacheBody, $utf8Bom)

        $savedModCache = [System.Environment]::GetEnvironmentVariable('PSModuleAnalysisCachePath', 'Process')
        try {
            $env:PSModuleAnalysisCachePath = $seedCacheFile
            $cacheOut = Invoke-AgyTestSuiteMatrix `
                -Suites @(
                    [pscustomobject]@{ Name = 'CacheA'; Kind = 'ps1'; Path = $cacheScriptA; WorkingDirectory = $cacheProbeDir; Weight = 20; CiSafe = $true },
                    [pscustomobject]@{ Name = 'CacheB'; Kind = 'ps1'; Path = $cacheScriptB; WorkingDirectory = $cacheProbeDir; Weight = 10; CiSafe = $true }
                ) `
                -ProjectName 'PsModCacheProbe' `
                -RepoRoot $cacheProbeDir `
                -MaxWorkers 2 `
                -NoRamTemp `
                -SkipRamScratch `
                -QuietPass

            Assert-Equal $cacheOut.Summary.TotalPassed 2 'ModCache probe suites pass'
            Assert-Equal $cacheOut.Summary.TotalFailed 0 'ModCache probe suites zero failures'
            Assert-Equal ([System.Environment]::GetEnvironmentVariable('PSModuleAnalysisCachePath', 'Process')) $seedCacheFile 'Parent PSModuleAnalysisCachePath restored after run'

            $seenCaches = New-Object System.Collections.Generic.List[string]
            foreach ($res in $cacheOut.Results) {
                Assert-True ($res.Stdout -match 'CACHE_EXISTS=True') "$($res.Name) saw existing seeded cache file"
                Assert-True ($res.Stdout -match 'SLOT_CACHE=([^\r\n]+)') "$($res.Name) reported SLOT_CACHE path"
                $slotPath = $Matches[1].Trim()
                Assert-True ($slotPath -ne $seedCacheFile) "$($res.Name) uses isolated slot copy instead of shared seed"
                Assert-True ($slotPath -match 'agy_ps_cache_[0-9a-f]{8}_\d+$') "$($res.Name) slot cache matches expected naming"
                Assert-True (-not [System.IO.File]::Exists($slotPath)) "$($res.Name) slot cache temp file cleaned up in finally"
                $seenCaches.Add($slotPath)
            }
            Assert-True ($seenCaches[0] -ne $seenCaches[1]) 'Concurrent slots received distinct PSModuleAnalysisCachePath files'
        }
        finally {
            [System.Environment]::SetEnvironmentVariable('PSModuleAnalysisCachePath', $savedModCache, 'Process')
        }
    }

    Register-TestCase 'TestRunnerCore: -RedirectStandardInput gating in New-AgyProcessStartInfo and Invoke-AgyCapturedProcess' {
        $psiNo = New-AgyProcessStartInfo -FilePath 'cmd.exe' -Arguments @('/d', '/c', 'exit 0')
        Assert-True (-not $psiNo.RedirectStandardInput) 'New-AgyProcessStartInfo disables RedirectStandardInput by default'

        $psiYes = New-AgyProcessStartInfo -FilePath 'cmd.exe' -Arguments @('/d', '/c', 'exit 0') -RedirectStandardInput
        Assert-True $psiYes.RedirectStandardInput 'New-AgyProcessStartInfo enables RedirectStandardInput when requested'

        $script:ObservedRedirectFlags = New-Object System.Collections.Generic.List[bool]
        $origStartInfoFn = ${function:New-AgyProcessStartInfo}
        $script:SavedStartInfoFn = $origStartInfoFn
        try {
            Set-Item -Path 'Function:\New-AgyProcessStartInfo' -Value {
                param(
                    [Parameter(Mandatory = $true)][string]$FilePath,
                    [Parameter(Mandatory = $false)][string[]]$Arguments = @(),
                    [Parameter(Mandatory = $false)][string]$RawArguments = '',
                    [Parameter(Mandatory = $false)][string]$WorkingDirectory = '',
                    [Parameter(Mandatory = $false)][AllowNull()][System.Collections.IDictionary]$Environment = $null,
                    [Parameter(Mandatory = $false)][switch]$RedirectStandardInput
                )
                $script:ObservedRedirectFlags.Add([bool]$RedirectStandardInput)
                return & $script:SavedStartInfoFn `
                    -FilePath $FilePath `
                    -Arguments $Arguments `
                    -RawArguments $RawArguments `
                    -WorkingDirectory $WorkingDirectory `
                    -Environment $Environment `
                    -RedirectStandardInput:$RedirectStandardInput
            }

            $noStdinRes = Invoke-AgyCapturedProcess -FilePath 'cmd.exe' -Arguments @('/d', '/c', 'echo NOT_REDIRECTED')
            Assert-Equal $noStdinRes.ExitCode 0 'Invoke-AgyCapturedProcess without -StdIn exits 0'
            Assert-True ($noStdinRes.Stdout -match 'NOT_REDIRECTED') 'Invoke-AgyCapturedProcess without -StdIn captures stdout'

            $psExe = Join-Path $PSHOME 'powershell.exe'
            $withStdinRes = Invoke-AgyCapturedProcess -FilePath $psExe -Arguments @(
                '-NoProfile', '-Command',
                '$line = [Console]::In.ReadToEnd(); Write-Output ("READ:" + $line.Trim())'
            ) -StdIn "hello-stdin`n"
            Assert-Equal $withStdinRes.ExitCode 0 'Invoke-AgyCapturedProcess with -StdIn exits 0'
            Assert-True ($withStdinRes.Stdout -match 'READ:hello-stdin') 'Child received stdin payload when -StdIn provided'
        }
        finally {
            Set-Item -Path 'Function:\New-AgyProcessStartInfo' -Value $origStartInfoFn
        }

        Assert-Equal $script:ObservedRedirectFlags.Count 2 'Observed two New-AgyProcessStartInfo calls'
        Assert-True (-not $script:ObservedRedirectFlags[0]) 'Invoke-AgyCapturedProcess without -StdIn passes RedirectStandardInput=$false'
        Assert-True $script:ObservedRedirectFlags[1] 'Invoke-AgyCapturedProcess with -StdIn passes RedirectStandardInput=$true'
    }

    Register-TestCase 'TestRunnerCore: gated hoisted AGY_NODE_PATH (UsesNode) and SIDECAR_SDK_LOADER env probing & restore' {
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        $probeDir = Join-Path $tempRoot 'gated_env_probe'
        $mockBin = Join-Path $probeDir 'bin'
        $mockAppData = Join-Path $probeDir 'appdata'
        $mockSdkDir = Join-Path $mockAppData 'lib\node_modules\sidecar_sdk'
        foreach ($d in @($mockBin, $mockSdkDir)) {
            [void][System.IO.Directory]::CreateDirectory($d)
        }
        $fakeNodeCmd = Join-Path $mockBin 'agy-node.cmd'
        $fakeLoaderJs = Join-Path $mockSdkDir 'register_loader.js'
        [System.IO.File]::WriteAllText($fakeNodeCmd, "@echo off`r`n", $utf8NoBom)
        [System.IO.File]::WriteAllText($fakeLoaderJs, "export {};`n", $utf8NoBom)

        $cmdProbeArgs = @('/d', '/c', '(if defined AGY_NODE_PATH (echo NODE=%AGY_NODE_PATH%) else (echo NODE=)) & (if defined SIDECAR_SDK_LOADER (echo SDK=%SIDECAR_SDK_LOADER%) else (echo SDK=))')

        $savedPath = [System.Environment]::GetEnvironmentVariable('PATH', 'Process')
        $savedNode = [System.Environment]::GetEnvironmentVariable('AGY_NODE_PATH', 'Process')
        $savedSdk = [System.Environment]::GetEnvironmentVariable('SIDECAR_SDK_LOADER', 'Process')
        $savedAppData = [System.Environment]::GetEnvironmentVariable('ANTIGRAVITY_APP_DATA_DIR', 'Process')
        $savedCi = [System.Environment]::GetEnvironmentVariable('CI', 'Process')
        $savedGh = [System.Environment]::GetEnvironmentVariable('GITHUB_ACTIONS', 'Process')
        try {
            $env:PATH = "$mockBin;$savedPath"
            $env:ANTIGRAVITY_APP_DATA_DIR = $mockAppData
            Remove-Item Env:\AGY_NODE_PATH -ErrorAction SilentlyContinue
            Remove-Item Env:\SIDECAR_SDK_LOADER -ErrorAction SilentlyContinue
            Remove-Item Env:\CI -ErrorAction SilentlyContinue
            Remove-Item Env:\GITHUB_ACTIONS -ErrorAction SilentlyContinue

            # 1. Plain custom suite without UsesNode / UseSidecarLoader -> neither env probed
            $noOptOut = Invoke-AgyTestSuiteMatrix `
                -Suites @([pscustomobject]@{ Name = 'NoOpt'; Kind = 'custom'; FilePath = 'cmd.exe'; Arguments = $cmdProbeArgs; CiSafe = $true }) `
                -ProjectName 'ProbeNoOpt' -RepoRoot $probeDir -NoRamTemp -SkipRamScratch -QuietPass
            Assert-Equal $noOptOut.Summary.TotalPassed 1 'NoOpt passes'
            Assert-True ($noOptOut.Results[0].Stdout -match '(?m)^NODE=\s*$') 'AGY_NODE_PATH not probed when UsesNode is unset'
            Assert-True ($noOptOut.Results[0].Stdout -match '(?m)^SDK=\s*$') 'SIDECAR_SDK_LOADER not probed when UseSidecarLoader is unset'

            # 2. UsesNode + UseSidecarLoader with -CiOnly -> AGY_NODE_PATH probed, SIDECAR_SDK_LOADER gated off
            $ciOut = Invoke-AgyTestSuiteMatrix `
                -Suites @([pscustomobject]@{ Name = 'CiOpt'; Kind = 'custom'; FilePath = 'cmd.exe'; Arguments = $cmdProbeArgs; UsesNode = $true; UseSidecarLoader = $true; CiSafe = $true }) `
                -ProjectName 'ProbeCiOpt' -RepoRoot $probeDir -CiOnly -NoRamTemp -SkipRamScratch -QuietPass
            Assert-Equal $ciOut.Summary.TotalPassed 1 'CiOpt passes'
            Assert-True ($ciOut.Results[0].Stdout -match ("NODE=" + [regex]::Escape($fakeNodeCmd))) 'UsesNode=true probes AGY_NODE_PATH even under -CiOnly'
            Assert-True ($ciOut.Results[0].Stdout -match '(?m)^SDK=\s*$') '-CiOnly gates off SIDECAR_SDK_LOADER probing'
            Assert-True ($null -eq [System.Environment]::GetEnvironmentVariable('AGY_NODE_PATH', 'Process')) 'AGY_NODE_PATH restored to unset'

            # 3. UsesNode + UseSidecarLoader without -CiOnly -> both probed (local path, not file:///) and restored in finally
            $localOut = Invoke-AgyTestSuiteMatrix `
                -Suites @([pscustomobject]@{ Name = 'LocalOpt'; Kind = 'custom'; FilePath = 'cmd.exe'; Arguments = $cmdProbeArgs; UsesNode = $true; UseSidecarLoader = $true; CiSafe = $true }) `
                -ProjectName 'ProbeLocalOpt' -RepoRoot $probeDir -NoRamTemp -SkipRamScratch -QuietPass
            Assert-Equal $localOut.Summary.TotalPassed 1 'LocalOpt passes'
            Assert-True ($localOut.Results[0].Stdout -match ("NODE=" + [regex]::Escape($fakeNodeCmd))) 'AGY_NODE_PATH probed locally'
            Assert-True ($localOut.Results[0].Stdout -match ("SDK=" + [regex]::Escape($fakeLoaderJs))) 'SIDECAR_SDK_LOADER receives filesystem path (not file:/// URI)'
            Assert-True (-not ($localOut.Results[0].Stdout -match 'SDK=file:///')) 'SIDECAR_SDK_LOADER is never a file:/// URI'
            Assert-True ($null -eq [System.Environment]::GetEnvironmentVariable('AGY_NODE_PATH', 'Process')) 'AGY_NODE_PATH restored after run'
            Assert-True ($null -eq [System.Environment]::GetEnvironmentVariable('SIDECAR_SDK_LOADER', 'Process')) 'SIDECAR_SDK_LOADER restored after run'
        }
        finally {
            [System.Environment]::SetEnvironmentVariable('PATH', $savedPath, 'Process')
            [System.Environment]::SetEnvironmentVariable('AGY_NODE_PATH', $savedNode, 'Process')
            [System.Environment]::SetEnvironmentVariable('SIDECAR_SDK_LOADER', $savedSdk, 'Process')
            [System.Environment]::SetEnvironmentVariable('ANTIGRAVITY_APP_DATA_DIR', $savedAppData, 'Process')
            [System.Environment]::SetEnvironmentVariable('CI', $savedCi, 'Process')
            [System.Environment]::SetEnvironmentVariable('GITHUB_ACTIONS', $savedGh, 'Process')
        }
    }

    Register-TestCase 'TestRunnerCore: single-suite -Only without -Sequential under StrictMode' {
        $utf8Bom = New-Object System.Text.UTF8Encoding($true)
        $onlyDir = Join-Path $tempRoot 'strict_single_only'
        [void][System.IO.Directory]::CreateDirectory($onlyDir)
        $sOne = Join-Path $onlyDir 'SuiteOne.ps1'
        $sTwo = Join-Path $onlyDir 'SuiteTwo.ps1'
        [System.IO.File]::WriteAllText($sOne, "Write-Host '[PASS] suite_one'`r`nexit 0`r`n", $utf8Bom)
        [System.IO.File]::WriteAllText($sTwo, "throw 'SuiteTwo should not run'`r`n", $utf8Bom)

        $suites = @(
            [pscustomobject]@{ Name = 'SuiteOne'; Kind = 'ps1'; Path = $sOne; Weight = 20; CiSafe = $true },
            [pscustomobject]@{ Name = 'SuiteTwo'; Kind = 'ps1'; Path = $sTwo; Weight = 10; CiSafe = $true }
        )

        # Both 1-element array and scalar string -Only without -Sequential under Set-StrictMode -Version Latest
        $resArr = Invoke-AgyTestSuiteMatrix -Suites $suites -Only @('SuiteOne') -ProjectName 'StrictSingleArr' -RepoRoot $onlyDir -NoRamTemp -SkipRamScratch -QuietPass
        Assert-Equal $resArr.Summary.TotalPassed 1 'Single-suite array -Only passes'
        Assert-Equal $resArr.Summary.TotalFailed 0 'Single-suite array -Only zero failures'
        Assert-Equal $resArr.Results.Count 1 'Single-suite array -Only runs exactly one suite'
        Assert-Equal $resArr.Results[0].Name 'SuiteOne' 'Single-suite array -Only ran SuiteOne'

        $resScalar = Invoke-AgyTestSuiteMatrix -Suites $suites -Only 'SuiteOne' -ProjectName 'StrictSingleScalar' -RepoRoot $onlyDir -NoRamTemp -SkipRamScratch -QuietPass
        Assert-Equal $resScalar.Summary.TotalPassed 1 'Single-suite scalar -Only passes'
        Assert-Equal $resScalar.Results.Count 1 'Single-suite scalar -Only runs exactly one suite'
    }

    Invoke-RegisteredTestCases -Salt 'Test-PluginCommonRunner'
}
finally {
    if (Test-Path -LiteralPath $tempRoot) {
        Remove-DirectoryReparseSafe -Path $tempRoot
    }
}

Complete-TestSuite -SuiteName 'Test-PluginCommonRunner.ps1'
