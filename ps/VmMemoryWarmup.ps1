#Requires -Version 5.1
<#
.SYNOPSIS
    Shared Hyper-V Dynamic Memory VM commit warm-up and Win32 memory status helpers.
#>

Set-StrictMode -Version Latest

function Initialize-AgyVmMemoryType {
    [CmdletBinding()]
    param()

    if (-not ([System.Management.Automation.PSTypeName]'AgyNativeMem').Type) {
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

public static class AgyNativeMem {
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Auto)]
    public struct MEMORYSTATUSEX {
        public uint dwLength;
        public uint dwMemoryLoad;
        public ulong ullTotalPhys;
        public ulong ullAvailPhys;
        public ulong ullTotalPageFile;
        public ulong ullAvailPageFile;
        public ulong ullTotalVirtual;
        public ulong ullAvailVirtual;
        public ulong ullAvailExtendedVirtual;
    }

    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    public static extern bool GlobalMemoryStatusEx(ref MEMORYSTATUSEX lpBuffer);

    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern IntPtr VirtualAlloc(IntPtr lpAddress, UIntPtr dwSize, uint flAllocationType, uint flProtect);

    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    public static extern bool VirtualFree(IntPtr lpAddress, UIntPtr dwSize, uint dwFreeType);

    public static MEMORYSTATUSEX GetMemStatus() {
        var ms = new MEMORYSTATUSEX();
        ms.dwLength = (uint)Marshal.SizeOf(typeof(MEMORYSTATUSEX));
        if (!GlobalMemoryStatusEx(ref ms)) {
            throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
        }
        return ms;
    }
}
'@
    }
}

function Invoke-WithAgyVmWarmupMutex {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [string]$MutexName = 'Local\Antigravity-VmWarmup',

        [Parameter(Mandatory = $false)]
        [int]$TimeoutMs = 30000,

        [Parameter(Mandatory = $true)]
        [scriptblock]$ScriptBlock
    )

    $mutex = $null
    $acquired = $false
    try {
        $mutex = New-Object System.Threading.Mutex($false, $MutexName)
        try {
            $acquired = $mutex.WaitOne($TimeoutMs)
        }
        catch [System.Threading.AbandonedMutexException] {
            $acquired = $true
        }

        if (-not $acquired) {
            throw "Timed out after $TimeoutMs ms waiting for mutex '$MutexName'."
        }

        return (& $ScriptBlock)
    }
    finally {
        if ($acquired -and ($null -ne $mutex)) {
            try {
                $mutex.ReleaseMutex()
            }
            catch {}
        }
        if ($null -ne $mutex) {
            try {
                $mutex.Dispose()
            }
            catch {}
        }
    }
}

function Get-VmDynamicMemoryEnabled {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [Nullable[bool]]$OverrideDynamicMemoryEnabled = $null
    )

    if ($null -ne $OverrideDynamicMemoryEnabled) {
        return [bool]$OverrideDynamicMemoryEnabled
    }
    try {
        $regVal = [Microsoft.Win32.Registry]::GetValue(
            'HKEY_LOCAL_MACHINE\SOFTWARE\Microsoft\Virtual Machine\Guest\Parameters',
            'VirtualMachineDynamicMemoryBalancingEnabled',
            $null
        )
        return ($null -ne $regVal -and ([int]$regVal -eq 1))
    }
    catch {
        return $false
    }
}

function Get-VmMemorySnapshot {
    [CmdletBinding()]
    param()

    Initialize-AgyVmMemoryType
    $ms = [AgyNativeMem]::GetMemStatus()
    [int64]$freeCommitMB = [int64][math]::Floor([double]$ms.ullAvailPageFile / 1MB)
    [int64]$freePhysMB = [int64][math]::Floor([double]$ms.ullAvailPhys / 1MB)
    [int64]$totalPhysMB = [int64][math]::Floor([double]$ms.ullTotalPhys / 1MB)
    return [pscustomobject]@{
        FreeCommitMB    = $freeCommitMB
        FreePhysMB      = $freePhysMB
        TotalPhysMB     = $totalPhysMB
        EffectiveFreeMB = [math]::Min($freeCommitMB, $freePhysMB)
    }
}

function Resolve-VmMaxMemoryCeilingMB {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [Nullable[int64]]$OverrideMaxMemMB = $null
    )

    if ($null -ne $OverrideMaxMemMB) {
        return $OverrideMaxMemMB
    }
    try {
        $hvCounter = Get-CimInstance -ClassName 'Win32_PerfRawData_Counters_HyperVDynamicMemoryIntegrationService' -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($null -ne $hvCounter -and $null -ne $hvCounter.PSObject.Properties['MaximumMemoryMbytes'] -and $null -ne $hvCounter.MaximumMemoryMbytes) {
            return ([Nullable[int64]][int64]$hvCounter.MaximumMemoryMbytes)
        }
    }
    catch {}
    return ([Nullable[int64]]$null)
}

function Wait-VmSiblingMemorySurge {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [int]$TargetMB,

        [Parameter(Mandatory = $true)]
        [int]$PollMs,

        [Parameter(Mandatory = $true)]
        [object]$InitialStatus
    )

    Initialize-AgyVmMemoryType
    $used1 = [int64]$InitialStatus.ullTotalPageFile - [int64]$InitialStatus.ullAvailPageFile
    Start-Sleep -Milliseconds 200
    $ms1 = [AgyNativeMem]::GetMemStatus()
    $used2 = [int64]$ms1.ullTotalPageFile - [int64]$ms1.ullAvailPageFile
    $finalFreeCommitMB = [int64][math]::Floor([double]$ms1.ullAvailPageFile / 1MB)
    $finalTotalPhysMB = [int64][math]::Floor([double]$ms1.ullTotalPhys / 1MB)

    if (($used2 - $used1) -lt (64L * 1MB)) {
        return [pscustomobject]@{
            Detected = $false
            Status   = $ms1
        }
    }

    $msW = $ms1
    $waitSw = [System.Diagnostics.Stopwatch]::StartNew()
    $windowStartMs = 0.0
    $windowStartUsed = $used2
    $quietWindows = 0

    while (($finalFreeCommitMB -lt $TargetMB) -and ($waitSw.Elapsed.TotalSeconds -lt 3.0)) {
        Start-Sleep -Milliseconds $PollMs
        $msW = [AgyNativeMem]::GetMemStatus()
        $finalFreeCommitMB = [int64][math]::Floor([double]$msW.ullAvailPageFile / 1MB)
        $finalTotalPhysMB = [int64][math]::Floor([double]$msW.ullTotalPhys / 1MB)
        if ($finalFreeCommitMB -ge $TargetMB) {
            break
        }
        $curUsed = [int64]$msW.ullTotalPageFile - [int64]$msW.ullAvailPageFile
        $elapsedInWindowMs = $waitSw.Elapsed.TotalMilliseconds - $windowStartMs
        if ($elapsedInWindowMs -ge 200.0) {
            if (($curUsed - $windowStartUsed) -lt (64L * 1MB)) {
                $quietWindows++
                if ($quietWindows -ge 2) {
                    break
                }
            }
            else {
                $quietWindows = 0
            }
            $windowStartUsed = $curUsed
            $windowStartMs = $waitSw.Elapsed.TotalMilliseconds
        }
    }

    return [pscustomobject]@{
        Detected          = $true
        FinalFreeCommitMB = $finalFreeCommitMB
        FinalTotalPhysMB  = $finalTotalPhysMB
        Status            = $msW
    }
}

function Invoke-VmMemoryRampLoop {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [int]$TargetMB,

        [Parameter(Mandatory = $true)]
        [int]$AllocFloorMB,

        [Parameter(Mandatory = $true)]
        [int]$EmergencyReleaseFloorMB,

        [Parameter(Mandatory = $true)]
        [int]$StepMB,

        [Parameter(Mandatory = $true)]
        [int]$MaxInFlightMB,

        [Parameter(Mandatory = $true)]
        [int]$PollMs,

        [Parameter(Mandatory = $true)]
        [double]$StallTimeoutSec,

        [Parameter(Mandatory = $true)]
        [double]$MaxTotalSec,

        [Parameter(Mandatory = $true)]
        [int64]$MaxMemMB,

        [Parameter(Mandatory = $false)]
        [switch]$Quiet
    )

    Initialize-AgyVmMemoryType
    $ms0 = [AgyNativeMem]::GetMemStatus()
    $reFreeCommitMB = [int64][math]::Floor([double]$ms0.ullAvailPageFile / 1MB)
    $reFreePhysMB = [int64][math]::Floor([double]$ms0.ullAvailPhys / 1MB)
    $finalTotalPhysMB = [int64][math]::Floor([double]$ms0.ullTotalPhys / 1MB)

    if ([math]::Min($reFreeCommitMB, $reFreePhysMB) -ge $TargetMB) {
        return [pscustomobject]@{
            Ramped            = $false
            SkipRampReason    = $null
            RampStopReason    = $null
            HotAddedMB        = [int64]0
            ElapsedSec        = 0.0
            FinalFreeCommitMB = $reFreeCommitMB
            FinalTotalPhysMB  = $finalTotalPhysMB
            EmergencyReleases = 0
        }
    }

    $surge = Wait-VmSiblingMemorySurge -TargetMB $TargetMB -PollMs $PollMs -InitialStatus $ms0
    if ($surge.Detected -and ($surge.FinalFreeCommitMB -ge $TargetMB)) {
        return [pscustomobject]@{
            Ramped            = $false
            SkipRampReason    = 'WarmedBySibling'
            RampStopReason    = $null
            HotAddedMB        = [int64]0
            ElapsedSec        = 0.0
            FinalFreeCommitMB = [int64]$surge.FinalFreeCommitMB
            FinalTotalPhysMB  = [int64]$surge.FinalTotalPhysMB
            EmergencyReleases = 0
        }
    }

    $ms1 = if ($null -ne $surge.PSObject.Properties['Status'] -and $null -ne $surge.Status) {
        $surge.Status
    }
    else {
        [AgyNativeMem]::GetMemStatus()
    }

    $initPhysBytes = [int64]$ms1.ullTotalPhys
    $initFreeMB = [int64][math]::Floor([double]$ms1.ullAvailPageFile / 1MB)
    $targetBytes = [int64]$TargetMB * 1MB
    $allocFloorBytes = [int64]$AllocFloorMB * 1MB
    $emergFloorBytes = [int64]$EmergencyReleaseFloorMB * 1MB
    $stepBytes = [int64]$StepMB * 1MB
    $maxInFlightBytes = [int64]$MaxInFlightMB * 1MB
    $ceilingBytes = ([int64]$MaxMemMB - 256L) * 1MB

    $chunks = New-Object 'System.Collections.Generic.List[object]'
    [int64]$heldBytes = 0
    $lastGrowthPhys = $initPhysBytes
    $lastGrowthSec = 0.0
    $rampStopReason = 'Warmed'
    $emergencyReleases = 0
    $sw = [System.Diagnostics.Stopwatch]::StartNew()

    try {
        while ($true) {
            $ms = [AgyNativeMem]::GetMemStatus()
            $freeCommit = [int64]$ms.ullAvailPageFile
            $totalPhys = [int64]$ms.ullTotalPhys
            $hotAdded = [math]::Max(0L, $totalPhys - $initPhysBytes)
            if (($totalPhys - $lastGrowthPhys) -ge (32L * 1MB)) {
                $lastGrowthPhys = $totalPhys
                $lastGrowthSec = $sw.Elapsed.TotalSeconds
            }

            if (($freeCommit + $heldBytes) -ge $targetBytes) {
                $rampStopReason = 'Warmed'
                break
            }
            if ($totalPhys -ge $ceilingBytes) {
                $rampStopReason = 'AtVmCeiling'
                break
            }
            if ($sw.Elapsed.TotalSeconds -ge $MaxTotalSec) {
                $rampStopReason = 'Timeout'
                break
            }
            if ((($heldBytes -gt $hotAdded) -or ($freeCommit -lt $allocFloorBytes)) -and (($sw.Elapsed.TotalSeconds - $lastGrowthSec) -ge $StallTimeoutSec)) {
                $rampStopReason = 'Stalled'
                break
            }

            if (($freeCommit -lt $emergFloorBytes) -and ($chunks.Count -gt 0)) {
                $lastChunk = $chunks[$chunks.Count - 1]
                [void][AgyNativeMem]::VirtualFree($lastChunk.Ptr, [UIntPtr]::Zero, 0x8000)
                $heldBytes -= $lastChunk.Size
                $chunks.RemoveAt($chunks.Count - 1)
                $emergencyReleases++
                $msAfterEmerg = [AgyNativeMem]::GetMemStatus()
                if (([int64]$msAfterEmerg.ullAvailPageFile -lt $emergFloorBytes) -and ($chunks.Count -eq 0)) {
                    $rampStopReason = 'EmergencyRelease'
                    break
                }
                Start-Sleep -Milliseconds $PollMs
                continue
            }

            $neededBytes = $targetBytes - ($freeCommit + $heldBytes)
            if (($neededBytes -gt 0) -and ($freeCommit -ge ($allocFloorBytes + 64L * 1MB)) -and (($heldBytes - $hotAdded) -lt $maxInFlightBytes)) {
                $allocSz = [math]::Min($stepBytes, [math]::Min(($freeCommit - $allocFloorBytes), $neededBytes))
                if ($allocSz -ge (64L * 1MB)) {
                    $ptr = [AgyNativeMem]::VirtualAlloc([IntPtr]::Zero, [UIntPtr]::new([uint64]$allocSz), 0x3000, 0x04)
                    if ($ptr -eq [IntPtr]::Zero) {
                        $rampStopReason = 'AllocFailed'
                        break
                    }
                    $chunks.Add([pscustomobject]@{ Ptr = $ptr; Size = $allocSz })
                    $heldBytes += $allocSz
                }
            }

            Start-Sleep -Milliseconds $PollMs
        }
    }
    finally {
        foreach ($c in $chunks) {
            [void][AgyNativeMem]::VirtualFree($c.Ptr, [UIntPtr]::Zero, 0x8000)
        }
        $chunks.Clear()
    }

    $sw.Stop()
    $msFinal = [AgyNativeMem]::GetMemStatus()
    $hotAddedMB = [int64][math]::Max(0, [math]::Round(([int64]$msFinal.ullTotalPhys - $initPhysBytes) / 1MB, 0))
    $finalFreeCommitMB = [int64][math]::Floor([double]$msFinal.ullAvailPageFile / 1MB)
    $finalTotalPhysMB = [int64][math]::Floor([double]$msFinal.ullTotalPhys / 1MB)

    if (-not $Quiet) {
        Write-Host ("[mem-warmup] +{0:N0} MiB hot-added in {1:N1}s (free commit: {2:N0} -> {3:N0} MiB)" -f $hotAddedMB, $sw.Elapsed.TotalSeconds, $initFreeMB, $finalFreeCommitMB) -ForegroundColor DarkCyan
    }

    return [pscustomobject]@{
        Ramped            = $true
        SkipRampReason    = $null
        RampStopReason    = $rampStopReason
        HotAddedMB        = $hotAddedMB
        ElapsedSec        = $sw.Elapsed.TotalSeconds
        FinalFreeCommitMB = $finalFreeCommitMB
        FinalTotalPhysMB  = $finalTotalPhysMB
        EmergencyReleases = $emergencyReleases
    }
}

function Invoke-VmMemoryWarmup {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [ValidateRange(1, 65536)]
        [int]$TargetMB = 2048,

        [Parameter(Mandatory = $false)]
        [ValidateRange(64, 16384)]
        [int]$AllocFloorMB = 384,

        [Parameter(Mandatory = $false)]
        [ValidateRange(64, 16384)]
        [int]$EmergencyReleaseFloorMB = 256,

        [Parameter(Mandatory = $false)]
        [ValidateRange(64, 4096)]
        [int]$StepMB = 256,

        [Parameter(Mandatory = $false)]
        [ValidateRange(64, 16384)]
        [int]$MaxInFlightMB = 768,

        [Parameter(Mandatory = $false)]
        [ValidateRange(25, 5000)]
        [int]$PollMs = 150,

        [Parameter(Mandatory = $false)]
        [ValidateRange(0.5, 60.0)]
        [double]$StallTimeoutSec = 5.0,

        [Parameter(Mandatory = $false)]
        [ValidateRange(0.0, 300.0)]
        [double]$MaxTotalSec = 0.0,

        [Parameter(Mandatory = $false)]
        [string]$MutexName = 'Local\Antigravity-VmWarmup',

        [Parameter(Mandatory = $false)]
        [switch]$Quiet,

        [Parameter(Mandatory = $false)]
        [Nullable[bool]]$OverrideDynamicMemoryEnabled = $null,

        [Parameter(Mandatory = $false)]
        [Nullable[int64]]$OverrideMaxMemMB = $null
    )

    Initialize-AgyVmMemoryType
    $snap = Get-VmMemorySnapshot
    [int64]$freeCommitMB = $snap.FreeCommitMB
    [int64]$totalPhysMB = $snap.TotalPhysMB

    if (-not [Environment]::Is64BitProcess) {
        if (-not $Quiet) {
            Write-Warning 'Skipping VM memory warm-up: current PowerShell process is 32-bit.'
        }
        return [pscustomobject]@{
            Triggered         = $false
            Ramped            = $false
            TargetMet         = ($freeCommitMB -ge $TargetMB)
            Reason            = 'Not64Bit'
            HotAddedMB        = [int64]0
            ElapsedSec        = 0.0
            InitialFreeMB     = $freeCommitMB
            FinalFreeCommitMB = $freeCommitMB
            FinalTotalPhysMB  = $totalPhysMB
            MaxMemMB          = [Nullable[int64]]$null
            EmergencyReleases = 0
        }
    }

    if (-not (Get-VmDynamicMemoryEnabled -OverrideDynamicMemoryEnabled $OverrideDynamicMemoryEnabled)) {
        return [pscustomobject]@{
            Triggered         = $false
            Ramped            = $false
            TargetMet         = ($freeCommitMB -ge $TargetMB)
            Reason            = 'DynamicMemoryDisabled'
            HotAddedMB        = [int64]0
            ElapsedSec        = 0.0
            InitialFreeMB     = $freeCommitMB
            FinalFreeCommitMB = $freeCommitMB
            FinalTotalPhysMB  = $totalPhysMB
            MaxMemMB          = [Nullable[int64]]$null
            EmergencyReleases = 0
        }
    }

    if ($snap.EffectiveFreeMB -ge $TargetMB) {
        return [pscustomobject]@{
            Triggered         = $false
            Ramped            = $false
            TargetMet         = ($freeCommitMB -ge $TargetMB)
            Reason            = 'SufficientHeadroom'
            HotAddedMB        = [int64]0
            ElapsedSec        = 0.0
            InitialFreeMB     = $freeCommitMB
            FinalFreeCommitMB = $freeCommitMB
            FinalTotalPhysMB  = $totalPhysMB
            MaxMemMB          = [Nullable[int64]]$null
            EmergencyReleases = 0
        }
    }

    $maxMemMB = Resolve-VmMaxMemoryCeilingMB -OverrideMaxMemMB $OverrideMaxMemMB
    $skipRampReason = $null
    if ($null -eq $maxMemMB -or $maxMemMB -le 0) {
        if (-not $Quiet) {
            Write-Warning 'Hyper-V Dynamic Memory MaximumMemoryMbytes counter unavailable; skipping VM memory warm-up ramp.'
        }
        $skipRampReason = 'MaxMemUnavailable'
    }
    elseif ($totalPhysMB -ge ($maxMemMB - 256)) {
        $skipRampReason = 'AtVmCeiling'
    }

    $effectiveMaxTotalSec = if ($MaxTotalSec -gt 0.0) {
        $MaxTotalSec
    }
    else {
        [math]::Min(30.0, [math]::Max(15.0, [math]::Ceiling($TargetMB / 150.0)))
    }
    $mutexTimeoutMs = ([int][math]::Ceiling($effectiveMaxTotalSec) + 10) * 1000

    [int64]$hotAddedMB = 0
    [int64]$finalFreeCommitMB = $freeCommitMB
    [int64]$finalTotalPhysMB = $totalPhysMB
    $emergencyReleases = 0
    $ramped = $false
    $elapsedSec = 0.0
    $rampStopReason = $null

    if ($null -eq $skipRampReason) {
        try {
            $loopRes = Invoke-WithAgyVmWarmupMutex -MutexName $MutexName -TimeoutMs $mutexTimeoutMs -ScriptBlock {
                return (Invoke-VmMemoryRampLoop `
                    -TargetMB $TargetMB `
                    -AllocFloorMB $AllocFloorMB `
                    -EmergencyReleaseFloorMB $EmergencyReleaseFloorMB `
                    -StepMB $StepMB `
                    -MaxInFlightMB $MaxInFlightMB `
                    -PollMs $PollMs `
                    -StallTimeoutSec $StallTimeoutSec `
                    -MaxTotalSec $effectiveMaxTotalSec `
                    -MaxMemMB ([int64]$maxMemMB) `
                    -Quiet:$Quiet)
            }
            $ramped = [bool]$loopRes.Ramped
            $skipRampReason = $loopRes.SkipRampReason
            $rampStopReason = $loopRes.RampStopReason
            $hotAddedMB = [int64]$loopRes.HotAddedMB
            $elapsedSec = [double]$loopRes.ElapsedSec
            $finalFreeCommitMB = [int64]$loopRes.FinalFreeCommitMB
            $finalTotalPhysMB = [int64]$loopRes.FinalTotalPhysMB
            $emergencyReleases = [int]$loopRes.EmergencyReleases
        }
        catch {
            if ($_.Exception.Message -notlike 'Timed out after * waiting for mutex *') {
                throw
            }
            if (-not $Quiet) {
                Write-Warning 'Timed out waiting for VM memory warm-up mutex; checking current free commit.'
            }
            $reSnap = Get-VmMemorySnapshot
            $finalFreeCommitMB = $reSnap.FreeCommitMB
            $finalTotalPhysMB = $reSnap.TotalPhysMB
            $skipRampReason = 'MutexTimeout'
        }
    }

    $reason = if ($skipRampReason) {
        $skipRampReason
    }
    elseif ($rampStopReason) {
        $rampStopReason
    }
    else {
        'WarmedBySibling'
    }

    return [pscustomobject]@{
        Triggered         = $true
        Ramped            = $ramped
        TargetMet         = ($finalFreeCommitMB -ge $TargetMB)
        Reason            = $reason
        HotAddedMB        = $hotAddedMB
        ElapsedSec        = [math]::Round($elapsedSec, 2)
        InitialFreeMB     = $freeCommitMB
        FinalFreeCommitMB = $finalFreeCommitMB
        FinalTotalPhysMB  = $finalTotalPhysMB
        MaxMemMB          = $maxMemMB
        EmergencyReleases = $emergencyReleases
    }
}
