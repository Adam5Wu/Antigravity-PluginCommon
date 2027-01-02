#Requires -Version 5.1
<#
.SYNOPSIS
    Unit tests for ps/VmMemoryWarmup.ps1 (Dynamic Memory warmup, sibling surge, overshoot cap, and mutex recovery).
#>
[CmdletBinding(PositionalBinding = $false)]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repoRoot = Split-Path -Parent $PSScriptRoot
. (Join-Path $repoRoot 'ps\SafeDelete.ps1')
. (Join-Path $repoRoot 'ps\VmMemoryWarmup.ps1')
. (Join-Path $repoRoot 'test\TestAssertions.ps1')

Initialize-TestSuiteState

$tempRoot = Join-Path ([System.IO.Path]::GetTempPath()) ('pc_ps_warmup_' + [Guid]::NewGuid().ToString('N'))
[void][System.IO.Directory]::CreateDirectory($tempRoot)

try {
    Register-TestCase 'VmMemoryWarmup: structured non-throwing return for DynamicMemoryDisabled, SufficientHeadroom, MaxMemUnavailable, and AtVmCeiling' {
        $snap = Get-VmMemorySnapshot
        Assert-True ($snap.FreeCommitMB -gt 0) 'Get-VmMemorySnapshot FreeCommitMB > 0'
        Assert-True ($snap.FreePhysMB -gt 0) 'Get-VmMemorySnapshot FreePhysMB > 0'
        Assert-True ($snap.TotalPhysMB -gt 0) 'Get-VmMemorySnapshot TotalPhysMB > 0'
        Assert-Equal $snap.EffectiveFreeMB ([math]::Min($snap.FreeCommitMB, $snap.FreePhysMB)) 'EffectiveFreeMB is min(FreeCommitMB, FreePhysMB)'

        # 1. DynamicMemoryDisabled: never throws, populates FinalFreeCommitMB & FinalTotalPhysMB
        $disabledRes = Invoke-VmMemoryWarmup -TargetMB 2048 -OverrideDynamicMemoryEnabled $false -Quiet
        foreach ($prop in @('Triggered', 'Ramped', 'TargetMet', 'Reason', 'HotAddedMB', 'ElapsedSec', 'InitialFreeMB', 'FinalFreeCommitMB', 'FinalTotalPhysMB', 'MaxMemMB', 'EmergencyReleases')) {
            Assert-True ($null -ne $disabledRes.PSObject.Properties[$prop]) "Return object exposes '$prop'"
        }
        Assert-Equal ([bool]$disabledRes.Triggered) $false 'DynamicMemoryDisabled Triggered=false'
        Assert-Equal ([bool]$disabledRes.Ramped) $false 'DynamicMemoryDisabled Ramped=false'
        Assert-Equal $disabledRes.Reason 'DynamicMemoryDisabled' 'DynamicMemoryDisabled Reason'
        Assert-Equal ([int64]$disabledRes.HotAddedMB) 0L 'DynamicMemoryDisabled HotAddedMB=0'
        Assert-Equal ([int]$disabledRes.EmergencyReleases) 0 'DynamicMemoryDisabled EmergencyReleases=0'
        Assert-True ($disabledRes.InitialFreeMB -gt 0) 'DynamicMemoryDisabled InitialFreeMB populated'
        Assert-True ($disabledRes.FinalFreeCommitMB -gt 0) 'DynamicMemoryDisabled FinalFreeCommitMB populated'
        Assert-True ($disabledRes.FinalTotalPhysMB -gt 0) 'DynamicMemoryDisabled FinalTotalPhysMB populated'

        $origSnapFn = ${function:Get-VmMemorySnapshot}
        $origMaxMemFn = ${function:Resolve-VmMaxMemoryCeilingMB}
        try {
            $script:MockSnapshot = [pscustomobject]@{
                FreeCommitMB    = 8192L
                FreePhysMB      = 8192L
                TotalPhysMB     = 16384L
                EffectiveFreeMB = 8192L
            }
            Set-Item -Path 'Function:\Get-VmMemorySnapshot' -Value { return $script:MockSnapshot }

            # 2. SufficientHeadroom
            $headroomRes = Invoke-VmMemoryWarmup -TargetMB 2048 -OverrideDynamicMemoryEnabled $true -Quiet
            Assert-Equal ([bool]$headroomRes.Triggered) $false 'SufficientHeadroom Triggered=false'
            Assert-Equal ([bool]$headroomRes.Ramped) $false 'SufficientHeadroom Ramped=false'
            Assert-Equal ([bool]$headroomRes.TargetMet) $true 'SufficientHeadroom TargetMet=true'
            Assert-Equal $headroomRes.Reason 'SufficientHeadroom' 'SufficientHeadroom Reason'
            Assert-Equal ([int64]$headroomRes.FinalFreeCommitMB) 8192L 'SufficientHeadroom FinalFreeCommitMB'
            Assert-Equal ([int64]$headroomRes.FinalTotalPhysMB) 16384L 'SufficientHeadroom FinalTotalPhysMB'

            # 3. MaxMemUnavailable
            $script:MockSnapshot = [pscustomobject]@{
                FreeCommitMB    = 256L
                FreePhysMB      = 256L
                TotalPhysMB     = 4096L
                EffectiveFreeMB = 256L
            }
            Set-Item -Path 'Function:\Resolve-VmMaxMemoryCeilingMB' -Value {
                param([Nullable[int64]]$OverrideMaxMemMB = $null)
                $null = $OverrideMaxMemMB
                return $null
            }
            $noMaxRes = Invoke-VmMemoryWarmup -TargetMB 2048 -OverrideDynamicMemoryEnabled $true -Quiet
            Assert-Equal ([bool]$noMaxRes.Triggered) $true 'MaxMemUnavailable Triggered=true'
            Assert-Equal ([bool]$noMaxRes.Ramped) $false 'MaxMemUnavailable Ramped=false'
            Assert-Equal ([bool]$noMaxRes.TargetMet) $false 'MaxMemUnavailable TargetMet=false'
            Assert-Equal $noMaxRes.Reason 'MaxMemUnavailable' 'MaxMemUnavailable Reason'
            Assert-True ($null -eq $noMaxRes.MaxMemMB) 'MaxMemUnavailable MaxMemMB is null'
            Assert-Equal ([int64]$noMaxRes.FinalFreeCommitMB) 256L 'MaxMemUnavailable FinalFreeCommitMB'
            Assert-Equal ([int64]$noMaxRes.FinalTotalPhysMB) 4096L 'MaxMemUnavailable FinalTotalPhysMB'

            # 4. AtVmCeiling (TotalPhysMB >= MaxMemMB - 64)
            Set-Item -Path 'Function:\Resolve-VmMaxMemoryCeilingMB' -Value $origMaxMemFn
            $ceilExactRes = Invoke-VmMemoryWarmup -TargetMB 2048 -OverrideDynamicMemoryEnabled $true -OverrideMaxMemMB 4096 -Quiet
            Assert-Equal ([bool]$ceilExactRes.Triggered) $true 'AtVmCeiling Triggered=true'
            Assert-Equal ([bool]$ceilExactRes.Ramped) $false 'AtVmCeiling Ramped=false'
            Assert-Equal ([bool]$ceilExactRes.TargetMet) $false 'AtVmCeiling TargetMet=false'
            Assert-Equal $ceilExactRes.Reason 'AtVmCeiling' 'AtVmCeiling Reason at exact ceiling'
            Assert-Equal ([int64]$ceilExactRes.MaxMemMB) 4096L 'AtVmCeiling MaxMemMB=4096'

            $ceilMarginRes = Invoke-VmMemoryWarmup -TargetMB 2048 -OverrideDynamicMemoryEnabled $true -OverrideMaxMemMB 4160 -Quiet
            Assert-Equal $ceilMarginRes.Reason 'AtVmCeiling' 'AtVmCeiling Reason within 64 MiB margin'
        }
        finally {
            Set-Item -Path 'Function:\Get-VmMemorySnapshot' -Value $origSnapFn
            Set-Item -Path 'Function:\Resolve-VmMaxMemoryCeilingMB' -Value $origMaxMemFn
        }
    }

    Register-TestCase 'VmMemoryWarmup: scaled MaxTotalSec, mutexTimeoutMs > MaxTotalSec, and MutexTimeout handling' {
        $origSnapFn = ${function:Get-VmMemorySnapshot}
        $origMutexFn = ${function:Invoke-WithAgyVmWarmupMutex}
        $origRampFn = ${function:Invoke-VmMemoryRampLoop}
        try {
            Set-Item -Path 'Function:\Get-VmMemorySnapshot' -Value {
                return [pscustomobject]@{
                    FreeCommitMB    = 256L
                    FreePhysMB      = 256L
                    TotalPhysMB     = 4096L
                    EffectiveFreeMB = 256L
                }
            }

            $script:CapturedMutexTimeoutMs = -1
            $script:CapturedRampMaxTotalSec = -1.0
            Set-Item -Path 'Function:\Invoke-WithAgyVmWarmupMutex' -Value {
                param(
                    [string]$MutexName = 'Local\Antigravity-VmWarmup',
                    [int]$TimeoutMs = 30000,
                    [Parameter(Mandatory = $true)][scriptblock]$ScriptBlock
                )
                $null = $MutexName
                $script:CapturedMutexTimeoutMs = $TimeoutMs
                return (& $ScriptBlock)
            }
            Set-Item -Path 'Function:\Invoke-VmMemoryRampLoop' -Value {
                param(
                    [int]$TargetMB,
                    [int]$AllocFloorMB,
                    [int]$EmergencyReleaseFloorMB,
                    [int]$StepMB,
                    [int]$MaxInFlightMB,
                    [int]$PollMs,
                    [double]$StallTimeoutSec,
                    [double]$MaxTotalSec,
                    [int64]$MaxMemMB,
                    [switch]$Quiet
                )
                $null = $TargetMB, $AllocFloorMB, $EmergencyReleaseFloorMB, $StepMB, $MaxInFlightMB, $PollMs, $StallTimeoutSec, $MaxMemMB, $Quiet
                $script:CapturedRampMaxTotalSec = $MaxTotalSec
                return [pscustomobject]@{
                    Ramped            = $false
                    SkipRampReason    = 'WarmedBySibling'
                    RampStopReason    = $null
                    HotAddedMB        = 0L
                    ElapsedSec        = 0.0
                    FinalFreeCommitMB = 2048L
                    FinalTotalPhysMB  = 4096L
                    EmergencyReleases = 0
                }
            }

            foreach ($case in @(
                @{ TargetMB = 1024; ExplicitMax = 0.0; ExpectedMaxSec = 15.0; ExpectedTimeoutMs = 25000 },
                @{ TargetMB = 3000; ExplicitMax = 0.0; ExpectedMaxSec = 20.0; ExpectedTimeoutMs = 30000 },
                @{ TargetMB = 6000; ExplicitMax = 0.0; ExpectedMaxSec = 30.0; ExpectedTimeoutMs = 40000 },
                @{ TargetMB = 6000; ExplicitMax = 12.0; ExpectedMaxSec = 12.0; ExpectedTimeoutMs = 22000 }
            )) {
                $script:CapturedMutexTimeoutMs = -1
                $script:CapturedRampMaxTotalSec = -1.0
                $res = Invoke-VmMemoryWarmup -TargetMB $case.TargetMB -MaxTotalSec $case.ExplicitMax -OverrideDynamicMemoryEnabled $true -OverrideMaxMemMB 16384 -Quiet
                Assert-Equal $res.Reason 'WarmedBySibling' "Mocked ramp reason for TargetMB=$($case.TargetMB)"
                Assert-Equal $script:CapturedRampMaxTotalSec $case.ExpectedMaxSec "Scaled MaxTotalSec for TargetMB=$($case.TargetMB), Explicit=$($case.ExplicitMax)"
                Assert-Equal $script:CapturedMutexTimeoutMs $case.ExpectedTimeoutMs "Mutex TimeoutMs for TargetMB=$($case.TargetMB), Explicit=$($case.ExplicitMax)"
                Assert-True ($script:CapturedMutexTimeoutMs -gt ($script:CapturedRampMaxTotalSec * 1000)) 'Mutex TimeoutMs must exceed MaxTotalSec * 1000'
            }

            # MutexTimeout returns non-throwing structured object with Reason='MutexTimeout'
            Set-Item -Path 'Function:\Invoke-WithAgyVmWarmupMutex' -Value {
                param(
                    [string]$MutexName = 'Local\Antigravity-VmWarmup',
                    [int]$TimeoutMs = 30000,
                    [Parameter(Mandatory = $true)][scriptblock]$ScriptBlock
                )
                $null = $ScriptBlock
                throw "Timed out after $TimeoutMs ms waiting for mutex '$MutexName'."
            }
            $timeoutRes = Invoke-VmMemoryWarmup -TargetMB 2048 -OverrideDynamicMemoryEnabled $true -OverrideMaxMemMB 16384 -Quiet
            Assert-Equal ([bool]$timeoutRes.Triggered) $true 'MutexTimeout Triggered=true'
            Assert-Equal ([bool]$timeoutRes.Ramped) $false 'MutexTimeout Ramped=false'
            Assert-Equal ([bool]$timeoutRes.TargetMet) $false 'MutexTimeout TargetMet=false'
            Assert-Equal $timeoutRes.Reason 'MutexTimeout' 'MutexTimeout Reason'
            Assert-Equal ([int64]$timeoutRes.FinalFreeCommitMB) 256L 'MutexTimeout FinalFreeCommitMB populated'
            Assert-Equal ([int64]$timeoutRes.FinalTotalPhysMB) 4096L 'MutexTimeout FinalTotalPhysMB populated'
        }
        finally {
            Set-Item -Path 'Function:\Get-VmMemorySnapshot' -Value $origSnapFn
            Set-Item -Path 'Function:\Invoke-WithAgyVmWarmupMutex' -Value $origMutexFn
            Set-Item -Path 'Function:\Invoke-VmMemoryRampLoop' -Value $origRampFn
        }
    }

    Register-TestCase 'VmMemoryWarmup: Wait-VmSiblingMemorySurge continues into ramp loop when < TargetMB, and neededBytes overshoot cap' {
        Initialize-AgyVmMemoryType
        $liveMs = [AgyNativeMem]::GetMemStatus()
        $liveFreeCommitMB = [int64][math]::Floor($liveMs.ullAvailPageFile / 1MB)
        $liveFreePhysMB = [int64][math]::Floor($liveMs.ullAvailPhys / 1MB)
        $liveTotalPhysMB = [int64][math]::Floor($liveMs.ullTotalPhys / 1MB)
        $liveEffectiveMB = [math]::Min($liveFreeCommitMB, $liveFreePhysMB)

        # Direct no-surge smoke check on Wait-VmSiblingMemorySurge
        $noSurge = Wait-VmSiblingMemorySurge -TargetMB ([int]([math]::Min(65536, $liveFreeCommitMB + 1024))) -PollMs 50 -InitialStatus $liveMs
        Assert-Equal ([bool]$noSurge.Detected) $false 'Wait-VmSiblingMemorySurge returns Detected=false when commit is steady'
        Assert-True ($null -ne $noSurge.Status) 'Wait-VmSiblingMemorySurge returns Status'

        $origSurgeFn = ${function:Wait-VmSiblingMemorySurge}
        try {
            # 1. Sibling surge >= TargetMB -> SkipRampReason = 'WarmedBySibling'
            $targetForSibling = [int]([math]::Min(65536, $liveEffectiveMB + 512))
            $script:MockSurgeResult = [pscustomobject]@{
                Detected          = $true
                FinalFreeCommitMB = [int64]($targetForSibling + 128)
                FinalTotalPhysMB  = $liveTotalPhysMB
                Status            = $liveMs
            }
            Set-Item -Path 'Function:\Wait-VmSiblingMemorySurge' -Value {
                param([int]$TargetMB, [int]$PollMs, [object]$InitialStatus)
                $null = $TargetMB, $PollMs, $InitialStatus
                return $script:MockSurgeResult
            }

            $sibMetRes = Invoke-VmMemoryRampLoop `
                -TargetMB $targetForSibling `
                -AllocFloorMB 64 `
                -EmergencyReleaseFloorMB 64 `
                -StepMB 256 `
                -MaxInFlightMB 768 `
                -PollMs 50 `
                -StallTimeoutSec 0.5 `
                -MaxTotalSec 0.6 `
                -MaxMemMB ($liveTotalPhysMB + 2048) `
                -Quiet
            Assert-Equal ([bool]$sibMetRes.Ramped) $false 'WarmedBySibling sets Ramped=false'
            Assert-Equal $sibMetRes.SkipRampReason 'WarmedBySibling' 'WarmedBySibling when surge FinalFreeCommitMB >= TargetMB'

            # 2. Sibling surge < TargetMB -> MUST continue into ramp loop (Bug Fix #2)
            $script:MockSurgeResult = [pscustomobject]@{
                Detected          = $true
                FinalFreeCommitMB = [int64]([math]::Max(1, $targetForSibling - 256))
                FinalTotalPhysMB  = $liveTotalPhysMB
                Status            = $liveMs
            }
            $sibShortRes = Invoke-VmMemoryRampLoop `
                -TargetMB $targetForSibling `
                -AllocFloorMB 64 `
                -EmergencyReleaseFloorMB 64 `
                -StepMB 64 `
                -MaxInFlightMB 64 `
                -PollMs 50 `
                -StallTimeoutSec 0.5 `
                -MaxTotalSec 0.6 `
                -MaxMemMB ($liveTotalPhysMB + 2048) `
                -Quiet
            Assert-True ($sibShortRes.SkipRampReason -ne 'WarmedBySibling') 'Surge below TargetMB must continue into ramp loop rather than bailing out'
            Assert-True ($sibShortRes.RampStopReason -ne 'WarmedBySibling') 'Surge below TargetMB must not return RampStopReason=WarmedBySibling'

            # 3. neededBytes overshoot cap: StepMB=512 must cap VirtualAlloc to neededBytes (~96 MiB) (Bug Fix #3)
            if ($liveFreeCommitMB -ge 256) {
                $script:MockSurgeResult = [pscustomobject]@{
                    Detected          = $false
                    FinalFreeCommitMB = $liveFreeCommitMB
                    FinalTotalPhysMB  = $liveTotalPhysMB
                    Status            = $liveMs
                }
                $overshootTargetMB = [int]($liveFreeCommitMB + 96)
                $capRes = Invoke-VmMemoryRampLoop `
                    -TargetMB $overshootTargetMB `
                    -AllocFloorMB 64 `
                    -EmergencyReleaseFloorMB 64 `
                    -StepMB 512 `
                    -MaxInFlightMB 768 `
                    -PollMs 50 `
                    -StallTimeoutSec 0.5 `
                    -MaxTotalSec 0.6 `
                    -MaxMemMB ($liveTotalPhysMB + 2048) `
                    -Quiet
                Assert-True ($capRes.HotAddedMB -le 96) "neededBytes cap prevents 512 MiB step overshoot (HotAddedMB=$($capRes.HotAddedMB) <= 96)"
            }
        }
        finally {
            Set-Item -Path 'Function:\Wait-VmSiblingMemorySurge' -Value $origSurgeFn
        }
    }

    Register-TestCase 'VmMemoryWarmup: Invoke-WithAgyVmWarmupMutex release, AbandonedMutexException recovery, and timeout' {
        $isoMutex = 'Local\AgyTest-Warmup-' + [Guid]::NewGuid().ToString('N')

        # 1. Normal acquire & release allows immediate re-acquisition
        $v1 = Invoke-WithAgyVmWarmupMutex -MutexName $isoMutex -TimeoutMs 2000 -ScriptBlock { 'first' }
        $v2 = Invoke-WithAgyVmWarmupMutex -MutexName $isoMutex -TimeoutMs 2000 -ScriptBlock { 'second' }
        Assert-Equal $v1 'first' 'First mutex block returned'
        Assert-Equal $v2 'second' 'Second mutex block acquired cleanly after release'

        # 2. AbandonedMutexException recovery: child process acquires mutex and exits without releasing
        $psExe = Join-Path $PSHOME 'powershell.exe'
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $psExe
        $psi.Arguments = "-NoProfile -Command `"`$m = New-Object System.Threading.Mutex(`$false, '$isoMutex'); [void]`$m.WaitOne(5000); [System.Environment]::Exit(0)`""
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $abandonProc = [System.Diagnostics.Process]::Start($psi)
        try {
            Assert-True ($abandonProc.WaitForExit(10000)) 'Abandoner child process exited'
            Assert-Equal $abandonProc.ExitCode 0 'Abandoner child process exited 0'
        }
        finally {
            $abandonProc.Dispose()
        }

        $recoveredVal = Invoke-WithAgyVmWarmupMutex -MutexName $isoMutex -TimeoutMs 2000 -ScriptBlock { 'abandoned_ok' }
        Assert-Equal $recoveredVal 'abandoned_ok' 'Invoke-WithAgyVmWarmupMutex recovers cleanly from AbandonedMutexException'

        # 3. Timeout throws descriptive error (hold mutex in separate Runspace thread)
        $heldReady = New-Object System.Threading.ManualResetEventSlim($false)
        $heldRelease = New-Object System.Threading.ManualResetEventSlim($false)
        $psHolder = [System.Management.Automation.PowerShell]::Create()
        $null = $psHolder.AddScript({
            param($state)
            $m = New-Object System.Threading.Mutex($false, [string]$state.Name)
            $acquired = $false
            try {
                $acquired = $m.WaitOne(5000)
                $state.Ready.Set()
                [void]$state.Release.Wait(10000)
            }
            finally {
                if ($acquired) {
                    try { $m.ReleaseMutex() } catch {}
                }
                $m.Dispose()
            }
        }).AddArgument([pscustomobject]@{ Name = $isoMutex; Ready = $heldReady; Release = $heldRelease })
        $asyncHolder = $psHolder.BeginInvoke()
        try {
            Assert-True ($heldReady.Wait(5000)) 'Holder runspace acquired mutex'
            Assert-Throws -Body {
                Invoke-WithAgyVmWarmupMutex -MutexName $isoMutex -TimeoutMs 100 -ScriptBlock { 'unreachable' }
            } -ExpectedPattern 'Timed out after 100 ms waiting for mutex' -Message 'Mutex timeout throws expected message'
        }
        finally {
            $heldRelease.Set()
            try { $null = $psHolder.EndInvoke($asyncHolder) } catch {}
            $psHolder.Dispose()
            $heldReady.Dispose()
            $heldRelease.Dispose()
        }
    }

    Invoke-RegisteredTestCases -Salt 'Test-PluginCommonWarmup'
}
finally {
    if (Test-Path -LiteralPath $tempRoot) {
        Remove-DirectoryReparseSafe -Path $tempRoot
    }
}

Complete-TestSuite -SuiteName 'Test-PluginCommonWarmup.ps1'
