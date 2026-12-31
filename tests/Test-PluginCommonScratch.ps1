#Requires -Version 5.1
<#
.SYNOPSIS
    Unit tests for ps/TestRamScratch.ps1 (CRB RAMDisk scratch, locks, and orphan GC).
#>
[CmdletBinding(PositionalBinding = $false)]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repoRoot = Split-Path -Parent $PSScriptRoot
. (Join-Path $repoRoot 'ps\SafeDelete.ps1')
. (Join-Path $repoRoot 'ps\TestRamScratch.ps1')
. (Join-Path $repoRoot 'test\TestAssertions.ps1')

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

$tempRoot = Join-Path ([System.IO.Path]::GetTempPath()) ('pc_ps_scratch_' + [Guid]::NewGuid().ToString('N'))
[void][System.IO.Directory]::CreateDirectory($tempRoot)

try {
    Register-TestCase 'TestRamScratch: Enter-TestRamScratch & Exit-TestRamScratch lifecycle and re-entrancy' {
        $caseDir = Join-Path $tempRoot 'ram_lifecycle'
        $substBack = Join-Path $caseDir 'subst_back'
        $crbData = Join-Path $caseDir 'crb_data'
        $origMockTemp = Join-Path $caseDir 'orig_temp'
        foreach ($d in @($substBack, $crbData, $origMockTemp)) {
            [void][System.IO.Directory]::CreateDirectory($d)
        }

        $envKeys = @(
            'CACHED_RAM_BUILD_DATA_DIR', 'ANTIGRAVITY_APP_DATA_DIR',
            'TEMP', 'TMP', 'AGY_TEST_FIXED_TEMP_DIR', 'CRB_TEST_FIXED_TEMP_DIR',
            'AGY_TEST_RAM_SCRATCH_ACTIVE', 'PYTHONDONTWRITEBYTECODE',
            'CI', 'GITHUB_ACTIONS'
        )
        $savedEnv = @{}
        foreach ($k in $envKeys) {
            $savedEnv[$k] = [System.Environment]::GetEnvironmentVariable($k, 'Process')
        }

        $drive = ''
        $outerHandle = $null
        try {
            $drive = New-MockSubstDrive -TargetDir $substBack
            $ramRoot = "${drive}:\crb_tests_root"
            $locksDir = Join-Path $ramRoot 'tests\.locks'
            [void][System.IO.Directory]::CreateDirectory($locksDir)

            $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
            $cfgJson = (@{
                schemaVersion = 1
                state         = 'active'
                pendingJob    = $null
                volume        = @{ driveLetter = $drive }
                build         = @{ rootSubfolder = 'crb_tests_root' }
            } | ConvertTo-Json -Depth 4)
            [System.IO.File]::WriteAllText((Join-Path $crbData 'config.json'), $cfgJson, $utf8NoBom)

            $env:CACHED_RAM_BUILD_DATA_DIR = $crbData
            $env:TEMP = $origMockTemp
            $env:TMP = $origMockTemp
            Remove-Item Env:\AGY_TEST_RAM_SCRATCH_ACTIVE -ErrorAction SilentlyContinue
            Remove-Item Env:\AGY_TEST_FIXED_TEMP_DIR -ErrorAction SilentlyContinue
            Remove-Item Env:\CRB_TEST_FIXED_TEMP_DIR -ErrorAction SilentlyContinue
            Remove-Item Env:\CI -ErrorAction SilentlyContinue
            Remove-Item Env:\GITHUB_ACTIONS -ErrorAction SilentlyContinue

            $outerHandle = Enter-TestRamScratch -ProjectName 'PluginCommon-Unit' -MinFreeMB 1 -EstimatedRamDiskMB 64 -SkipMemWarmup -Quiet
            Assert-True $outerHandle.Active 'Outer Enter-TestRamScratch should be active'
            Assert-True (-not $outerHandle.Reentrant) 'Outer handle should not be reentrant'
            Assert-Equal $outerHandle.FixedTempDir $origMockTemp 'FixedTempDir preserves original TEMP'
            Assert-Equal $env:TEMP $outerHandle.RunDir 'TEMP redirected to runDir'
            Assert-Equal $env:TMP $outerHandle.RunDir 'TMP redirected to runDir'
            Assert-Equal $env:AGY_TEST_FIXED_TEMP_DIR $origMockTemp 'AGY_TEST_FIXED_TEMP_DIR set'
            Assert-Equal $env:CRB_TEST_FIXED_TEMP_DIR $origMockTemp 'CRB_TEST_FIXED_TEMP_DIR set'
            Assert-Equal $env:AGY_TEST_RAM_SCRATCH_ACTIVE '1' 'Re-entrancy guard env set'
            Assert-Equal $env:PYTHONDONTWRITEBYTECODE '1' 'PYTHONDONTWRITEBYTECODE set'
            Assert-True ([System.IO.Directory]::Exists($outerHandle.RunDir)) 'RunDir exists on mock RAM drive'
            Assert-True ([System.IO.File]::Exists($outerHandle.LockPath)) 'Lock file exists'

            $lockFileName = [System.IO.Path]::GetFileName($outerHandle.LockPath)
            Assert-True ($lockFileName -match '^\d+-\d+-test-[0-9a-f]{8}\.json$') "Lock filename matches schema: $lockFileName"
            $lockBytes = [System.IO.File]::ReadAllBytes($outerHandle.LockPath)
            Assert-True (-not ($lockBytes.Length -ge 3 -and $lockBytes[0] -eq 0xEF -and $lockBytes[1] -eq 0xBB -and $lockBytes[2] -eq 0xBF)) 'Lock JSON has no BOM'
            $lockObj = ($utf8NoBom.GetString($lockBytes)) | ConvertFrom-Json
            Assert-Equal ([int]$lockObj.pid) $PID 'Lock PID matches'
            Assert-Equal $lockObj.kind 'test' 'Lock kind is test'
            Assert-Equal $lockObj.project 'PluginCommon-Unit' 'Lock project matches'
            Assert-Equal $lockObj.runDir ([System.IO.Path]::GetFileName($outerHandle.RunDir)) 'Lock runDir leaf matches'

            # Re-entrant worker call must no-op without creating a second lock or altering *_FIXED_TEMP_DIR
            $nestedHandle = Enter-TestRamScratch -ProjectName 'Nested-Worker' -MinFreeMB 1 -EstimatedRamDiskMB 64 -SkipMemWarmup -Quiet
            Assert-True (-not $nestedHandle.Active) 'Nested handle Active must be false'
            Assert-True $nestedHandle.Reentrant 'Nested handle Reentrant must be true'
            Assert-Equal $nestedHandle.TempDir $outerHandle.RunDir 'Nested TempDir keeps outer runDir'
            Assert-Equal $nestedHandle.FixedTempDir $origMockTemp 'Nested FixedTempDir keeps original TEMP'
            Assert-Equal (@(Get-ChildItem -LiteralPath $locksDir -Filter '*.json')).Count 1 'No second lock created on re-entry'

            Exit-TestRamScratch -Handle $nestedHandle -Quiet
            Assert-True ([System.IO.File]::Exists($outerHandle.LockPath)) 'Exiting reentrant handle must not delete outer lock'
            Assert-True ([System.IO.Directory]::Exists($outerHandle.RunDir)) 'Exiting reentrant handle must not delete outer runDir'

            $savedRunDir = $outerHandle.RunDir
            Exit-TestRamScratch -Handle $outerHandle -Quiet
            $outerHandle = $null
            Assert-True (-not [System.IO.Directory]::Exists($savedRunDir)) 'RunDir deleted after Exit-TestRamScratch'
            Assert-Equal $env:TEMP $origMockTemp 'TEMP restored after Exit-TestRamScratch'
            Assert-Equal $env:TMP $origMockTemp 'TMP restored after Exit-TestRamScratch'
            Assert-Equal (@(Get-ChildItem -LiteralPath $locksDir -Filter '*.json')).Count 0 'Outer lock removed on exit'
            Assert-True ($null -eq [System.Environment]::GetEnvironmentVariable('AGY_TEST_RAM_SCRATCH_ACTIVE', 'Process')) 'AGY_TEST_RAM_SCRATCH_ACTIVE cleared'

            # Pre-existing AGY_TEST_FIXED_TEMP_DIR / CRB_TEST_FIXED_TEMP_DIR must be preserved and restored
            $preFixedAgy = Join-Path $caseDir 'pre_fixed_agy'
            $preFixedCrb = Join-Path $caseDir 'pre_fixed_crb'
            [void][System.IO.Directory]::CreateDirectory($preFixedAgy)
            [void][System.IO.Directory]::CreateDirectory($preFixedCrb)
            $env:AGY_TEST_FIXED_TEMP_DIR = $preFixedAgy
            $env:CRB_TEST_FIXED_TEMP_DIR = $preFixedCrb
            $hPreserved = Enter-TestRamScratch -ProjectName 'PreserveFixed' -MinFreeMB 1 -EstimatedRamDiskMB 64 -SkipMemWarmup -Quiet
            Assert-True $hPreserved.Active 'Enter-TestRamScratch active with pre-existing fixed temp'
            Assert-Equal $hPreserved.FixedTempDir $preFixedAgy 'FixedTempDir preserves existing AGY_TEST_FIXED_TEMP_DIR'
            Assert-Equal $env:AGY_TEST_FIXED_TEMP_DIR $preFixedAgy 'AGY_TEST_FIXED_TEMP_DIR not clobbered'
            Assert-Equal $env:CRB_TEST_FIXED_TEMP_DIR $preFixedCrb 'CRB_TEST_FIXED_TEMP_DIR not clobbered'
            Exit-TestRamScratch -Handle $hPreserved -Quiet
            Assert-Equal $env:AGY_TEST_FIXED_TEMP_DIR $preFixedAgy 'AGY_TEST_FIXED_TEMP_DIR restored after exit'
            Assert-Equal $env:CRB_TEST_FIXED_TEMP_DIR $preFixedCrb 'CRB_TEST_FIXED_TEMP_DIR restored after exit'
        }
        finally {
            if ($null -ne $outerHandle -and $outerHandle.Active) {
                try { Exit-TestRamScratch -Handle $outerHandle -Quiet } catch {}
            }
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

    Register-TestCase 'TestRamScratch: Enter-TestRamScratch publish-then-check, opt-out & low-space fallbacks' {
        $caseDir = Join-Path $tempRoot 'ram_fallbacks'
        $substBack = Join-Path $caseDir 'subst_back'
        $crbData = Join-Path $caseDir 'crb_data'
        $origMockTemp = Join-Path $caseDir 'orig_temp'
        foreach ($d in @($substBack, $crbData, $origMockTemp)) {
            [void][System.IO.Directory]::CreateDirectory($d)
        }

        $envKeys = @(
            'CACHED_RAM_BUILD_DATA_DIR', 'TEMP', 'TMP',
            'AGY_TEST_FIXED_TEMP_DIR', 'CRB_TEST_FIXED_TEMP_DIR',
            'AGY_TEST_RAM_SCRATCH_ACTIVE', 'CI', 'GITHUB_ACTIONS'
        )
        $savedEnv = @{}
        foreach ($k in $envKeys) {
            $savedEnv[$k] = [System.Environment]::GetEnvironmentVariable($k, 'Process')
        }
        $origAtomicWriteFn = ${function:Write-FileAtomicUtf8}
        $drive = ''
        try {
            $drive = New-MockSubstDrive -TargetDir $substBack
            $ramRoot = "${drive}:\sub_fb"
            $locksDir = Join-Path $ramRoot 'tests\.locks'
            [void][System.IO.Directory]::CreateDirectory($locksDir)

            $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
            $cfgPath = Join-Path $crbData 'config.json'
            $writeCfg = {
                param($state, $pending, $schema, $ltr, $sub)
                $json = (@{
                    schemaVersion = $schema
                    state         = $state
                    pendingJob    = $pending
                    volume        = @{ driveLetter = $ltr }
                    build         = @{ rootSubfolder = $sub }
                } | ConvertTo-Json -Depth 4)
                [System.IO.File]::WriteAllText($cfgPath, $json, $utf8NoBom)
            }

            $env:CACHED_RAM_BUILD_DATA_DIR = $crbData
            $env:TEMP = $origMockTemp
            $env:TMP = $origMockTemp
            Remove-Item Env:\AGY_TEST_RAM_SCRATCH_ACTIVE -ErrorAction SilentlyContinue
            Remove-Item Env:\CI -ErrorAction SilentlyContinue
            Remove-Item Env:\GITHUB_ACTIONS -ErrorAction SilentlyContinue

            & $writeCfg 'active' $null 1 $drive 'sub_fb'

            # Opt-out & CI skips
            $hNoRam = Enter-TestRamScratch -ProjectName 'OptOut' -EstimatedRamDiskMB 64 -NoRamTemp -Quiet
            Assert-True (-not $hNoRam.Active) '-NoRamTemp returns inactive handle'
            Assert-Equal $hNoRam.FallbackReason 'opted-out-or-ci' '-NoRamTemp fallback reason'

            $hCiSwitch = Enter-TestRamScratch -ProjectName 'CiSwitch' -EstimatedRamDiskMB 64 -CiOnly -Quiet
            Assert-True (-not $hCiSwitch.Active) '-CiOnly returns inactive handle'

            $env:CI = 'true'
            $hCiEnv = Enter-TestRamScratch -ProjectName 'CiEnv' -EstimatedRamDiskMB 64 -Quiet
            Assert-True (-not $hCiEnv.Active) 'CI=true returns inactive handle'
            Remove-Item Env:\CI -ErrorAction SilentlyContinue

            # Config validation fallbacks
            foreach ($badCfg in @(
                @{ state = 'unmounted'; pending = $null; schema = 1; ltr = $drive; sub = 'sub_fb' },
                @{ state = 'active'; pending = @{ action = 'Rebuild' }; schema = 1; ltr = $drive; sub = 'sub_fb' },
                @{ state = 'active'; pending = $null; schema = 2; ltr = $drive; sub = 'sub_fb' },
                @{ state = 'active'; pending = $null; schema = 1; ltr = 'C'; sub = 'sub_fb' },
                @{ state = 'active'; pending = $null; schema = 1; ltr = $drive; sub = 'tests' }
            )) {
                & $writeCfg $badCfg.state $badCfg.pending $badCfg.schema $badCfg.ltr $badCfg.sub
                $hBad = Enter-TestRamScratch -ProjectName 'BadCfg' -MinFreeMB 1 -EstimatedRamDiskMB 64 -SkipMemWarmup -Quiet
                Assert-True (-not $hBad.Active) "Bad config must fall back (state=$($badCfg.state), ltr=$($badCfg.ltr), sub=$($badCfg.sub))"
            }

            # Low-free-space fallback
            & $writeCfg 'active' $null 1 $drive 'sub_fb'
            $availMB = [math]::Floor((New-Object System.IO.DriveInfo("${drive}:\")).AvailableFreeSpace / 1MB)
            if ($availMB -lt 1048575) {
                $reqMB = [int][Math]::Min(1048576, $availMB + 65536)
                $hLow = Enter-TestRamScratch -ProjectName 'LowSpace' -MinFreeMB $reqMB -EstimatedRamDiskMB 64 -SkipMemWarmup -Quiet
                Assert-True (-not $hLow.Active) 'Low free space must fall back'
                Assert-Equal $hLow.FallbackReason 'low-free-space' 'Low free space reason'
                Assert-Equal (@(Get-ChildItem -LiteralPath $locksDir -Filter '*.json')).Count 0 'Low free space creates no lock'
            }

            # Publish-then-check: pendingJob appears right after lock write -> lock deleted & fallback
            $script:InjectedPending = $false
            $script:TargetCfgPath = $cfgPath
            $script:SavedAtomicFn = $origAtomicWriteFn
            Set-Item -Path 'Function:\Write-FileAtomicUtf8' -Value {
                param(
                    [Parameter(Mandatory = $true)][string]$Path,
                    [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Content,
                    [switch]$EnsureParentDir
                )
                & $script:SavedAtomicFn -Path $Path -Content $Content -EnsureParentDir:$EnsureParentDir
                if (-not $script:InjectedPending) {
                    $script:InjectedPending = $true
                    $mutJson = (@{
                        schemaVersion = 1
                        state         = 'active'
                        pendingJob    = @{ action = 'Unmount' }
                        volume        = @{ driveLetter = ($Path.Substring(0, 1)) }
                        build         = @{ rootSubfolder = 'sub_fb' }
                    } | ConvertTo-Json -Depth 4)
                    [System.IO.File]::WriteAllText($script:TargetCfgPath, $mutJson, (New-Object System.Text.UTF8Encoding($false)))
                }
            }

            $hRace = Enter-TestRamScratch -ProjectName 'RaceCheck' -MinFreeMB 1 -EstimatedRamDiskMB 64 -SkipMemWarmup -Quiet
            Assert-True (-not $hRace.Active) 'Publish-then-check must abort when pendingJob appears'
            Assert-Equal $hRace.FallbackReason 'config-changed-after-lock' 'Publish-then-check fallback reason'
            Assert-Equal (@(Get-ChildItem -LiteralPath $locksDir -Filter '*.json')).Count 0 'Aborted lock file must be deleted'
            Assert-Equal $env:TEMP $origMockTemp 'TEMP remains original after publish-then-check abort'
        }
        finally {
            Set-Item -Path 'Function:\Write-FileAtomicUtf8' -Value $origAtomicWriteFn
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

    Register-TestCase 'TestRamScratch: ProjectName sanitization and ancestor reparse-point rejection' {
        Assert-Equal (Get-AgyTestSanitizedProjectName -ProjectName 'Antigravity-PluginCommon') 'Antigravity-PluginCommon' 'Valid project name'
        Assert-Equal (Get-AgyTestSanitizedProjectName -ProjectName '  my/bad:proj*name  ') 'my_bad_proj_name' 'Disallowed chars replaced'
        Assert-Equal (Get-AgyTestSanitizedProjectName -ProjectName '...__hello__...') 'hello' 'Leading/trailing dots and underscores stripped'
        foreach ($badName in @('..', '.', '...', 'CON', 'nul.txt', 'COM1', 'LPT9', 'aux')) {
            Assert-Equal (Get-AgyTestSanitizedProjectName -ProjectName $badName) 'test' "Reserved or dot name '$badName' falls back to test"
        }
        $longSan = Get-AgyTestSanitizedProjectName -ProjectName ('p_' + ('a' * 90))
        Assert-True ($longSan.Length -le 64 -and $longSan.Length -gt 0) 'Length capped at 64 chars'

        $caseDir = Join-Path $tempRoot 'ram_reparse'
        $substBack = Join-Path $caseDir 'subst_back'
        $crbData = Join-Path $caseDir 'crb_data'
        $juncTarget = Join-Path $caseDir 'junc_target'
        foreach ($d in @($substBack, $crbData, $juncTarget)) {
            [void][System.IO.Directory]::CreateDirectory($d)
        }

        $envKeys = @('CACHED_RAM_BUILD_DATA_DIR', 'AGY_TEST_RAM_SCRATCH_ACTIVE', 'CI', 'GITHUB_ACTIONS')
        $savedEnv = @{}
        foreach ($k in $envKeys) {
            $savedEnv[$k] = [System.Environment]::GetEnvironmentVariable($k, 'Process')
        }
        $drive = ''
        try {
            $drive = New-MockSubstDrive -TargetDir $substBack
            $ramRoot = "${drive}:\rep_root"
            [void][System.IO.Directory]::CreateDirectory($ramRoot)
            $cfgJson = (@{
                schemaVersion = 1
                state         = 'active'
                pendingJob    = $null
                volume        = @{ driveLetter = $drive }
                build         = @{ rootSubfolder = 'rep_root' }
            } | ConvertTo-Json -Depth 4)
            [System.IO.File]::WriteAllText((Join-Path $crbData 'config.json'), $cfgJson, (New-Object System.Text.UTF8Encoding($false)))

            $env:CACHED_RAM_BUILD_DATA_DIR = $crbData
            Remove-Item Env:\AGY_TEST_RAM_SCRATCH_ACTIVE -ErrorAction SilentlyContinue
            Remove-Item Env:\CI -ErrorAction SilentlyContinue
            Remove-Item Env:\GITHUB_ACTIONS -ErrorAction SilentlyContinue

            # 1. Junction at <RamRoot>\tests
            $testsPath = Join-Path $ramRoot 'tests'
            New-Item -ItemType Junction -Path $testsPath -Target $juncTarget | Out-Null
            $h1 = Enter-TestRamScratch -ProjectName 'Reparse1' -MinFreeMB 1 -EstimatedRamDiskMB 64 -SkipMemWarmup -Quiet
            Assert-True (-not $h1.Active) 'Junction at tests/ must fail'
            Assert-Equal $h1.FallbackReason 'tests-dir-missing-or-reparse' 'tests/ reparse reason'
            Remove-DirectoryReparseSafe -Path $testsPath

            # 2. Junction at <RamRoot>\tests\.locks
            [void][System.IO.Directory]::CreateDirectory($testsPath)
            $locksPath = Join-Path $testsPath '.locks'
            New-Item -ItemType Junction -Path $locksPath -Target $juncTarget | Out-Null
            $h2 = Enter-TestRamScratch -ProjectName 'Reparse2' -MinFreeMB 1 -EstimatedRamDiskMB 64 -SkipMemWarmup -Quiet
            Assert-True (-not $h2.Active) 'Junction at tests/.locks must fail'
            Assert-Equal $h2.FallbackReason 'locks-dir-missing-or-reparse' 'tests/.locks reparse reason'
            Remove-DirectoryReparseSafe -Path $locksPath

            # 3. Junction at <RamRoot>\tests\<userKey>
            [void][System.IO.Directory]::CreateDirectory($locksPath)
            $userKey = Get-AgyTestSanitizedUserKey
            $userDir = Join-Path $testsPath $userKey
            New-Item -ItemType Junction -Path $userDir -Target $juncTarget | Out-Null
            $h3 = Enter-TestRamScratch -ProjectName 'Reparse3' -MinFreeMB 1 -EstimatedRamDiskMB 64 -SkipMemWarmup -Quiet
            Assert-True (-not $h3.Active) 'Junction at tests/<userKey> must fail'
            Assert-Equal $h3.FallbackReason 'user-tests-dir-reparse' 'tests/<userKey> reparse reason'
            Assert-Equal (@(Get-ChildItem -LiteralPath $locksPath -Filter '*.json')).Count 0 'No lock left when user dir is reparse'
            Remove-DirectoryReparseSafe -Path $userDir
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

    Register-TestCase 'TestRamScratch: Get-AgyTestLocksSnapshot fail-closed checks and Invoke-AgyTestOrphanGc retirement' {
        Assert-True ($null -eq (Get-Command 'Invoke-AgyTestOrphanGc' -ErrorAction SilentlyContinue)) 'Invoke-AgyTestOrphanGc must be retired'

        $caseDir = Join-Path $tempRoot 'locks_snapshot'
        $userTestsDir = Join-Path $caseDir 'tests\user_1001'
        $locksDir = Join-Path $caseDir 'tests\.locks'
        foreach ($d in @($userTestsDir, $locksDir)) {
            [void][System.IO.Directory]::CreateDirectory($d)
        }
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)

        $orphanOld = Join-Path $userTestsDir 'proj-old-000001'
        $liveRun = Join-Path $userTestsDir 'proj-live-000003'
        foreach ($d in @($orphanOld, $liveRun)) {
            [void][System.IO.Directory]::CreateDirectory($d)
            [System.IO.File]::WriteAllText((Join-Path $d 'data.tmp'), 'x', $utf8NoBom)
        }
        $oldStamp = [DateTime]::UtcNow.AddSeconds(-30)
        [System.IO.Directory]::SetLastWriteTimeUtc($orphanOld, $oldStamp)
        [System.IO.Directory]::SetLastWriteTimeUtc($liveRun, $oldStamp)

        $selfInfo = Get-AgyProcessLiveness -ProcessId ([int]$PID)
        Assert-True ($null -ne ([System.Management.Automation.PSTypeName]'AgyNativeProc').Type) 'AgyNativeProc type loaded'
        $selfFt = [string]$selfInfo.StartFileTimeUtc

        $deadLockPath = Join-Path $locksDir '999999-133000000000000000-test-deadbeef.json'
        $liveLockPath = Join-Path $locksDir "$PID-$selfFt-test-cafebabe.json"
        $tmpLockPath = Join-Path $locksDir "$PID-$selfFt-test-00112233.json.tmp.1234"
        [System.IO.File]::WriteAllText($deadLockPath, (@{
            pid = 999999; startFileTimeUtc = '133000000000000000'; kind = 'test'; runDir = 'proj-old-000001'
        } | ConvertTo-Json -Compress), $utf8NoBom)
        [System.IO.File]::WriteAllText($liveLockPath, (@{
            pid = [int]$PID; startFileTimeUtc = $selfFt; kind = 'test'; runDir = 'proj-live-000003'
        } | ConvertTo-Json -Compress), $utf8NoBom)
        [System.IO.File]::WriteAllText($tmpLockPath, '{incomplete-temp', $utf8NoBom)

        $snap = Get-AgyTestLocksSnapshot -LocksDir $locksDir -UserTestsDir $userTestsDir
        Assert-True (-not $snap.HasUnresolvedTestLocks) 'Valid live + dead locks with ignored .tmp file have HasUnresolvedTestLocks=$false'
        Assert-Equal $snap.LiveLocks.Count 1 'Exactly one live PID lock'
        Assert-Equal $snap.DeadLockFiles.Count 1 'Exactly one dead PID lock classified'
        Assert-Equal $snap.DeadLockFiles[0] $deadLockPath 'Dead lock path matches'
        Assert-True ([System.IO.File]::Exists($deadLockPath)) 'Get-AgyTestLocksSnapshot is read-only and does not delete dead lock file'
        Assert-True ([System.IO.Directory]::Exists($orphanOld)) 'Get-AgyTestLocksSnapshot does not delete aged directories'

        # Regular PID lock emits Pinned = $false and PinnedAt = $null under StrictMode
        $liveEntry = $snap.LiveLocks[0]
        Assert-Equal ([bool]$liveEntry.Pinned) $false 'Regular PID lock emits Pinned=$false under StrictMode'
        Assert-True ($null -eq $liveEntry.PinnedAt) 'Regular PID lock emits PinnedAt=$null under StrictMode'
        Assert-Equal (@($snap.LiveLocks | Where-Object { $_.Pinned })).Count 0 'StrictMode Where-Object { $_.Pinned } works on regular PID locks'
        [System.IO.File]::Delete($deadLockPath)

        # Fail-closed #1: unparseable junk .json file sets HasUnresolvedTestLocks
        $junkLockPath = Join-Path $locksDir 'corrupt-junk.json'
        [System.IO.File]::WriteAllText($junkLockPath, '{not-valid-json', $utf8NoBom)
        $snapJunk = Get-AgyTestLocksSnapshot -LocksDir $locksDir -UserTestsDir $userTestsDir
        Assert-True $snapJunk.HasUnresolvedTestLocks 'Unparseable junk lock sets HasUnresolvedTestLocks'
        Assert-True ([System.IO.File]::Exists($junkLockPath)) 'Unparseable junk lock must not be deleted'
        [System.IO.File]::Delete($junkLockPath)

        # Fail-closed #2: live filename-fallback lock with missing runDir sets HasUnresolvedTestLocks
        $fallbackLiveLock = Join-Path $locksDir "$PID-$selfFt-test-11223344.json"
        [System.IO.File]::WriteAllText($fallbackLiveLock, '', $utf8NoBom)
        $snapFallback = Get-AgyTestLocksSnapshot -LocksDir $locksDir -UserTestsDir $userTestsDir
        Assert-True $snapFallback.HasUnresolvedTestLocks 'Live filename-fallback lock sets HasUnresolvedTestLocks'
        $fbEntry = @($snapFallback.LiveLocks | Where-Object { $_.FileName -eq [System.IO.Path]::GetFileName($fallbackLiveLock) })
        Assert-Equal $fbEntry.Count 1 'Live filename-fallback lock still reported in LiveLocks'
        Assert-Equal ([bool]$fbEntry[0].Pinned) $false 'Live filename-fallback lock emits Pinned=$false'
        Assert-True ($null -eq $fbEntry[0].PinnedAt) 'Live filename-fallback lock emits PinnedAt=$null'
        Assert-True ([System.IO.File]::Exists($fallbackLiveLock)) 'Live filename-fallback lock must survive'
        [System.IO.File]::Delete($fallbackLiveLock)

        # Fail-closed #3: pid <= 0 or non-numeric startFileTimeUtc never auto-pruned
        $badPidLock = Join-Path $locksDir '0-133000000000000000-test-badpid01.json'
        [System.IO.File]::WriteAllText($badPidLock, '{"pid":0,"startFileTimeUtc":"133000000000000000","runDir":"x"}', $utf8NoBom)
        $snapBadPid = Get-AgyTestLocksSnapshot -LocksDir $locksDir -UserTestsDir $userTestsDir
        Assert-True $snapBadPid.HasUnresolvedTestLocks 'pid <= 0 must fail closed'
        Assert-Equal $snapBadPid.DeadLockFiles.Count 0 'pid <= 0 lock must never enter DeadLockFiles'
        Assert-True ([System.IO.File]::Exists($badPidLock)) 'pid <= 0 lock must never be auto-pruned'
        [System.IO.File]::Delete($badPidLock)

        $badFtLock = Join-Path $locksDir '999999-notnumeric-test-badft001.json'
        [System.IO.File]::WriteAllText($badFtLock, '{"pid":999999,"startFileTimeUtc":"not-numeric","runDir":"x"}', $utf8NoBom)
        $snapBadFt = Get-AgyTestLocksSnapshot -LocksDir $locksDir -UserTestsDir $userTestsDir
        Assert-True $snapBadFt.HasUnresolvedTestLocks 'Non-numeric startFileTimeUtc must fail closed'
        Assert-Equal $snapBadFt.DeadLockFiles.Count 0 'Non-numeric startFileTimeUtc lock must never enter DeadLockFiles'
        Assert-True ([System.IO.File]::Exists($badFtLock)) 'Non-numeric startFileTimeUtc lock must never be auto-pruned'
        [System.IO.File]::Delete($badFtLock)
    }

    Register-TestCase 'TestRamScratch: Exit-TestRamScratch keep-on-failure retention, symlink refusal, disk-full resilience, and AlwaysClean' {
        $caseDir = Join-Path $tempRoot 'ram_retention'
        $substBack = Join-Path $caseDir 'subst_back'
        $crbData = Join-Path $caseDir 'crb_data'
        $origMockTemp = Join-Path $caseDir 'orig_temp'
        $juncSentinelDir = Join-Path $caseDir 'junc_sentinel'
        foreach ($d in @($substBack, $crbData, $origMockTemp, $juncSentinelDir)) {
            [void][System.IO.Directory]::CreateDirectory($d)
        }
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        [System.IO.File]::WriteAllText((Join-Path $juncSentinelDir 'sentinel.txt'), 'keep-me', $utf8NoBom)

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
        $origAtomicWriteFn = ${function:Write-FileAtomicUtf8}
        $drive = ''
        $activeHandle = $null

        $startIdleWatcher = {
            param([string]$RtPath, [string]$ExpectedLockPath, [string]$ExpectedMetaPath)
            $listener = New-Object System.Net.Sockets.TcpListener ([System.Net.IPAddress]::Loopback, 0)
            $listener.Start()
            $port = ([System.Net.IPEndPoint]$listener.LocalEndpoint).Port
            [System.IO.File]::WriteAllText($RtPath, (@{ port = $port; token = 'tok-ret'; pid = [int]$PID } | ConvertTo-Json -Compress), $utf8NoBom)
            $psServer = [System.Management.Automation.PowerShell]::Create()
            $null = $psServer.AddScript({
                param($TcpListener, [string]$LockCheckPath, [string]$MetaCheckPath)
                $events = New-Object System.Collections.Generic.List[object]
                try {
                    $deadline = [DateTime]::UtcNow.AddSeconds(10)
                    while ($events.Count -lt 2 -and [DateTime]::UtcNow -lt $deadline) {
                        if (-not $TcpListener.Pending()) {
                            Start-Sleep -Milliseconds 10
                            continue
                        }
                        $client = $TcpListener.AcceptTcpClient()
                        try {
                            $stream = $client.GetStream()
                            $stream.ReadTimeout = 3000
                            $buf = New-Object byte[] 4096
                            $sb = New-Object System.Text.StringBuilder
                            $headerEnd = -1
                            while ($headerEnd -lt 0) {
                                $n = $stream.Read($buf, 0, $buf.Length)
                                if ($n -le 0) { break }
                                [void]$sb.Append([System.Text.Encoding]::UTF8.GetString($buf, 0, $n))
                                $headerEnd = $sb.ToString().IndexOf("`r`n`r`n", [System.StringComparison]::Ordinal)
                            }
                            $rawReq = $sb.ToString()
                            $body = ''
                            if ($headerEnd -ge 0) {
                                $headersPart = $rawReq.Substring(0, $headerEnd)
                                $bodyPart = $rawReq.Substring($headerEnd + 4)
                                $contentLen = 0
                                if ($headersPart -match '(?im)^Content-Length:\s*(\d+)\s*$') {
                                    $contentLen = [int]$Matches[1]
                                }
                                $bodyBytes = [System.Text.Encoding]::UTF8.GetBytes($bodyPart)
                                if ($bodyBytes.Length -lt $contentLen) {
                                    $ms = New-Object System.IO.MemoryStream
                                    $ms.Write($bodyBytes, 0, $bodyBytes.Length)
                                    while ($ms.Length -lt $contentLen) {
                                        $n = $stream.Read($buf, 0, $buf.Length)
                                        if ($n -le 0) { break }
                                        $ms.Write($buf, 0, $n)
                                    }
                                    $body = [System.Text.Encoding]::UTF8.GetString($ms.ToArray())
                                    $ms.Dispose()
                                }
                                else {
                                    $body = $bodyPart
                                }
                            }
                            $lockExistsAtNotify = if ([string]::IsNullOrWhiteSpace($LockCheckPath)) { $false } else { [System.IO.File]::Exists($LockCheckPath) }
                            $metaExistsAtNotify = if ([string]::IsNullOrWhiteSpace($MetaCheckPath)) { $false } else { [System.IO.File]::Exists($MetaCheckPath) }
                            $respBytes = [System.Text.Encoding]::ASCII.GetBytes("HTTP/1.1 200 OK`r`nContent-Length: 2`r`nConnection: close`r`n`r`n{}")
                            $stream.Write($respBytes, 0, $respBytes.Length)
                            $stream.Flush()
                            $parsedBody = $body | ConvertFrom-Json
                            $events.Add([pscustomobject]@{
                                State              = [string]$parsedBody.state
                                LockExistsAtNotify = $lockExistsAtNotify
                                MetaExistsAtNotify = $metaExistsAtNotify
                            })
                            if ([string]$parsedBody.state -eq 'idle') {
                                break
                            }
                        }
                        finally {
                            $client.Close()
                        }
                    }
                }
                catch {}
                return @($events.ToArray())
            }).AddArgument($listener).AddArgument($ExpectedLockPath).AddArgument($ExpectedMetaPath)
            $async = $psServer.BeginInvoke()
            return [pscustomobject]@{ Listener = $listener; Ps = $psServer; Async = $async }
        }

        $stopIdleWatcher = {
            param($Watcher)
            try { $Watcher.Listener.Stop() } catch {}
            $out = @()
            try { $out = @($Watcher.Ps.EndInvoke($Watcher.Async)) } catch {}
            try { $Watcher.Ps.Dispose() } catch {}
            return $out
        }

        try {
            $drive = New-MockSubstDrive -TargetDir $substBack
            $ramRoot = "${drive}:\ret_root"
            $locksDir = Join-Path $ramRoot 'tests\.locks'
            [void][System.IO.Directory]::CreateDirectory($locksDir)

            $cfgPath = Join-Path $crbData 'config.json'
            $rtPath = Join-Path $crbData 'runtime.json'
            [System.IO.File]::WriteAllText($cfgPath, (@{
                schemaVersion = 1
                state         = 'active'
                pendingJob    = $null
                volume        = @{ driveLetter = $drive }
                build         = @{ rootSubfolder = 'ret_root' }
            } | ConvertTo-Json -Depth 4), $utf8NoBom)

            $env:CACHED_RAM_BUILD_DATA_DIR = $crbData
            $env:TEMP = $origMockTemp
            $env:TMP = $origMockTemp
            Remove-Item Env:\AGY_TEST_RAM_SCRATCH_ACTIVE -ErrorAction SilentlyContinue
            Remove-Item Env:\AGY_TEST_ALWAYS_CLEAN -ErrorAction SilentlyContinue
            Remove-Item Env:\CI -ErrorAction SilentlyContinue
            Remove-Item Env:\GITHUB_ACTIONS -ErrorAction SilentlyContinue

            # 1. Keep-on-failure default (-Failed -ExitCode 42): schema, BOM-free, mtime touch, lock removed before IPC idle, notice emitted
            $activeHandle = Enter-TestRamScratch -ProjectName 'FailRetain' -MinFreeMB 1 -EstimatedRamDiskMB 64 -SkipMemWarmup -Quiet
            Assert-True $activeHandle.Active 'Scratch active for FailRetain'
            $runDir1 = $activeHandle.RunDir
            $lock1 = $activeHandle.LockPath
            $meta1 = Join-Path $runDir1 '.crb-retained.json'
            [System.IO.File]::WriteAllText((Join-Path $runDir1 'artifact.log'), 'failure-trace', $utf8NoBom)
            $pastTime = [DateTime]::UtcNow.AddSeconds(-45)
            [System.IO.Directory]::SetLastWriteTimeUtc($runDir1, $pastTime)

            $watcher1 = & $startIdleWatcher $rtPath $lock1 $meta1
            $exitInfo1 = @(& { Exit-TestRamScratch -Handle $activeHandle -Failed -ExitCode 42 } 6>&1 | ForEach-Object { $_.ToString() }) -join "`n"
            $activeHandle = $null
            $ipcEv1 = & $stopIdleWatcher $watcher1

            Assert-Equal $env:TEMP $origMockTemp 'TEMP restored on failed retention exit'
            Assert-Equal $env:TMP $origMockTemp 'TMP restored on failed retention exit'
            Assert-True ($null -eq [System.Environment]::GetEnvironmentVariable('AGY_TEST_RAM_SCRATCH_ACTIVE', 'Process')) 'AGY_TEST_RAM_SCRATCH_ACTIVE cleared'
            Assert-True ([System.IO.Directory]::Exists($runDir1)) 'Retained runDir survives on -Failed'
            Assert-True ([System.IO.File]::Exists((Join-Path $runDir1 'artifact.log'))) 'Scratch artifact preserved inside retained runDir'
            Assert-True (-not [System.IO.File]::Exists($lock1)) 'Lock file deleted on failed exit'
            Assert-True ([System.IO.File]::Exists($meta1)) '.crb-retained.json written'

            $metaBytes = [System.IO.File]::ReadAllBytes($meta1)
            Assert-True (-not ($metaBytes.Length -ge 3 -and $metaBytes[0] -eq 0xEF -and $metaBytes[1] -eq 0xBB -and $metaBytes[2] -eq 0xBF)) '.crb-retained.json has no UTF-8 BOM'
            $metaObj = ($utf8NoBom.GetString($metaBytes)) | ConvertFrom-Json
            Assert-Equal ([int]$metaObj.schemaVersion) 1 'schemaVersion is 1'
            Assert-Equal $metaObj.status 'failed' 'status is failed'
            Assert-Equal $metaObj.project 'FailRetain' 'project matches'
            Assert-Equal ([int]$metaObj.exitCode) 42 'exitCode matches 42'
            $finDt = [DateTime]::Parse($metaObj.finishedAtUtc, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime()
            $expDt = [DateTime]::Parse($metaObj.expiresAtUtc, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime()
            Assert-Equal ([int][Math]::Round(($expDt - $finDt).TotalSeconds)) 600 'Default TTL is 600s'
            $dirMtime = [System.IO.Directory]::GetLastWriteTimeUtc($runDir1)
            Assert-True ([Math]::Abs(($dirMtime - $finDt).TotalSeconds) -le 2.0) 'RunDir LastWriteTimeUtc touched to finishedAtUtc'
            Assert-True ($exitInfo1 -match [regex]::Escape($runDir1)) 'Retention notice includes runDir path'
            Assert-True ($exitInfo1 -match '10-minute TTL' -and $exitInfo1 -match 'Pin') 'Retention notice mentions 10-minute TTL and Pin'

            $idleEv1 = @($ipcEv1 | Where-Object { $_.State -eq 'idle' }) | Select-Object -First 1
            Assert-True ($null -ne $idleEv1) 'IPC idle notification sent after failed exit'
            Assert-True (-not $idleEv1.LockExistsAtNotify) 'Lock file removed BEFORE IPC idle notification sent'
            Assert-True $idleEv1.MetaExistsAtNotify '.crb-retained.json written BEFORE IPC idle notification sent'
            Remove-DirectoryReparseSafe -Path $runDir1

            # 1b. Default -Failed without -ExitCode defaults exitCode=1; custom -RetainSeconds=120 sets 120s TTL; -Quiet suppresses notice
            $activeHandle = Enter-TestRamScratch -ProjectName 'FailCustomTtl' -MinFreeMB 1 -EstimatedRamDiskMB 64 -SkipMemWarmup -Quiet
            $runDir1b = $activeHandle.RunDir
            $exitInfo1b = @(& { Exit-TestRamScratch -Handle $activeHandle -Failed -RetainSeconds 120 -Quiet } 6>&1 | ForEach-Object { $_.ToString() }) -join "`n"
            $activeHandle = $null
            Assert-True ([string]::IsNullOrWhiteSpace($exitInfo1b)) '-Quiet suppresses retention notice'
            $meta1b = ([System.IO.File]::ReadAllText((Join-Path $runDir1b '.crb-retained.json'), $utf8NoBom)) | ConvertFrom-Json
            Assert-Equal ([int]$meta1b.exitCode) 1 'Default ExitCode when omitted is 1'
            $fin1b = [DateTime]::Parse($meta1b.finishedAtUtc, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime()
            $exp1b = [DateTime]::Parse($meta1b.expiresAtUtc, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime()
            Assert-Equal ([int][Math]::Round(($exp1b - $fin1b).TotalSeconds)) 120 'Custom -RetainSeconds 120 sets 120s TTL'
            Remove-DirectoryReparseSafe -Path $runDir1b

            # 2. Symlink / reparse-point .crb-retained.json refusal (leaves reparse point intact, touches mtime, deletes lock)
            if ([System.IO.File]::Exists($rtPath)) { [System.IO.File]::Delete($rtPath) }
            $activeHandle = Enter-TestRamScratch -ProjectName 'SymlinkMeta' -MinFreeMB 1 -EstimatedRamDiskMB 64 -SkipMemWarmup -Quiet
            $runDir2 = $activeHandle.RunDir
            $lock2 = $activeHandle.LockPath
            $meta2 = Join-Path $runDir2 '.crb-retained.json'
            $symTargetFile = Join-Path $caseDir 'sym_meta_target.txt'
            [System.IO.File]::WriteAllText($symTargetFile, 'untouched-target', $utf8NoBom)
            $usedFileSymlink = $false
            try {
                New-Item -ItemType SymbolicLink -Path $meta2 -Target $symTargetFile -ErrorAction Stop | Out-Null
                $usedFileSymlink = $true
            }
            catch {
                New-Item -ItemType Junction -Path $meta2 -Target $juncSentinelDir | Out-Null
            }
            [System.IO.Directory]::SetLastWriteTimeUtc($runDir2, $pastTime)
            Exit-TestRamScratch -Handle $activeHandle -Failed -ExitCode 7 -Quiet
            $activeHandle = $null

            $meta2Attrs = [System.IO.File]::GetAttributes($meta2)
            Assert-True (($meta2Attrs -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) 'Reparse point .crb-retained.json must not be overwritten'
            if ($usedFileSymlink) {
                Assert-Equal ([System.IO.File]::ReadAllText($symTargetFile, $utf8NoBom)) 'untouched-target' 'Symlink target file untouched'
            }
            else {
                Assert-Equal ([System.IO.File]::ReadAllText((Join-Path $juncSentinelDir 'sentinel.txt'), $utf8NoBom)) 'keep-me' 'Junction target untouched'
            }
            Assert-True ([System.IO.Directory]::GetLastWriteTimeUtc($runDir2) -gt $pastTime.AddSeconds(10)) 'RunDir mtime still touched when reparse meta refused'
            Assert-True (-not [System.IO.File]::Exists($lock2)) 'Lock file still deleted when reparse meta refused'
            Remove-DirectoryReparseSafe -Path $runDir2

            # 3. Disk-full write failure resilience: Write-FileAtomicUtf8 throws IOException -> lock still deleted & mtime still touched
            $activeHandle = Enter-TestRamScratch -ProjectName 'DiskFullMeta' -MinFreeMB 1 -EstimatedRamDiskMB 64 -SkipMemWarmup -Quiet
            $runDir3 = $activeHandle.RunDir
            $lock3 = $activeHandle.LockPath
            [System.IO.Directory]::SetLastWriteTimeUtc($runDir3, $pastTime)
            Set-Item -Path 'Function:\Write-FileAtomicUtf8' -Value {
                param(
                    [Parameter(Mandatory = $true)][string]$Path,
                    [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Content,
                    [switch]$EnsureParentDir
                )
                $null = $Path, $Content, $EnsureParentDir
                throw (New-Object System.IO.IOException('There is not enough space on the disk.'))
            }
            try {
                Exit-TestRamScratch -Handle $activeHandle -Failed -ExitCode 19 -Quiet
                $activeHandle = $null
            }
            finally {
                Set-Item -Path 'Function:\Write-FileAtomicUtf8' -Value $origAtomicWriteFn
            }
            Assert-True ([System.IO.Directory]::Exists($runDir3)) 'RunDir retained despite disk-full metadata write failure'
            Assert-True (-not [System.IO.File]::Exists((Join-Path $runDir3 '.crb-retained.json'))) 'No .crb-retained.json on simulated disk-full'
            Assert-True ([System.IO.Directory]::GetLastWriteTimeUtc($runDir3) -gt $pastTime.AddSeconds(10)) 'RunDir LastWriteTimeUtc still touched despite metadata write failure'
            Assert-True (-not [System.IO.File]::Exists($lock3)) 'Lock file still deleted despite metadata write failure'
            Assert-Equal $env:TEMP $origMockTemp 'TEMP restored despite metadata write failure'
            Remove-DirectoryReparseSafe -Path $runDir3

            # 4. -AlwaysClean and AGY_TEST_ALWAYS_CLEAN=1 delete immediately even with -Failed
            $activeHandle = Enter-TestRamScratch -ProjectName 'AlwaysCleanSwitch' -MinFreeMB 1 -EstimatedRamDiskMB 64 -SkipMemWarmup -Quiet
            $runDir4 = $activeHandle.RunDir
            $lock4 = $activeHandle.LockPath
            Exit-TestRamScratch -Handle $activeHandle -Failed -ExitCode 5 -AlwaysClean -Quiet
            $activeHandle = $null
            Assert-True (-not [System.IO.Directory]::Exists($runDir4)) '-AlwaysClean deletes runDir immediately on -Failed'
            Assert-True (-not [System.IO.File]::Exists($lock4)) '-AlwaysClean deletes lock file on -Failed'

            $env:AGY_TEST_ALWAYS_CLEAN = '1'
            $activeHandle = Enter-TestRamScratch -ProjectName 'AlwaysCleanEnv' -MinFreeMB 1 -EstimatedRamDiskMB 64 -SkipMemWarmup -Quiet
            $runDir5 = $activeHandle.RunDir
            $lock5 = $activeHandle.LockPath
            Exit-TestRamScratch -Handle $activeHandle -Failed -ExitCode 6 -Quiet
            $activeHandle = $null
            Remove-Item Env:\AGY_TEST_ALWAYS_CLEAN -ErrorAction SilentlyContinue
            Assert-True (-not [System.IO.Directory]::Exists($runDir5)) 'AGY_TEST_ALWAYS_CLEAN=1 deletes runDir immediately on -Failed'
            Assert-True (-not [System.IO.File]::Exists($lock5)) 'AGY_TEST_ALWAYS_CLEAN=1 deletes lock file on -Failed'
        }
        finally {
            Set-Item -Path 'Function:\Write-FileAtomicUtf8' -Value $origAtomicWriteFn
            if ($null -ne $activeHandle -and $activeHandle.Active) {
                try { Exit-TestRamScratch -Handle $activeHandle -AlwaysClean -Quiet } catch {}
            }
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

    Register-TestCase 'TestRamScratch: pin-*.json validation, fail-closed corrupt/unsafe/Deny-ACL, and stale current-user pin detection' {
        $caseDir = Join-Path $tempRoot 'pin_locks'
        $testsDir = Join-Path $caseDir 'tests'
        $locksDir = Join-Path $testsDir '.locks'
        $user1001Dir = Join-Path $testsDir 'user_1001'
        $otherUserDir = Join-Path $testsDir 'other_2002'
        $juncTarget = Join-Path $caseDir 'junc_target'
        foreach ($d in @($locksDir, $user1001Dir, $otherUserDir, $juncTarget)) {
            [void][System.IO.Directory]::CreateDirectory($d)
        }
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)

        $getHash8 = {
            param([string]$Value)
            $sha = [System.Security.Cryptography.SHA256]::Create()
            try {
                $bytes = $sha.ComputeHash($utf8NoBom.GetBytes($Value.ToLowerInvariant()))
                return ([BitConverter]::ToString($bytes)).Replace('-', '').Substring(0, 8).ToLowerInvariant()
            }
            finally {
                $sha.Dispose()
            }
        }

        # 1. Valid kind=pin lock (mixed-case runDir tests ToLowerInvariant hash8; stays live when -UserTestsDir omitted or other user)
        $validRunName = 'MyProj-20261231-AbCdEf'
        $validRunDir = Join-Path $user1001Dir $validRunName
        [void][System.IO.Directory]::CreateDirectory($validRunDir)
        $validHash8 = & $getHash8 $validRunName
        $validPinPath = Join-Path $locksDir "pin-user_1001-$validHash8.json"
        [System.IO.File]::WriteAllText($validPinPath, (@{
            schemaVersion = 1
            kind          = 'pin'
            userKey       = 'user_1001'
            runDir        = $validRunName
            project       = 'MyProj'
            pinnedAt      = '2026-12-31T01:00:00.000Z'
        } | ConvertTo-Json -Compress), $utf8NoBom)

        $snapOmitted = Get-AgyTestLocksSnapshot -LocksDir $locksDir
        Assert-True (-not $snapOmitted.HasUnresolvedTestLocks) 'Valid pin lock never sets HasUnresolvedTestLocks'
        Assert-Equal $snapOmitted.DeadLockFiles.Count 0 'Valid pin lock stays live when -UserTestsDir omitted'
        Assert-Equal $snapOmitted.LiveLocks.Count 1 'Valid pin lock reported in LiveLocks when -UserTestsDir omitted'
        Assert-Equal ([bool]$snapOmitted.LiveLocks[0].Pinned) $true 'Pin lock emits Pinned=$true'
        Assert-Equal $snapOmitted.LiveLocks[0].PinnedAt '2026-12-31T01:00:00.000Z' 'Pin lock preserves PinnedAt'
        Assert-Equal $snapOmitted.LiveLocks[0].Kind 'pin' 'Pin lock Kind is pin'
        Assert-Equal ([bool]$snapOmitted.LiveLocks[0].Unverified) $false 'Pin lock Unverified is false'
        Assert-True ($null -eq $snapOmitted.LiveLocks[0].Pid) 'Pin lock Pid is null'

        $snapOtherUser = Get-AgyTestLocksSnapshot -LocksDir $locksDir -UserTestsDir $otherUserDir
        Assert-Equal $snapOtherUser.LiveLocks.Count 1 'Pin lock for user_1001 stays live when -UserTestsDir is other_2002'
        Assert-Equal $snapOtherUser.DeadLockFiles.Count 0 'Pin lock for other user is not classified as dead'

        $snapMatchingUser = Get-AgyTestLocksSnapshot -LocksDir $locksDir -UserTestsDir $user1001Dir
        Assert-Equal $snapMatchingUser.LiveLocks.Count 1 'Pin lock stays live when target runDir exists under -UserTestsDir'
        Assert-Equal $snapMatchingUser.DeadLockFiles.Count 0 'Existing target runDir not dead'

        # 2. Stale current-user pin detection via synthetic -UserTestsDir classifies into DeadLockFiles without deleting
        $missingRunName = 'StaleProj-20261231-000001'
        $missingHash8 = & $getHash8 $missingRunName
        $stalePinPath = Join-Path $locksDir "pin-user_1001-$missingHash8.json"
        [System.IO.File]::WriteAllText($stalePinPath, (@{
            schemaVersion = 1
            kind          = 'pin'
            userKey       = 'user_1001'
            runDir        = $missingRunName
            project       = 'StaleProj'
            pinnedAt      = '2026-12-31T00:00:00.000Z'
        } | ConvertTo-Json -Compress), $utf8NoBom)

        $snapStale = Get-AgyTestLocksSnapshot -LocksDir $locksDir -UserTestsDir $user1001Dir
        Assert-True (-not $snapStale.HasUnresolvedTestLocks) 'Stale pin lock does not set HasUnresolvedTestLocks'
        Assert-Equal $snapStale.LiveLocks.Count 1 'Only the non-stale pin lock stays live'
        Assert-Equal $snapStale.DeadLockFiles.Count 1 'Stale current-user pin classified into DeadLockFiles'
        Assert-Equal $snapStale.DeadLockFiles[0] $stalePinPath 'Stale pin path matches DeadLockFiles'
        Assert-True ([System.IO.File]::Exists($stalePinPath)) 'Get-AgyTestLocksSnapshot must not delete stale pin file itself'
        [System.IO.File]::Delete($stalePinPath)

        # 3. Deny-ACL (UnauthorizedAccessException) on target dir fails closed (kept live, NOT in DeadLockFiles)
        $deniedRunName = 'DeniedProj-20261231-112233'
        $deniedHash8 = & $getHash8 $deniedRunName
        $deniedProbeUserDir = Join-Path $testsDir 'denyuser_1001'
        $deniedProbeTarget = Join-Path $deniedProbeUserDir $deniedRunName
        [void][System.IO.Directory]::CreateDirectory($deniedProbeTarget)
        $deniedUserPinPath = Join-Path $locksDir "pin-denyuser_1001-$deniedHash8.json"
        [System.IO.File]::WriteAllText($deniedUserPinPath, (@{
            schemaVersion = 1
            kind          = 'pin'
            userKey       = 'denyuser_1001'
            runDir        = $deniedRunName
            project       = 'DeniedProj'
            pinnedAt      = '2026-12-31T01:05:00.000Z'
        } | ConvertTo-Json -Compress), $utf8NoBom)

        $currentSid = [System.Security.Principal.WindowsIdentity]::GetCurrent().User
        $denyRule = New-Object System.Security.AccessControl.FileSystemAccessRule(
            $currentSid,
            'ReadData,ReadAttributes,ListDirectory',
            'ContainerInherit,ObjectInherit',
            'None',
            'Deny'
        )
        $acl = Get-Acl -LiteralPath $deniedProbeUserDir
        $acl.AddAccessRule($denyRule)
        Set-Acl -LiteralPath $deniedProbeUserDir -AclObject $acl
        try {
            $snapDeny = Get-AgyTestLocksSnapshot -LocksDir $locksDir -UserTestsDir $deniedProbeUserDir
            Assert-True (-not $snapDeny.HasUnresolvedTestLocks) 'Deny-ACL pin probe does not set HasUnresolvedTestLocks'
            Assert-Equal $snapDeny.DeadLockFiles.Count 0 'Deny-ACL target must fail closed (NOT in DeadLockFiles)'
            $denyEntry = @($snapDeny.LiveLocks | Where-Object { $_.FileName -eq [System.IO.Path]::GetFileName($deniedUserPinPath) })
            Assert-Equal $denyEntry.Count 1 'Deny-ACL target pin lock remains live'
        }
        finally {
            $aclRestore = Get-Acl -LiteralPath $deniedProbeUserDir
            $null = $aclRestore.RemoveAccessRuleAll($denyRule)
            Set-Acl -LiteralPath $deniedProbeUserDir -AclObject $aclRestore
        }
        [System.IO.File]::Delete($deniedUserPinPath)

        # Also if -UserTestsDir itself is a ReparsePoint (junction), pin lock fails closed (stays live)
        $reparseUserDir = Join-Path $testsDir 'repuser_1001'
        New-Item -ItemType Junction -Path $reparseUserDir -Target $juncTarget | Out-Null
        $repPinPath = Join-Path $locksDir "pin-repuser_1001-$missingHash8.json"
        [System.IO.File]::WriteAllText($repPinPath, (@{
            schemaVersion = 1; kind = 'pin'; userKey = 'repuser_1001'; runDir = $missingRunName; project = 'RepProj'
        } | ConvertTo-Json -Compress), $utf8NoBom)
        $snapRepUser = Get-AgyTestLocksSnapshot -LocksDir $locksDir -UserTestsDir $reparseUserDir
        Assert-Equal $snapRepUser.DeadLockFiles.Count 0 'ReparsePoint -UserTestsDir must fail closed and keep pin live'
        Assert-Equal (@($snapRepUser.LiveLocks | Where-Object { $_.FileName -eq [System.IO.Path]::GetFileName($repPinPath) })).Count 1 'ReparsePoint -UserTestsDir keeps pin in LiveLocks'
        [System.IO.File]::Delete($repPinPath)
        Remove-DirectoryReparseSafe -Path $reparseUserDir

        # 4. Symlinked pin-*.json is skipped without setting HasUnresolvedTestLocks (when file symlinks permitted), and junction named pin-*.json does not fail
        $juncPinPath = Join-Path $locksDir 'pin-user_1001-deadbeef.json'
        New-Item -ItemType Junction -Path $juncPinPath -Target $juncTarget | Out-Null
        $snapJuncPin = Get-AgyTestLocksSnapshot -LocksDir $locksDir -UserTestsDir $user1001Dir
        Assert-True (-not $snapJuncPin.HasUnresolvedTestLocks) 'Directory junction named pin-*.json does not trigger unresolved'
        Remove-DirectoryReparseSafe -Path $juncPinPath

        $symPinTarget = Join-Path $caseDir 'sym_pin_target.json'
        $symPinPath = Join-Path $locksDir "pin-user_1001-$missingHash8.json"
        [System.IO.File]::WriteAllText($symPinTarget, (@{
            schemaVersion = 1; kind = 'pin'; userKey = 'user_1001'; runDir = $missingRunName; project = 'SymProj'
        } | ConvertTo-Json -Compress), $utf8NoBom)
        $createdPinSym = $false
        try {
            New-Item -ItemType SymbolicLink -Path $symPinPath -Target $symPinTarget -ErrorAction Stop | Out-Null
            $createdPinSym = $true
        }
        catch {
            $createdPinSym = $false
        }
        if ($createdPinSym) {
            $snapSymPin = Get-AgyTestLocksSnapshot -LocksDir $locksDir -UserTestsDir $user1001Dir
            Assert-True (-not $snapSymPin.HasUnresolvedTestLocks) 'Symlinked pin-*.json skipped without HasUnresolvedTestLocks'
            Assert-Equal $snapSymPin.DeadLockFiles.Count 0 'Symlinked pin-*.json not added to DeadLockFiles'
            Assert-Equal (@($snapSymPin.LiveLocks | Where-Object { $_.FileName -eq [System.IO.Path]::GetFileName($symPinPath) })).Count 0 'Symlinked pin-*.json not added to LiveLocks'
            [System.IO.File]::Delete($symPinPath)
        }

        # 5. Corrupt, mismatched userKey, mismatched hash8, and unsafe runDir segment fail closed (HasUnresolvedTestLocks=$true)
        $badPinCases = @(
            @{ Name = 'pin-badname.json'; Content = '{}' },
            @{ Name = 'pin-user_1001-BADHEX00.json'; Content = '{}' },
            @{ Name = "pin-user_1001-$validHash8.json.corrupt"; Content = $null },
            @{ Name = "pin-user_1001-$missingHash8.json"; Content = '{not-valid-json' },
            @{ Name = "pin-user_1001-$missingHash8.json"; Content = (@{ kind = 'test'; userKey = 'user_1001'; runDir = $missingRunName } | ConvertTo-Json -Compress) },
            @{ Name = "pin-user_1001-$missingHash8.json"; Content = (@{ kind = 'pin'; userKey = 'other_9999'; runDir = $missingRunName } | ConvertTo-Json -Compress) },
            @{ Name = 'pin-user_1001-00000000.json'; Content = (@{ kind = 'pin'; userKey = 'user_1001'; runDir = $missingRunName } | ConvertTo-Json -Compress) }
        )
        foreach ($unsafeSeg in @('..\escape', 'a\b', 'a/b', 'C:drive', 'CON', 'NUL.txt', 'dotend.', '..')) {
            $uHash = & $getHash8 $unsafeSeg
            $badPinCases += @{
                Name    = "pin-user_1001-$uHash.json"
                Content = (@{ kind = 'pin'; userKey = 'user_1001'; runDir = $unsafeSeg } | ConvertTo-Json -Compress)
            }
        }

        foreach ($bpc in $badPinCases) {
            if ($null -eq $bpc.Content) { continue }
            $bpPath = Join-Path $locksDir $bpc.Name
            [System.IO.File]::WriteAllText($bpPath, $bpc.Content, $utf8NoBom)
            try {
                $snapBad = Get-AgyTestLocksSnapshot -LocksDir $locksDir -UserTestsDir $user1001Dir
                Assert-True $snapBad.HasUnresolvedTestLocks "Invalid pin lock '$($bpc.Name)' ($($bpc.Content)) must set HasUnresolvedTestLocks"
                Assert-Equal $snapBad.DeadLockFiles.Count 0 "Invalid pin lock '$($bpc.Name)' must not enter DeadLockFiles"
                Assert-Equal $snapBad.LiveLocks.Count 1 "Only existing valid pin lock stays in LiveLocks during '$($bpc.Name)'"
            }
            finally {
                if ([System.IO.File]::Exists($bpPath)) { [System.IO.File]::Delete($bpPath) }
            }
        }
    }

    Register-TestCase 'TestRamScratch: lowSpaceWarnPct percentage headroom, -RamDiskRoot config read, and explicit -MinFreeMB override' {
        $caseDir = Join-Path $tempRoot 'ram_pct'
        $substBack = Join-Path $caseDir 'subst_back'
        $crbData = Join-Path $caseDir 'crb_data'
        $origMockTemp = Join-Path $caseDir 'orig_temp'
        foreach ($d in @($substBack, $crbData, $origMockTemp)) {
            [void][System.IO.Directory]::CreateDirectory($d)
        }

        $envKeys = @(
            'CACHED_RAM_BUILD_DATA_DIR', 'TEMP', 'TMP',
            'AGY_TEST_FIXED_TEMP_DIR', 'CRB_TEST_FIXED_TEMP_DIR',
            'AGY_TEST_RAM_SCRATCH_ACTIVE', 'PYTHONDONTWRITEBYTECODE',
            'CI', 'GITHUB_ACTIONS'
        )
        $savedEnv = @{}
        foreach ($k in $envKeys) {
            $savedEnv[$k] = [System.Environment]::GetEnvironmentVariable($k, 'Process')
        }

        $drive = ''
        $activeHandle = $null
        try {
            $drive = New-MockSubstDrive -TargetDir $substBack
            $ramRoot = "${drive}:\pct_root"
            $locksDir = Join-Path $ramRoot 'tests\.locks'
            [void][System.IO.Directory]::CreateDirectory($locksDir)

            $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
            $cfgPath = Join-Path $crbData 'config.json'
            $writeCfgWithPct = {
                param([bool]$IncludePct, $PctVal, [string]$State = 'active')
                $buildObj = [ordered]@{ rootSubfolder = 'pct_root' }
                if ($IncludePct) {
                    $buildObj['lowSpaceWarnPct'] = $PctVal
                }
                $json = (@{
                    schemaVersion = 1
                    state         = $State
                    pendingJob    = $null
                    volume        = @{ driveLetter = $drive }
                    build         = $buildObj
                } | ConvertTo-Json -Depth 4)
                [System.IO.File]::WriteAllText($cfgPath, $json, $utf8NoBom)
            }

            $env:CACHED_RAM_BUILD_DATA_DIR = $crbData
            $env:TEMP = $origMockTemp
            $env:TMP = $origMockTemp
            Remove-Item Env:\AGY_TEST_RAM_SCRATCH_ACTIVE -ErrorAction SilentlyContinue
            Remove-Item Env:\AGY_TEST_FIXED_TEMP_DIR -ErrorAction SilentlyContinue
            Remove-Item Env:\CRB_TEST_FIXED_TEMP_DIR -ErrorAction SilentlyContinue
            Remove-Item Env:\CI -ErrorAction SilentlyContinue
            Remove-Item Env:\GITHUB_ACTIONS -ErrorAction SilentlyContinue

            $driveInfo = New-Object System.IO.DriveInfo("${drive}:\")
            $totalBytes = [int64]$driveInfo.TotalSize
            $availBytes = [int64]$driveInfo.AvailableFreeSpace
            $availMB = [math]::Floor($availBytes / 1MB)

            # 1. Config parsing & omitted -MinFreeMB uses build.lowSpaceWarnPct (default 10%, custom 5..20%)
            $pctCases = @(
                @{ Label = 'absent'; Include = $false; Raw = $null; ExpectedPct = 10 },
                @{ Label = 'below-min-4'; Include = $true; Raw = 4; ExpectedPct = 10 },
                @{ Label = 'above-max-21'; Include = $true; Raw = 21; ExpectedPct = 10 },
                @{ Label = 'float-10.5'; Include = $true; Raw = 10.5; ExpectedPct = 10 },
                @{ Label = 'non-numeric'; Include = $true; Raw = 'abc'; ExpectedPct = 10 },
                @{ Label = 'null-val'; Include = $true; Raw = $null; ExpectedPct = 10 },
                @{ Label = 'custom-5'; Include = $true; Raw = 5; ExpectedPct = 5 },
                @{ Label = 'custom-15'; Include = $true; Raw = 15; ExpectedPct = 15 },
                @{ Label = 'custom-20'; Include = $true; Raw = 20; ExpectedPct = 20 }
            )

            foreach ($tc in $pctCases) {
                & $writeCfgWithPct $tc.Include $tc.Raw 'active'
                $resolvedCfg = Resolve-AgyTestActiveRamRootFromConfig -ConfigPath $cfgPath
                Assert-True ($null -ne $resolvedCfg) "Config must resolve for $($tc.Label)"
                Assert-Equal ([int]$resolvedCfg.MinFreePct) $tc.ExpectedPct "MinFreePct for $($tc.Label)"

                $minFreeBytes = [int64][math]::Ceiling([double]$totalBytes * ($tc.ExpectedPct / 100.0))
                $expectedPass = ($totalBytes -gt 0) -and ($availBytes -ge $minFreeBytes)

                $targetCheck = Resolve-AgyTestRamTarget
                Assert-Equal ([bool]$targetCheck.Available) $expectedPass "Resolve-AgyTestRamTarget omitted -MinFreeMB for $($tc.Label)"

                $activeHandle = Enter-TestRamScratch -ProjectName "Pct_$($tc.Label)" -EstimatedRamDiskMB 64 -SkipMemWarmup -Quiet
                Assert-Equal ([bool]$activeHandle.Active) $expectedPass "Enter-TestRamScratch omitted -MinFreeMB for $($tc.Label)"
                if ($expectedPass) {
                    Exit-TestRamScratch -Handle $activeHandle -Quiet
                    $activeHandle = $null
                }
                else {
                    Assert-Equal $activeHandle.FallbackReason 'low-free-space' "Low free space reason for $($tc.Label)"
                    $activeHandle = $null
                }
            }

            # 2. -RamDiskRoot override still reads build.lowSpaceWarnPct from config.json (even when config state is not active)
            & $writeCfgWithPct $true 15 'unmounted'
            $overrideMinBytes = [int64][math]::Ceiling([double]$totalBytes * (15 / 100.0))
            $overrideExpectedPass = ($totalBytes -gt 0) -and ($availBytes -ge $overrideMinBytes)
            $overrideTarget = Resolve-AgyTestRamTarget -RamDiskRoot $ramRoot
            Assert-Equal ([bool]$overrideTarget.Available) $overrideExpectedPass '-RamDiskRoot target respects config.json lowSpaceWarnPct'

            $activeHandle = Enter-TestRamScratch -ProjectName 'Pct_OverrideRoot' -RamDiskRoot $ramRoot -EstimatedRamDiskMB 64 -SkipMemWarmup -Quiet
            Assert-Equal ([bool]$activeHandle.Active) $overrideExpectedPass '-RamDiskRoot Enter-TestRamScratch respects config.json lowSpaceWarnPct'
            if ($overrideExpectedPass) {
                Exit-TestRamScratch -Handle $activeHandle -Quiet
            }
            $activeHandle = $null

            # -RamDiskRoot without config.json falls back to default 10%
            [System.IO.File]::Delete($cfgPath)
            $defaultMinBytes = [int64][math]::Ceiling([double]$totalBytes * (10 / 100.0))
            $defaultExpectedPass = ($totalBytes -gt 0) -and ($availBytes -ge $defaultMinBytes)
            $activeHandle = Enter-TestRamScratch -ProjectName 'Pct_OverrideNoCfg' -RamDiskRoot $ramRoot -EstimatedRamDiskMB 64 -SkipMemWarmup -Quiet
            Assert-Equal ([bool]$activeHandle.Active) $defaultExpectedPass '-RamDiskRoot without config.json defaults to 10%'
            if ($defaultExpectedPass) {
                Exit-TestRamScratch -Handle $activeHandle -Quiet
            }
            $activeHandle = $null

            # 3. Explicit -MinFreeMB overrides the percentage gate
            & $writeCfgWithPct $true 5 'active'
            if ($availMB -ge 1) {
                $activeHandle = Enter-TestRamScratch -ProjectName 'ExplicitPass' -MinFreeMB 1 -EstimatedRamDiskMB 64 -SkipMemWarmup -Quiet
                Assert-True $activeHandle.Active 'Explicit -MinFreeMB 1 passes when >= 1 MB free'
                Exit-TestRamScratch -Handle $activeHandle -Quiet
                $activeHandle = $null
            }
            if ($availMB -lt 1048575) {
                $reqMB = [int][Math]::Min(1048576, $availMB + 65536)
                $activeHandle = Enter-TestRamScratch -ProjectName 'ExplicitFail' -MinFreeMB $reqMB -EstimatedRamDiskMB 64 -SkipMemWarmup -Quiet
                Assert-True (-not $activeHandle.Active) 'Explicit -MinFreeMB above available space overrides 5% gate and falls back'
                Assert-Equal $activeHandle.FallbackReason 'low-free-space' 'Explicit -MinFreeMB fallback reason'
                $activeHandle = $null
            }
        }
        finally {
            if ($null -ne $activeHandle -and $activeHandle.Active) {
                try { Exit-TestRamScratch -Handle $activeHandle -Quiet } catch {}
            }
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

    Register-TestCase 'TestRamScratch: Send-AgyCrbIpcNotify, Send-AgyTestIpcNotify wrapper & Resolve-AgyTestLowSpaceWarnPct DefaultPct' {
        # 1. Resolve-AgyTestLowSpaceWarnPct -DefaultPct clamping & fallback
        Assert-Equal (Resolve-AgyTestLowSpaceWarnPct -BuildConfig $null) 10 'DefaultPct defaults to 10'
        Assert-Equal (Resolve-AgyTestLowSpaceWarnPct -BuildConfig $null -DefaultPct 15) 15 'Custom DefaultPct 15 respected'
        Assert-Equal (Resolve-AgyTestLowSpaceWarnPct -BuildConfig $null -DefaultPct 2) 5 'DefaultPct clamped to min 5'
        Assert-Equal (Resolve-AgyTestLowSpaceWarnPct -BuildConfig $null -DefaultPct 35) 20 'DefaultPct clamped to max 20'
        Assert-Equal (Resolve-AgyTestLowSpaceWarnPct -BuildConfig ([pscustomobject]@{ lowSpaceWarnPct = 12 }) -DefaultPct 15) 12 'Valid config overrides DefaultPct'
        Assert-Equal (Resolve-AgyTestLowSpaceWarnPct -BuildConfig ([pscustomobject]@{ lowSpaceWarnPct = 99 }) -DefaultPct 14) 14 'Out-of-range config falls back to DefaultPct'

        $missingCfg = Join-Path $tempRoot 'missing_pct_cfg.json'
        Assert-Equal (Read-AgyTestLowSpaceWarnPctFromConfigFile -ConfigPath $missingCfg -DefaultPct 16) 16 'Read-AgyTestLowSpaceWarnPctFromConfigFile forwards DefaultPct'

        $pctFileDir = Join-Path $tempRoot 'read_pct_files'
        [void][System.IO.Directory]::CreateDirectory($pctFileDir)
        $utf8NoBomCfg = New-Object System.Text.UTF8Encoding($false)

        $validPctFile = Join-Path $pctFileDir 'valid_15.json'
        [System.IO.File]::WriteAllText($validPctFile, '{"build":{"lowSpaceWarnPct":15}}', $utf8NoBomCfg)
        Assert-Equal (Read-AgyTestLowSpaceWarnPctFromConfigFile -ConfigPath $validPctFile -DefaultPct 10) 15 'Read-AgyTestLowSpaceWarnPctFromConfigFile reads valid lowSpaceWarnPct 15'

        $oobPctFile = Join-Path $pctFileDir 'oob_50.json'
        [System.IO.File]::WriteAllText($oobPctFile, '{"build":{"lowSpaceWarnPct":50}}', $utf8NoBomCfg)
        Assert-Equal (Read-AgyTestLowSpaceWarnPctFromConfigFile -ConfigPath $oobPctFile -DefaultPct 12) 12 'Read-AgyTestLowSpaceWarnPctFromConfigFile falls back on out-of-range 50'

        $corruptPctFile = Join-Path $pctFileDir 'corrupt.json'
        [System.IO.File]::WriteAllText($corruptPctFile, '{not-valid-json', $utf8NoBomCfg)
        Assert-Equal (Read-AgyTestLowSpaceWarnPctFromConfigFile -ConfigPath $corruptPctFile -DefaultPct 14) 14 'Read-AgyTestLowSpaceWarnPctFromConfigFile falls back on corrupt JSON'

        # 2. Send-AgyCrbIpcNotify fail-closed paths & live HTTP delivery
        $ipcDir = Join-Path $tempRoot 'ipc_notify'
        [void][System.IO.Directory]::CreateDirectory($ipcDir)
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)

        # Missing runtime.json -> $false
        Assert-True (-not (Send-AgyCrbIpcNotify -DataDir $ipcDir -EventName 'custom-ev')) 'Missing runtime.json returns false'

        # Dead PID -> $false
        $rtPath = Join-Path $ipcDir 'runtime.json'
        [System.IO.File]::WriteAllText($rtPath, '{"port":54321,"token":"tok-1","pid":999999}', $utf8NoBom)
        Assert-True (-not (Send-AgyCrbIpcNotify -DataDir $ipcDir -EventName 'custom-ev')) 'Dead PID returns false'

        $invokeSingleHttpCapture = {
            param([scriptblock]$Action)
            $listener = New-Object System.Net.Sockets.TcpListener ([System.Net.IPAddress]::Loopback, 0)
            $listener.Start()
            $port = ([System.Net.IPEndPoint]$listener.LocalEndpoint).Port
            $psServer = [System.Management.Automation.PowerShell]::Create()
            try {
                $null = $psServer.AddScript({
                    param($TcpListener)
                    $client = $TcpListener.AcceptTcpClient()
                    try {
                        $stream = $client.GetStream()
                        $stream.ReadTimeout = 5000
                        $buf = New-Object byte[] 4096
                        $sb = New-Object System.Text.StringBuilder
                        $headerEnd = -1
                        while ($headerEnd -lt 0) {
                            $n = $stream.Read($buf, 0, $buf.Length)
                            if ($n -le 0) { break }
                            [void]$sb.Append([System.Text.Encoding]::UTF8.GetString($buf, 0, $n))
                            $headerEnd = $sb.ToString().IndexOf("`r`n`r`n", [System.StringComparison]::Ordinal)
                        }
                        $rawReq = $sb.ToString()
                        $body = ''
                        if ($headerEnd -ge 0) {
                            $headersPart = $rawReq.Substring(0, $headerEnd)
                            $bodyPart = $rawReq.Substring($headerEnd + 4)
                            $contentLen = 0
                            if ($headersPart -match '(?im)^Content-Length:\s*(\d+)\s*$') {
                                $contentLen = [int]$Matches[1]
                            }
                            $bodyBytes = [System.Text.Encoding]::UTF8.GetBytes($bodyPart)
                            if ($bodyBytes.Length -lt $contentLen) {
                                $ms = New-Object System.IO.MemoryStream
                                $ms.Write($bodyBytes, 0, $bodyBytes.Length)
                                while ($ms.Length -lt $contentLen) {
                                    $n = $stream.Read($buf, 0, $buf.Length)
                                    if ($n -le 0) { break }
                                    $ms.Write($buf, 0, $n)
                                }
                                $body = [System.Text.Encoding]::UTF8.GetString($ms.ToArray())
                                $ms.Dispose()
                            }
                            else {
                                $body = $bodyPart
                            }
                        }
                        $respBytes = [System.Text.Encoding]::ASCII.GetBytes("HTTP/1.1 200 OK`r`nContent-Length: 2`r`nConnection: close`r`n`r`n{}")
                        $stream.Write($respBytes, 0, $respBytes.Length)
                        $stream.Flush()
                        return [pscustomobject]@{ Raw = $rawReq; Body = $body }
                    }
                    finally {
                        $client.Close()
                    }
                }).AddArgument($listener)
                $asyncHandle = $psServer.BeginInvoke()
                $actionResult = & $Action $port
                $serverOut = $psServer.EndInvoke($asyncHandle) | Select-Object -First 1
                return [pscustomobject]@{ Result = $actionResult; Request = $serverOut }
            }
            finally {
                try { $listener.Stop() } catch {}
                $psServer.Dispose()
            }
        }

        $customRes = & $invokeSingleHttpCapture {
            param([int]$Port)
            [System.IO.File]::WriteAllText($rtPath, (@{ port = $Port; token = 'tok-crb'; pid = [int]$PID } | ConvertTo-Json -Compress), $utf8NoBom)
            Send-AgyCrbIpcNotify -DataDir $ipcDir -EventName 'build-lock-change' -Payload @{ project = 'demo'; active = $true; event = 'ignored-override' } -TimeoutMs 3000
        }
        Assert-True $customRes.Result 'Send-AgyCrbIpcNotify returns true on HTTP 200'
        Assert-True ($customRes.Request.Raw -match 'POST /ipc/notify ') 'Targets POST /ipc/notify'
        Assert-True ($customRes.Request.Raw -match 'Authorization:\s*Bearer tok-crb') 'Sends bearer token'
        $customPayload = $customRes.Request.Body | ConvertFrom-Json
        Assert-Equal $customPayload.event 'build-lock-change' 'Custom EventName preserved over Payload.event'
        Assert-Equal $customPayload.project 'demo' 'Custom payload project preserved'
        Assert-Equal ([bool]$customPayload.active) $true 'Custom payload boolean preserved'

        $wrapRes = & $invokeSingleHttpCapture {
            param([int]$Port)
            [System.IO.File]::WriteAllText($rtPath, (@{ port = $Port; token = 'tok-wrap'; pid = [int]$PID } | ConvertTo-Json -Compress), $utf8NoBom)
            Send-AgyTestIpcNotify -DataDir $ipcDir -Project 'UnitProj' -State 'idle' -TimeoutMs 3000
        }
        Assert-True $wrapRes.Result 'Send-AgyTestIpcNotify wrapper returns true on HTTP 200'
        $wrapPayload = $wrapRes.Request.Body | ConvertFrom-Json
        Assert-Equal $wrapPayload.event 'test-lock-change' 'Wrapper uses test-lock-change event'
        Assert-Equal $wrapPayload.project 'UnitProj' 'Wrapper forwards project'
        Assert-Equal $wrapPayload.state 'idle' 'Wrapper forwards state'
    }

    Register-TestCase 'TestRamScratch: config.json vmWarmupEnabled, vmWarmupMinMB, and legacy vmWarmupTriggerMB migration' {
        $caseDir = Join-Path $tempRoot 'ram_warmup_cfg'
        $substBack = Join-Path $caseDir 'subst_back'
        $crbData = Join-Path $caseDir 'crb_data'
        foreach ($d in @($substBack, $crbData)) {
            [void][System.IO.Directory]::CreateDirectory($d)
        }

        $envKeys = @('CACHED_RAM_BUILD_DATA_DIR', 'AGY_TEST_RAM_SCRATCH_ACTIVE', 'CI', 'GITHUB_ACTIONS')
        $savedEnv = @{}
        foreach ($k in $envKeys) {
            $savedEnv[$k] = [System.Environment]::GetEnvironmentVariable($k, 'Process')
        }

        $drive = ''
        try {
            $drive = New-MockSubstDrive -TargetDir $substBack
            $ramRoot = "${drive}:\vmcfg_root"
            $locksDir = Join-Path $ramRoot 'tests\.locks'
            [void][System.IO.Directory]::CreateDirectory($locksDir)

            $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
            $cfgPath = Join-Path $crbData 'config.json'
            $env:CACHED_RAM_BUILD_DATA_DIR = $crbData
            Remove-Item Env:\AGY_TEST_RAM_SCRATCH_ACTIVE -ErrorAction SilentlyContinue
            Remove-Item Env:\CI -ErrorAction SilentlyContinue
            Remove-Item Env:\GITHUB_ACTIONS -ErrorAction SilentlyContinue

            $writeWarmupCfg = {
                param([hashtable]$BuildFields)
                $bld = [ordered]@{ rootSubfolder = 'vmcfg_root' }
                foreach ($bk in $BuildFields.Keys) {
                    $bld[$bk] = $BuildFields[$bk]
                }
                $json = (@{
                    schemaVersion = 1
                    state         = 'active'
                    pendingJob    = $null
                    volume        = @{ driveLetter = $drive }
                    build         = $bld
                } | ConvertTo-Json -Depth 4)
                [System.IO.File]::WriteAllText($cfgPath, $json, $utf8NoBom)
            }

            # 1. Defaults when build object exists without vmWarmup* keys
            & $writeWarmupCfg @{}
            $tDefault = Resolve-AgyTestRamTarget -MinFreeMB 1
            Assert-True $tDefault.Available 'Target available with default warmup config'
            Assert-Equal ([bool]$tDefault.VmWarmupEnabled) $true 'VmWarmupEnabled defaults to true'
            Assert-Equal ([int]$tDefault.VmWarmupMinMB) 512 'VmWarmupMinMB defaults to 512 when build object exists'
            Assert-Equal ([int64]$tDefault.MinFreeBytes) (1L * 1MB) 'MinFreeBytes reflects -MinFreeMB'

            # 2. Explicit vmWarmupEnabled=$false and vmWarmupMinMB
            & $writeWarmupCfg @{ vmWarmupEnabled = $false; vmWarmupMinMB = 1024 }
            $tExplicit = Resolve-AgyTestRamTarget -MinFreeMB 1
            Assert-Equal ([bool]$tExplicit.VmWarmupEnabled) $false 'Explicit vmWarmupEnabled=false respected'
            Assert-Equal ([int]$tExplicit.VmWarmupMinMB) 1024 'Explicit vmWarmupMinMB=1024 respected'

            # 3. Clamping of out-of-range vmWarmupMinMB [256..65536]
            & $writeWarmupCfg @{ vmWarmupMinMB = 128 }
            $tLowClamp = Resolve-AgyTestRamTarget -MinFreeMB 1
            Assert-Equal ([int]$tLowClamp.VmWarmupMinMB) 256 'vmWarmupMinMB < 256 clamped to 256'

            & $writeWarmupCfg @{ vmWarmupMinMB = 99999 }
            $tHighClamp = Resolve-AgyTestRamTarget -MinFreeMB 1
            Assert-Equal ([int]$tHighClamp.VmWarmupMinMB) 65536 'vmWarmupMinMB > 65536 clamped to 65536'

            # 4. Legacy vmWarmupTriggerMB migration (including < 256 floor and non-bool check)
            & $writeWarmupCfg @{ vmWarmupTriggerMB = 1024 }
            $tMig = Resolve-AgyTestRamTarget -MinFreeMB 1
            Assert-Equal ([int]$tMig.VmWarmupMinMB) 1024 'Legacy vmWarmupTriggerMB=1024 migrates to 1024'

            & $writeWarmupCfg @{ vmWarmupTriggerMB = 128 }
            $tMigFloor = Resolve-AgyTestRamTarget -MinFreeMB 1
            Assert-Equal ([int]$tMigFloor.VmWarmupMinMB) 256 'Legacy vmWarmupTriggerMB=128 migrates with 256 floor'

            & $writeWarmupCfg @{ vmWarmupTriggerMB = $true }
            $tMigBool = Resolve-AgyTestRamTarget -MinFreeMB 1
            Assert-Equal ([int]$tMigBool.VmWarmupMinMB) 512 'Boolean vmWarmupTriggerMB ignored and falls back to 512'

            & $writeWarmupCfg @{ vmWarmupMinMB = 768; vmWarmupTriggerMB = 1536 }
            $tBoth = Resolve-AgyTestRamTarget -MinFreeMB 1
            Assert-Equal ([int]$tBoth.VmWarmupMinMB) 768 'Explicit vmWarmupMinMB takes precedence over legacy vmWarmupTriggerMB'

            # 5. -RamDiskRoot override reads config.json when present and defaults to ($true, 256) when missing/no-build
            & $writeWarmupCfg @{ vmWarmupEnabled = $false; vmWarmupMinMB = 800 }
            $tOvWithCfg = Resolve-AgyTestRamTarget -MinFreeMB 1 -RamDiskRoot $ramRoot
            Assert-Equal ([bool]$tOvWithCfg.VmWarmupEnabled) $false '-RamDiskRoot reads vmWarmupEnabled from config.json'
            Assert-Equal ([int]$tOvWithCfg.VmWarmupMinMB) 800 '-RamDiskRoot reads vmWarmupMinMB from config.json'

            [System.IO.File]::WriteAllText($cfgPath, '{"schemaVersion":1,"state":"unmounted"}', $utf8NoBom)
            $tOvNoBuild = Resolve-AgyTestRamTarget -MinFreeMB 1 -RamDiskRoot $ramRoot
            Assert-Equal ([bool]$tOvNoBuild.VmWarmupEnabled) $true 'Missing build object defaults VmWarmupEnabled to true'
            Assert-Equal ([int]$tOvNoBuild.VmWarmupMinMB) 256 'Missing build object defaults VmWarmupMinMB to 256'

            [System.IO.File]::Delete($cfgPath)
            $tOvMissing = Resolve-AgyTestRamTarget -MinFreeMB 1 -RamDiskRoot $ramRoot
            Assert-Equal ([bool]$tOvMissing.VmWarmupEnabled) $true 'Missing config.json defaults VmWarmupEnabled to true'
            Assert-Equal ([int]$tOvMissing.VmWarmupMinMB) 256 'Missing config.json defaults VmWarmupMinMB to 256'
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

    Register-TestCase 'TestRamScratch: -AdditionalRamTargetMB, -AdditionalRamMinMB, -SkipMemWarmup, low-vm-commit fallback, and WarmupShortfall' {
        $caseDir = Join-Path $tempRoot 'ram_warmup_gate'
        $substBack = Join-Path $caseDir 'subst_back'
        $crbData = Join-Path $caseDir 'crb_data'
        $origMockTemp = Join-Path $caseDir 'orig_temp'
        foreach ($d in @($substBack, $crbData, $origMockTemp)) {
            [void][System.IO.Directory]::CreateDirectory($d)
        }

        $envKeys = @(
            'CACHED_RAM_BUILD_DATA_DIR', 'TEMP', 'TMP',
            'AGY_TEST_FIXED_TEMP_DIR', 'CRB_TEST_FIXED_TEMP_DIR',
            'AGY_TEST_RAM_SCRATCH_ACTIVE', 'PYTHONDONTWRITEBYTECODE',
            'CI', 'GITHUB_ACTIONS'
        )
        $savedEnv = @{}
        foreach ($k in $envKeys) {
            $savedEnv[$k] = [System.Environment]::GetEnvironmentVariable($k, 'Process')
        }

        $origWarmupCmd = Get-Command 'Invoke-VmMemoryWarmup' -ErrorAction SilentlyContinue
        $origWarmupFn = if ($null -ne $origWarmupCmd -and $origWarmupCmd.CommandType -eq 'Function') { ${function:Invoke-VmMemoryWarmup} } else { $null }
        $drive = ''
        $activeHandle = $null
        try {
            $drive = New-MockSubstDrive -TargetDir $substBack
            $ramRoot = "${drive}:\gate_root"
            $locksDir = Join-Path $ramRoot 'tests\.locks'
            [void][System.IO.Directory]::CreateDirectory($locksDir)

            $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
            $cfgPath = Join-Path $crbData 'config.json'
            $writeGateCfg = {
                param([bool]$Enabled, [int]$MinMB)
                $json = (@{
                    schemaVersion = 1
                    state         = 'active'
                    pendingJob    = $null
                    volume        = @{ driveLetter = $drive }
                    build         = @{
                        rootSubfolder   = 'gate_root'
                        vmWarmupEnabled = $Enabled
                        vmWarmupMinMB   = $MinMB
                    }
                } | ConvertTo-Json -Depth 4)
                [System.IO.File]::WriteAllText($cfgPath, $json, $utf8NoBom)
            }

            $env:CACHED_RAM_BUILD_DATA_DIR = $crbData
            $env:TEMP = $origMockTemp
            $env:TMP = $origMockTemp
            Remove-Item Env:\AGY_TEST_RAM_SCRATCH_ACTIVE -ErrorAction SilentlyContinue
            Remove-Item Env:\AGY_TEST_FIXED_TEMP_DIR -ErrorAction SilentlyContinue
            Remove-Item Env:\CRB_TEST_FIXED_TEMP_DIR -ErrorAction SilentlyContinue
            Remove-Item Env:\CI -ErrorAction SilentlyContinue
            Remove-Item Env:\GITHUB_ACTIONS -ErrorAction SilentlyContinue

            $script:WarmupMockCalls = New-Object System.Collections.Generic.List[int]
            $script:WarmupMockFinalCommitMB = 2048L
            $script:WarmupMockReason = 'SufficientHeadroom'
            Set-Item -Path 'Function:\Invoke-VmMemoryWarmup' -Value {
                param(
                    [int]$TargetMB = 2048,
                    [switch]$Quiet
                )
                $null = $Quiet
                $script:WarmupMockCalls.Add($TargetMB)
                return [pscustomobject]@{
                    Triggered         = $true
                    Ramped            = $false
                    TargetMet         = ($script:WarmupMockFinalCommitMB -ge $TargetMB)
                    Reason            = $script:WarmupMockReason
                    HotAddedMB        = 0L
                    ElapsedSec        = 0.01
                    InitialFreeMB     = $script:WarmupMockFinalCommitMB
                    FinalFreeCommitMB = $script:WarmupMockFinalCommitMB
                    FinalTotalPhysMB  = 4096L
                    MaxMemMB          = 8192L
                    EmergencyReleases = 0
                }
            }

            & $writeGateCfg $true 512

            # 1. -SkipMemWarmup bypasses Invoke-VmMemoryWarmup completely
            $script:WarmupMockCalls.Clear()
            $activeHandle = Enter-TestRamScratch -ProjectName 'SkipWarmup' -MinFreeMB 1 -EstimatedRamDiskMB 128 -AdditionalRamTargetMB 512 -AdditionalRamMinMB 256 -SkipMemWarmup -Quiet
            Assert-True $activeHandle.Active '-SkipMemWarmup activates scratch'
            Assert-Equal $script:WarmupMockCalls.Count 0 '-SkipMemWarmup must not invoke Invoke-VmMemoryWarmup'
            Assert-Equal ([bool]$activeHandle.WarmupShortfall) $false 'WarmupShortfall is false when skipped'
            Assert-True ($null -eq $activeHandle.VmWarmup) 'VmWarmup is null when skipped'
            Exit-TestRamScratch -Handle $activeHandle -Quiet
            $activeHandle = $null

            # 2. vmWarmupEnabled=false in config.json bypasses Invoke-VmMemoryWarmup
            & $writeGateCfg $false 512
            $script:WarmupMockCalls.Clear()
            $activeHandle = Enter-TestRamScratch -ProjectName 'CfgDisabled' -MinFreeMB 1 -EstimatedRamDiskMB 128 -AdditionalRamTargetMB 512 -AdditionalRamMinMB 256 -Quiet
            Assert-True $activeHandle.Active 'vmWarmupEnabled=false activates scratch'
            Assert-Equal $script:WarmupMockCalls.Count 0 'vmWarmupEnabled=false must not invoke Invoke-VmMemoryWarmup'
            Exit-TestRamScratch -Handle $activeHandle -Quiet
            $activeHandle = $null

            # 3. Target met: minAccept = max(512, 128+256+256)=640, target = min(4096, max(256, max(640, 128+512+256)))=896
            & $writeGateCfg $true 512
            $script:WarmupMockCalls.Clear()
            $script:WarmupMockFinalCommitMB = 1024L
            $script:WarmupMockReason = 'SufficientHeadroom'
            $activeHandle = Enter-TestRamScratch -ProjectName 'TargetMet' -MinFreeMB 1 -EstimatedRamDiskMB 128 -AdditionalRamTargetMB 512 -AdditionalRamMinMB 256 -Quiet
            Assert-True $activeHandle.Active 'Scratch active when FinalFreeCommitMB >= TargetCommitMB'
            Assert-Equal $script:WarmupMockCalls.Count 1 'Invoke-VmMemoryWarmup called once'
            Assert-Equal $script:WarmupMockCalls[0] 896 'Invoke-VmMemoryWarmup received expected TargetCommitMB'
            Assert-Equal ([int]$activeHandle.MinAcceptMB) 640 'Handle reports MinAcceptMB=640'
            Assert-Equal ([int]$activeHandle.TargetCommitMB) 896 'Handle reports TargetCommitMB=896'
            Assert-Equal ([bool]$activeHandle.WarmupShortfall) $false 'WarmupShortfall false when FinalFreeCommitMB >= TargetCommitMB'
            Assert-True ($null -ne $activeHandle.VmWarmup) 'VmWarmup object attached to handle'
            Assert-True ($activeHandle.VmWarmupSeconds -ge 0.0) 'VmWarmupSeconds populated'
            Exit-TestRamScratch -Handle $activeHandle -Quiet
            $activeHandle = $null

            # 4. WarmupShortfall: MinAcceptMB <= FinalFreeCommitMB < TargetCommitMB
            $script:WarmupMockCalls.Clear()
            $script:WarmupMockFinalCommitMB = 700L
            $script:WarmupMockReason = 'AtVmCeiling'
            $activeHandle = Enter-TestRamScratch -ProjectName 'Shortfall' -MinFreeMB 1 -EstimatedRamDiskMB 128 -AdditionalRamTargetMB 512 -AdditionalRamMinMB 256 -Quiet
            Assert-True $activeHandle.Active 'Scratch remains active on WarmupShortfall above MinAcceptMB'
            Assert-Equal ([bool]$activeHandle.WarmupShortfall) $true 'WarmupShortfall true when FinalFreeCommitMB < TargetCommitMB'
            Assert-Equal ([int]$activeHandle.MinAcceptMB) 640 'WarmupShortfall MinAcceptMB'
            Assert-Equal ([int]$activeHandle.TargetCommitMB) 896 'WarmupShortfall TargetCommitMB'
            Exit-TestRamScratch -Handle $activeHandle -Quiet
            $activeHandle = $null

            # 5. low-vm-commit fallback (non-throwing): FinalFreeCommitMB < MinAcceptMB
            $script:WarmupMockCalls.Clear()
            $script:WarmupMockFinalCommitMB = 400L
            $script:WarmupMockReason = 'Stalled'
            $lowCommitHandle = Enter-TestRamScratch -ProjectName 'LowVmCommit' -MinFreeMB 1 -EstimatedRamDiskMB 128 -AdditionalRamTargetMB 512 -AdditionalRamMinMB 256 -Quiet
            Assert-True (-not $lowCommitHandle.Active) 'low-vm-commit falls back without throwing'
            Assert-Equal $lowCommitHandle.FallbackReason 'low-vm-commit' 'FallbackReason is low-vm-commit'
            Assert-Equal ([int]$lowCommitHandle.MinAcceptMB) 640 'low-vm-commit MinAcceptMB populated'
            Assert-Equal ([int]$lowCommitHandle.TargetCommitMB) 896 'low-vm-commit TargetCommitMB populated'
            Assert-True ($null -ne $lowCommitHandle.VmWarmup) 'low-vm-commit VmWarmup populated'
            Assert-Equal ([int64]$lowCommitHandle.VmWarmup.FinalFreeCommitMB) 400L 'low-vm-commit VmWarmup FinalFreeCommitMB preserved'
            Assert-Equal (@(Get-ChildItem -LiteralPath $locksDir -Filter '*.json')).Count 0 'low-vm-commit creates no lock file'
            Assert-Equal $env:TEMP $origMockTemp 'TEMP stays original on low-vm-commit fallback'

            # 6. AdditionalRamMinMB > AdditionalRamTargetMB is clamped to AdditionalRamTargetMB
            [System.IO.File]::Delete($cfgPath)
            $script:WarmupMockCalls.Clear()
            $script:WarmupMockFinalCommitMB = 600L
            $activeHandle = Enter-TestRamScratch -ProjectName 'ClampMinAdd' -MinFreeMB 1 -RamDiskRoot $ramRoot -EstimatedRamDiskMB 64 -AdditionalRamTargetMB 128 -AdditionalRamMinMB 512 -Quiet
            Assert-True $activeHandle.Active 'Clamped AdditionalRamMinMB scratch active'
            Assert-Equal $script:WarmupMockCalls[0] 448 'AdditionalRamMinMB clamped to AdditionalRamTargetMB (64+128+256=448)'
            Assert-Equal ([int]$activeHandle.MinAcceptMB) 448 'Clamped MinAcceptMB=448'
            Assert-Equal ([int]$activeHandle.TargetCommitMB) 448 'Clamped TargetCommitMB=448'
            Exit-TestRamScratch -Handle $activeHandle -Quiet
            $activeHandle = $null
        }
        finally {
            if ($null -ne $activeHandle -and $activeHandle.Active) {
                try { Exit-TestRamScratch -Handle $activeHandle -Quiet } catch {}
            }
            if ($null -ne $origWarmupFn) {
                Set-Item -Path 'Function:\Invoke-VmMemoryWarmup' -Value $origWarmupFn
            }
            else {
                Remove-Item -Path 'Function:\Invoke-VmMemoryWarmup' -ErrorAction SilentlyContinue
            }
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

    Register-TestCase 'TestRamScratch: New-Module local binding ignores pre-existing global:Invoke-VmMemoryWarmup' {
        $scratchModulePath = Join-Path $repoRoot 'ps\TestRamScratch.ps1'
        $psIso = [System.Management.Automation.PowerShell]::Create()
        try {
            $null = $psIso.AddScript({
                param([string]$ScratchPath)
                Set-StrictMode -Version Latest
                $ErrorActionPreference = 'Stop'

                function global:Invoke-VmMemoryWarmup { 'GLOBAL_MOCK' }
                try {
                    $beforeGlobal = & ${function:global:Invoke-VmMemoryWarmup}
                    $modProbe = New-Module -ReturnResult -ScriptBlock {
                        param([string]$PathToScratch)
                        . $PathToScratch
                        $hasLocal = Test-Path -LiteralPath 'Function:\local:Invoke-VmMemoryWarmup'
                        $res = Invoke-VmMemoryWarmup -TargetMB 64 -OverrideDynamicMemoryEnabled $false -Quiet
                        Export-ModuleMember -Function @()
                        return [pscustomobject]@{
                            HasLocal = [bool]$hasLocal
                            Reason   = [string]$res.Reason
                        }
                    } -ArgumentList $ScratchPath
                    $afterGlobal = & ${function:global:Invoke-VmMemoryWarmup}
                    return [pscustomobject]@{
                        BeforeGlobal = [string]$beforeGlobal
                        HasLocal     = [bool]$modProbe.HasLocal
                        Reason       = [string]$modProbe.Reason
                        AfterGlobal  = [string]$afterGlobal
                    }
                }
                finally {
                    Remove-Item -Path 'Function:\Invoke-VmMemoryWarmup' -ErrorAction SilentlyContinue
                }
            }).AddArgument($scratchModulePath)

            $probeOut = $psIso.Invoke() | Select-Object -First 1
            if ($psIso.HadErrors) {
                $errMsgs = @($psIso.Streams.Error | ForEach-Object { $_.ToString() }) -join '; '
                throw "Isolated New-Module probe failed: $errMsgs"
            }
            Assert-True ($null -ne $probeOut) 'Isolated New-Module probe returned result'
            Assert-Equal $probeOut.BeforeGlobal 'GLOBAL_MOCK' 'Global mock active before New-Module'
            Assert-True $probeOut.HasLocal 'Function:\local:Invoke-VmMemoryWarmup must be bound inside New-Module even when global mock exists'
            Assert-Equal $probeOut.Reason 'DynamicMemoryDisabled' 'Local Invoke-VmMemoryWarmup inside New-Module executes real implementation'
            Assert-Equal $probeOut.AfterGlobal 'GLOBAL_MOCK' 'Global mock remains intact outside module'
        }
        finally {
            $psIso.Dispose()
        }
    }

    Invoke-RegisteredTestCases -Salt 'Test-PluginCommonScratch'
}
finally {
    if (Test-Path -LiteralPath $tempRoot) {
        Remove-DirectoryReparseSafe -Path $tempRoot
    }
}

Complete-TestSuite -SuiteName 'Test-PluginCommonScratch.ps1'
