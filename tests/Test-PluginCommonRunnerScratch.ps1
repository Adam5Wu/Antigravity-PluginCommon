#Requires -Version 5.1
<#
.SYNOPSIS
    Integration tests for Invoke-AgyTestSuiteMatrix RAM scratch failure retention,
    uncaught-exception retention, QuietPass notice behavior, and AlwaysClean opt-out.
#>
[CmdletBinding(PositionalBinding = $false)]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repoRoot = Split-Path -Parent $PSScriptRoot
. (Join-Path $repoRoot 'ps\SafeDelete.ps1')
. (Join-Path $repoRoot 'ps\TestRamScratch.ps1')
. (Join-Path $repoRoot 'test\TestAssertions.ps1')
. (Join-Path $repoRoot 'test\TestRunnerCore.ps1')

Initialize-TestSuiteState

function New-MockSubstDrive {
    param([Parameter(Mandatory = $true)][string]$TargetDir)
    foreach ($ltr in @('Z', 'Y', 'X', 'W', 'V', 'U', 'T', 'S', 'Q', 'P', 'N', 'M')) {
        if ($null -ne (Get-PSDrive -Name $ltr -ErrorAction SilentlyContinue)) { continue }
        if ([System.IO.Directory]::Exists("${ltr}:\")) { continue }
        $global:LASTEXITCODE = 0
        & subst.exe "${ltr}:" $TargetDir 2>$null | Out-Null
        if ($LASTEXITCODE -eq 0 -and [System.IO.Directory]::Exists("${ltr}:\")) {
            return $ltr
        }
    }
    throw 'No free drive letter available for mock subst RAMDisk.'
}

function Remove-MockSubstDrive {
    param([AllowEmptyString()][string]$DriveLetter)
    if (-not [string]::IsNullOrWhiteSpace($DriveLetter)) {
        try { & subst.exe "${DriveLetter}:" /d 2>$null | Out-Null } catch {}
    }
}

$tempRoot = Join-Path ([System.IO.Path]::GetTempPath()) ('pc_ps_rscratch_' + [Guid]::NewGuid().ToString('N'))
[void][System.IO.Directory]::CreateDirectory($tempRoot)

try {
    Register-TestCase 'RunnerScratch: failing probe retains scratch + .crb-retained.json + QuietPass notice; passing probe deletes' {
        $caseDir = Join-Path $tempRoot 'runner_fail_retain'
        $substBack = Join-Path $caseDir 'subst_back'
        $crbData = Join-Path $caseDir 'crb_data'
        $origMockTemp = Join-Path $caseDir 'orig_temp'
        $suitesDir = Join-Path $caseDir 'suites'
        foreach ($d in @($substBack, $crbData, $origMockTemp, $suitesDir)) {
            [void][System.IO.Directory]::CreateDirectory($d)
        }

        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        $utf8Bom = New-Object System.Text.UTF8Encoding($true)
        $failProbe = Join-Path $suitesDir 'FailProbe.ps1'
        $passProbe = Join-Path $suitesDir 'PassProbe.ps1'
        [System.IO.File]::WriteAllText($failProbe, @"
Set-StrictMode -Version Latest
[System.IO.File]::WriteAllText((Join-Path `$env:TEMP 'fail-artifact.txt'), 'kept-on-fail', (New-Object System.Text.UTF8Encoding(`$false)))
Write-Host '[FAIL] intentional_probe_failure'
exit 7
"@, $utf8Bom)
        [System.IO.File]::WriteAllText($passProbe, @"
Set-StrictMode -Version Latest
[System.IO.File]::WriteAllText((Join-Path `$env:TEMP 'pass-artifact.txt'), 'wiped-on-pass', (New-Object System.Text.UTF8Encoding(`$false)))
Write-Host '[PASS] intentional_probe_pass'
exit 0
"@, $utf8Bom)

        $envKeys = @(
            'CACHED_RAM_BUILD_DATA_DIR', 'TEMP', 'TMP',
            'AGY_TEST_FIXED_TEMP_DIR', 'CRB_TEST_FIXED_TEMP_DIR',
            'AGY_TEST_RAM_SCRATCH_ACTIVE', 'AGY_TEST_ALWAYS_CLEAN',
            'PYTHONDONTWRITEBYTECODE', 'CI', 'GITHUB_ACTIONS'
        )
        $savedEnv = @{}
        foreach ($k in $envKeys) {
            $savedEnv[$k] = [System.Environment]::GetEnvironmentVariable($k, 'Process')
        }

        $drive = ''
        try {
            $drive = New-MockSubstDrive -TargetDir $substBack
            $ramRoot = "${drive}:\rs_root"
            $locksDir = Join-Path $ramRoot 'tests\.locks'
            [void][System.IO.Directory]::CreateDirectory($locksDir)
            [System.IO.File]::WriteAllText((Join-Path $crbData 'config.json'), (@{
                schemaVersion = 1
                state         = 'active'
                pendingJob    = $null
                volume        = @{ driveLetter = $drive }
                build         = @{ rootSubfolder = 'rs_root'; lowSpaceWarnPct = 5 }
            } | ConvertTo-Json -Depth 4), $utf8NoBom)

            $env:CACHED_RAM_BUILD_DATA_DIR = $crbData
            $env:TEMP = $origMockTemp
            $env:TMP = $origMockTemp
            Remove-Item Env:\AGY_TEST_RAM_SCRATCH_ACTIVE -ErrorAction SilentlyContinue
            Remove-Item Env:\AGY_TEST_ALWAYS_CLEAN -ErrorAction SilentlyContinue
            Remove-Item Env:\CI -ErrorAction SilentlyContinue
            Remove-Item Env:\GITHUB_ACTIONS -ErrorAction SilentlyContinue

            # 1. Failing probe with -QuietPass still retains scratch, writes .crb-retained.json, deletes lock, and prints notice
            $script:CapturedFailScratch = $null
            $allFailOut = @(Invoke-AgyTestSuiteMatrix `
                -Suites @([pscustomobject]@{ Name = 'FailProbe'; Kind = 'ps1'; Path = $failProbe; Weight = 10; CiSafe = $true }) `
                -ProjectName 'RunnerFailProj' `
                -RepoRoot $suitesDir `
                -NoTestQueue `
                -SkipMemWarmup `
                -QuietPass `
                -OnBeforeRun {
                    param($ctx)
                    $script:CapturedFailScratch = $ctx.RamScratch
                } 6>&1)

            $failRes = $allFailOut | Where-Object { -not ($_ -is [System.Management.Automation.InformationRecord]) } | Select-Object -Last 1
            $failHost = (@($allFailOut | Where-Object { $_ -is [System.Management.Automation.InformationRecord] } | ForEach-Object { $_.ToString() })) -join "`n"

            Assert-Equal $failRes.Summary.TotalFailed 1 'FailProbe counts 1 failure'
            Assert-True ($null -ne $script:CapturedFailScratch -and $script:CapturedFailScratch.Active) 'RAM scratch activated for FailProbe'
            $failRunDir = $script:CapturedFailScratch.RunDir
            $failLock = $script:CapturedFailScratch.LockPath
            $failMeta = Join-Path $failRunDir '.crb-retained.json'

            Assert-True ([System.IO.Directory]::Exists($failRunDir)) 'Retained runDir preserved after suite failure'
            Assert-True ([System.IO.File]::Exists((Join-Path $failRunDir 'fail-artifact.txt'))) 'Probe artifact preserved in retained runDir'
            Assert-True (-not [System.IO.File]::Exists($failLock)) 'Process lock removed after suite failure'
            Assert-True ([System.IO.File]::Exists($failMeta)) '.crb-retained.json written after suite failure'

            $metaObj = ([System.IO.File]::ReadAllText($failMeta, $utf8NoBom)) | ConvertFrom-Json
            Assert-Equal ([int]$metaObj.schemaVersion) 1 'Retention schemaVersion is 1'
            Assert-Equal $metaObj.status 'failed' 'Retention status is failed'
            Assert-Equal $metaObj.project 'RunnerFailProj' 'Retention project matches'
            Assert-Equal ([int]$metaObj.exitCode) 7 'Retention exitCode matches failing suite exit code 7'
            $finDt = [DateTime]::Parse($metaObj.finishedAtUtc, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime()
            $expDt = [DateTime]::Parse($metaObj.expiresAtUtc, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime()
            Assert-Equal ([int][Math]::Round(($expDt - $finDt).TotalSeconds)) 600 'Retention TTL defaults to 600s'

            Assert-True ($failHost -match [regex]::Escape($failRunDir)) 'Retention notice printed even when -QuietPass is set'
            Assert-True ($failHost -match 'Retained failed test scratch') 'Retention notice includes expected prefix under -QuietPass'
            Assert-Equal $env:TEMP $origMockTemp 'TEMP restored after failing run'
            Assert-True ($null -eq [System.Environment]::GetEnvironmentVariable('AGY_TEST_RAM_SCRATCH_ACTIVE', 'Process')) 'AGY_TEST_RAM_SCRATCH_ACTIVE cleared'
            Remove-DirectoryReparseSafe -Path $failRunDir

            # 2. Passing probe deletes runDir and lock immediately
            $script:CapturedPassScratch = $null
            $allPassOut = @(Invoke-AgyTestSuiteMatrix `
                -Suites @([pscustomobject]@{ Name = 'PassProbe'; Kind = 'ps1'; Path = $passProbe; Weight = 10; CiSafe = $true }) `
                -ProjectName 'RunnerPassProj' `
                -RepoRoot $suitesDir `
                -NoTestQueue `
                -SkipMemWarmup `
                -QuietPass `
                -OnBeforeRun {
                    param($ctx)
                    $script:CapturedPassScratch = $ctx.RamScratch
                } 6>&1)

            $passRes = $allPassOut | Where-Object { -not ($_ -is [System.Management.Automation.InformationRecord]) } | Select-Object -Last 1
            $passHost = (@($allPassOut | Where-Object { $_ -is [System.Management.Automation.InformationRecord] } | ForEach-Object { $_.ToString() })) -join "`n"
            Assert-Equal $passRes.Summary.TotalPassed 1 'PassProbe counts 1 pass'
            Assert-True ($null -ne $script:CapturedPassScratch -and $script:CapturedPassScratch.Active) 'RAM scratch activated for PassProbe'
            Assert-True (-not [System.IO.Directory]::Exists($script:CapturedPassScratch.RunDir)) 'Passing probe deletes runDir immediately'
            Assert-True (-not [System.IO.File]::Exists($script:CapturedPassScratch.LockPath)) 'Passing probe deletes lock file'
            Assert-True (-not ($passHost -match 'Retained failed test scratch')) 'Passing probe emits no retention notice'
        }
        finally {
            foreach ($k in $envKeys) {
                if ($null -eq $savedEnv[$k]) {
                    [System.Environment]::SetEnvironmentVariable($k, $null, 'Process')
                }
                else {
                    [System.Environment]::SetEnvironmentVariable($k, $savedEnv[$k], 'Process')
                }
            }
            Remove-MockSubstDrive -DriveLetter $drive
        }
    }

    Register-TestCase 'RunnerScratch: uncaught exception after Enter-TestRamScratch retains scratch as failed (exitCode 1)' {
        $caseDir = Join-Path $tempRoot 'runner_uncaught_exc'
        $substBack = Join-Path $caseDir 'subst_back'
        $crbData = Join-Path $caseDir 'crb_data'
        $origMockTemp = Join-Path $caseDir 'orig_temp'
        $suitesDir = Join-Path $caseDir 'suites'
        foreach ($d in @($substBack, $crbData, $origMockTemp, $suitesDir)) {
            [void][System.IO.Directory]::CreateDirectory($d)
        }

        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        $utf8Bom = New-Object System.Text.UTF8Encoding($true)
        $dummyProbe = Join-Path $suitesDir 'DummyProbe.ps1'
        [System.IO.File]::WriteAllText($dummyProbe, "Write-Host '[PASS] dummy'`r`nexit 0`r`n", $utf8Bom)

        $envKeys = @(
            'CACHED_RAM_BUILD_DATA_DIR', 'TEMP', 'TMP',
            'AGY_TEST_FIXED_TEMP_DIR', 'CRB_TEST_FIXED_TEMP_DIR',
            'AGY_TEST_RAM_SCRATCH_ACTIVE', 'AGY_TEST_ALWAYS_CLEAN',
            'PYTHONDONTWRITEBYTECODE', 'CI', 'GITHUB_ACTIONS'
        )
        $savedEnv = @{}
        foreach ($k in $envKeys) {
            $savedEnv[$k] = [System.Environment]::GetEnvironmentVariable($k, 'Process')
        }

        $drive = ''
        try {
            $drive = New-MockSubstDrive -TargetDir $substBack
            $ramRoot = "${drive}:\exc_root"
            [void][System.IO.Directory]::CreateDirectory((Join-Path $ramRoot 'tests\.locks'))
            [System.IO.File]::WriteAllText((Join-Path $crbData 'config.json'), (@{
                schemaVersion = 1
                state         = 'active'
                pendingJob    = $null
                volume        = @{ driveLetter = $drive }
                build         = @{ rootSubfolder = 'exc_root'; lowSpaceWarnPct = 5 }
            } | ConvertTo-Json -Depth 4), $utf8NoBom)

            $env:CACHED_RAM_BUILD_DATA_DIR = $crbData
            $env:TEMP = $origMockTemp
            $env:TMP = $origMockTemp
            Remove-Item Env:\AGY_TEST_RAM_SCRATCH_ACTIVE -ErrorAction SilentlyContinue
            Remove-Item Env:\AGY_TEST_ALWAYS_CLEAN -ErrorAction SilentlyContinue
            Remove-Item Env:\CI -ErrorAction SilentlyContinue
            Remove-Item Env:\GITHUB_ACTIONS -ErrorAction SilentlyContinue

            $script:CapturedExcScratch = $null
            $excState = @{ Error = '' }
            $excHost = @(& {
                try {
                    $null = Invoke-AgyTestSuiteMatrix `
                        -Suites @([pscustomobject]@{ Name = 'DummyProbe'; Kind = 'ps1'; Path = $dummyProbe; Weight = 10; CiSafe = $true }) `
                        -ProjectName 'RunnerExcProj' `
                        -RepoRoot $suitesDir `
                        -NoTestQueue `
                        -SkipMemWarmup `
                        -QuietPass `
                        -OnBeforeRun {
                            param($ctx)
                            $script:CapturedExcScratch = $ctx.RamScratch
                            [System.IO.File]::WriteAllText((Join-Path $ctx.RamScratch.RunDir 'pre-throw.log'), 'before-throw', (New-Object System.Text.UTF8Encoding($false)))
                            throw 'simulated_uncaught_runner_exception'
                        }
                }
                catch {
                    $excState.Error = $_.Exception.Message
                }
            } 6>&1 | ForEach-Object { $_.ToString() }) -join "`n"

            Assert-True ($excState.Error -match 'simulated_uncaught_runner_exception') "Uncaught exception propagated out of Invoke-AgyTestSuiteMatrix (got: '$($excState.Error)')"
            Assert-True ($null -ne $script:CapturedExcScratch -and $script:CapturedExcScratch.Active) 'RAM scratch activated before exception'
            $excRunDir = $script:CapturedExcScratch.RunDir
            $excLock = $script:CapturedExcScratch.LockPath
            $excMeta = Join-Path $excRunDir '.crb-retained.json'

            Assert-True ([System.IO.Directory]::Exists($excRunDir)) 'Uncaught exception retains scratch runDir rather than false-pass deletion'
            Assert-True ([System.IO.File]::Exists((Join-Path $excRunDir 'pre-throw.log'))) 'Pre-throw scratch artifact preserved'
            Assert-True (-not [System.IO.File]::Exists($excLock)) 'Lock file deleted after uncaught exception'
            Assert-True ([System.IO.File]::Exists($excMeta)) '.crb-retained.json written after uncaught exception'

            $excMetaObj = ([System.IO.File]::ReadAllText($excMeta, $utf8NoBom)) | ConvertFrom-Json
            Assert-Equal $excMetaObj.status 'failed' 'Uncaught exception retention status is failed'
            Assert-Equal ([int]$excMetaObj.exitCode) 1 'Uncaught exception defaults retention exitCode to 1'
            Assert-True ($excHost -match [regex]::Escape($excRunDir)) 'Retention notice printed on uncaught exception even with -QuietPass'
            Assert-Equal $env:TEMP $origMockTemp 'TEMP restored after uncaught exception'
            Assert-True ($null -eq [System.Environment]::GetEnvironmentVariable('AGY_TEST_RAM_SCRATCH_ACTIVE', 'Process')) 'AGY_TEST_RAM_SCRATCH_ACTIVE cleared after uncaught exception'

            Remove-DirectoryReparseSafe -Path $excRunDir
        }
        finally {
            foreach ($k in $envKeys) {
                if ($null -eq $savedEnv[$k]) {
                    [System.Environment]::SetEnvironmentVariable($k, $null, 'Process')
                }
                else {
                    [System.Environment]::SetEnvironmentVariable($k, $savedEnv[$k], 'Process')
                }
            }
            Remove-MockSubstDrive -DriveLetter $drive
        }
    }

    Register-TestCase 'RunnerScratch: -AlwaysClean and AGY_TEST_ALWAYS_CLEAN=1 delete failed scratch immediately' {
        $caseDir = Join-Path $tempRoot 'runner_always_clean'
        $substBack = Join-Path $caseDir 'subst_back'
        $crbData = Join-Path $caseDir 'crb_data'
        $origMockTemp = Join-Path $caseDir 'orig_temp'
        $suitesDir = Join-Path $caseDir 'suites'
        foreach ($d in @($substBack, $crbData, $origMockTemp, $suitesDir)) {
            [void][System.IO.Directory]::CreateDirectory($d)
        }

        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        $utf8Bom = New-Object System.Text.UTF8Encoding($true)
        $failProbe = Join-Path $suitesDir 'AlwaysCleanFail.ps1'
        [System.IO.File]::WriteAllText($failProbe, "Write-Host '[FAIL] clean_probe_fail'`r`nexit 9`r`n", $utf8Bom)

        $envKeys = @(
            'CACHED_RAM_BUILD_DATA_DIR', 'TEMP', 'TMP',
            'AGY_TEST_FIXED_TEMP_DIR', 'CRB_TEST_FIXED_TEMP_DIR',
            'AGY_TEST_RAM_SCRATCH_ACTIVE', 'AGY_TEST_ALWAYS_CLEAN',
            'PYTHONDONTWRITEBYTECODE', 'CI', 'GITHUB_ACTIONS'
        )
        $savedEnv = @{}
        foreach ($k in $envKeys) {
            $savedEnv[$k] = [System.Environment]::GetEnvironmentVariable($k, 'Process')
        }

        $drive = ''
        try {
            $drive = New-MockSubstDrive -TargetDir $substBack
            $ramRoot = "${drive}:\ac_root"
            [void][System.IO.Directory]::CreateDirectory((Join-Path $ramRoot 'tests\.locks'))
            [System.IO.File]::WriteAllText((Join-Path $crbData 'config.json'), (@{
                schemaVersion = 1
                state         = 'active'
                pendingJob    = $null
                volume        = @{ driveLetter = $drive }
                build         = @{ rootSubfolder = 'ac_root'; lowSpaceWarnPct = 5 }
            } | ConvertTo-Json -Depth 4), $utf8NoBom)

            $env:CACHED_RAM_BUILD_DATA_DIR = $crbData
            $env:TEMP = $origMockTemp
            $env:TMP = $origMockTemp
            Remove-Item Env:\AGY_TEST_RAM_SCRATCH_ACTIVE -ErrorAction SilentlyContinue
            Remove-Item Env:\AGY_TEST_ALWAYS_CLEAN -ErrorAction SilentlyContinue
            Remove-Item Env:\CI -ErrorAction SilentlyContinue
            Remove-Item Env:\GITHUB_ACTIONS -ErrorAction SilentlyContinue

            # 1. -AlwaysClean switch
            $script:CapturedAcSwitch = $null
            $acSwitchOut = @(Invoke-AgyTestSuiteMatrix `
                -Suites @([pscustomobject]@{ Name = 'AlwaysCleanFail'; Kind = 'ps1'; Path = $failProbe; Weight = 10; CiSafe = $true }) `
                -ProjectName 'RunnerAcSwitch' `
                -RepoRoot $suitesDir `
                -NoTestQueue `
                -SkipMemWarmup `
                -AlwaysClean `
                -QuietPass `
                -OnBeforeRun {
                    param($ctx)
                    $script:CapturedAcSwitch = $ctx.RamScratch
                } 6>&1)

            $acRes1 = $acSwitchOut | Where-Object { -not ($_ -is [System.Management.Automation.InformationRecord]) } | Select-Object -Last 1
            $acHost1 = (@($acSwitchOut | Where-Object { $_ -is [System.Management.Automation.InformationRecord] } | ForEach-Object { $_.ToString() })) -join "`n"
            Assert-Equal $acRes1.Summary.TotalFailed 1 '-AlwaysClean run reports suite failure'
            Assert-True ($null -ne $script:CapturedAcSwitch -and $script:CapturedAcSwitch.Active) 'RAM scratch activated under -AlwaysClean'
            Assert-True (-not [System.IO.Directory]::Exists($script:CapturedAcSwitch.RunDir)) '-AlwaysClean deletes failed scratch runDir immediately'
            Assert-True (-not [System.IO.File]::Exists($script:CapturedAcSwitch.LockPath)) '-AlwaysClean deletes lock file'
            Assert-True (-not ($acHost1 -match 'Retained failed test scratch')) '-AlwaysClean emits no retention notice'

            # 2. AGY_TEST_ALWAYS_CLEAN=1 env var
            $env:AGY_TEST_ALWAYS_CLEAN = '1'
            $script:CapturedAcEnv = $null
            $acEnvOut = @(Invoke-AgyTestSuiteMatrix `
                -Suites @([pscustomobject]@{ Name = 'AlwaysCleanFail'; Kind = 'ps1'; Path = $failProbe; Weight = 10; CiSafe = $true }) `
                -ProjectName 'RunnerAcEnv' `
                -RepoRoot $suitesDir `
                -NoTestQueue `
                -SkipMemWarmup `
                -QuietPass `
                -OnBeforeRun {
                    param($ctx)
                    $script:CapturedAcEnv = $ctx.RamScratch
                } 6>&1)

            $acRes2 = $acEnvOut | Where-Object { -not ($_ -is [System.Management.Automation.InformationRecord]) } | Select-Object -Last 1
            $acHost2 = (@($acEnvOut | Where-Object { $_ -is [System.Management.Automation.InformationRecord] } | ForEach-Object { $_.ToString() })) -join "`n"
            Assert-Equal $acRes2.Summary.TotalFailed 1 'AGY_TEST_ALWAYS_CLEAN=1 run reports suite failure'
            Assert-True ($null -ne $script:CapturedAcEnv -and $script:CapturedAcEnv.Active) 'RAM scratch activated under AGY_TEST_ALWAYS_CLEAN=1'
            Assert-True (-not [System.IO.Directory]::Exists($script:CapturedAcEnv.RunDir)) 'AGY_TEST_ALWAYS_CLEAN=1 deletes failed scratch runDir immediately'
            Assert-True (-not [System.IO.File]::Exists($script:CapturedAcEnv.LockPath)) 'AGY_TEST_ALWAYS_CLEAN=1 deletes lock file'
            Assert-True (-not ($acHost2 -match 'Retained failed test scratch')) 'AGY_TEST_ALWAYS_CLEAN=1 emits no retention notice'
        }
        finally {
            foreach ($k in $envKeys) {
                if ($null -eq $savedEnv[$k]) {
                    [System.Environment]::SetEnvironmentVariable($k, $null, 'Process')
                }
                else {
                    [System.Environment]::SetEnvironmentVariable($k, $savedEnv[$k], 'Process')
                }
            }
            Remove-MockSubstDrive -DriveLetter $drive
        }
    }

    Invoke-RegisteredTestCases -Salt 'Test-PluginCommonRunnerScratch'
}
finally {
    if (Test-Path -LiteralPath $tempRoot) {
        Remove-DirectoryReparseSafe -Path $tempRoot
    }
}

Complete-TestSuite -SuiteName 'Test-PluginCommonRunnerScratch.ps1'
