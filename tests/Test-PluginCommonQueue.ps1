#Requires -Version 5.1
<#
.SYNOPSIS
    Unit tests for test/TestRunnerCore.ps1 cross-process queue, AbandonedMutex recovery,
    ResolveDrivePool post-queue hook, TestPerfBudget exclusion, MaxBrowserWorkers, and commit-gated dispatch.
#>
[CmdletBinding(PositionalBinding = $false)]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repoRoot = Split-Path -Parent $PSScriptRoot
. (Join-Path $repoRoot 'ps\SafeDelete.ps1')
. (Join-Path $repoRoot 'test\TestAssertions.ps1')
. (Join-Path $repoRoot 'test\TestPerfBudget.ps1')
. (Join-Path $repoRoot 'test\TestRunnerCore.ps1')

Initialize-TestSuiteState

$tempRoot = Join-Path ([System.IO.Path]::GetTempPath()) ('pc_ps_queue_' + [Guid]::NewGuid().ToString('N'))
[void][System.IO.Directory]::CreateDirectory($tempRoot)

try {
    Register-TestCase 'TestQueue: cross-process contention, [test-queue] wait log, ResolveDrivePool post-queue hook, and TestPerfBudget exclusion' {
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        $caseDir = Join-Path $tempRoot 'cross_proc_queue'
        [void][System.IO.Directory]::CreateDirectory($caseDir)

        $isoMutex = 'Local\AgyTest-Queue-' + [Guid]::NewGuid().ToString('N')
        $readyFile = Join-Path $caseDir 'holder_ready.txt'
        $holderDoneFile = Join-Path $caseDir 'holder_done.txt'
        $holderTimingFile = Join-Path $caseDir 'holder_timing.json'
        $waiterTimingFile = Join-Path $caseDir 'waiter_timing.json'
        $holderExe = Join-Path $caseDir 'QueueHolder.exe'

        Add-Type -OutputAssembly $holderExe -OutputType ConsoleApplication -TypeDefinition @'
using System;
using System.Diagnostics;
using System.IO;
using System.IO.MemoryMappedFiles;
using System.Text;
using System.Threading;

public static class QueueHolderProgram {
    public static int Main(string[] args) {
        string mutexName = args[0];
        string readyPath = args[1];
        string donePath = args[2];
        string timingPath = args[3];
        int holdMs = int.Parse(args[4]);
        int myPid = Process.GetCurrentProcess().Id;

        using (var m = new Mutex(false, mutexName)) {
            if (!m.WaitOne(5000)) { return 2; }
            try {
                using (var mmf = MemoryMappedFile.CreateOrOpen(mutexName + "-Info", 4096)) {
                    using (var acc = mmf.CreateViewAccessor(0, 4096, MemoryMappedFileAccess.ReadWrite)) {
                        string json = "{\"pid\":" + myPid + ",\"project\":\"HolderProj\",\"startedAtUtc\":\"" + DateTime.UtcNow.ToString("o") + "\"}";
                        byte[] bytes = Encoding.UTF8.GetBytes(json);
                        acc.Write(0, bytes.Length);
                        acc.WriteArray(4, bytes, 0, bytes.Length);
                    }
                    long st = DateTime.UtcNow.Ticks;
                    File.WriteAllText(readyPath, myPid.ToString());
                    Thread.Sleep(holdMs);
                    long et = DateTime.UtcNow.Ticks;
                    File.WriteAllText(donePath, "done");
                    File.WriteAllText(timingPath, "{\"StartTicks\":" + st + ",\"EndTicks\":" + et + ",\"Pid\":" + myPid + "}");
                    using (var acc = mmf.CreateViewAccessor(0, 4, MemoryMappedFileAccess.Write)) {
                        acc.Write(0, 0);
                    }
                }
            }
            finally {
                try { m.ReleaseMutex(); } catch { }
            }
        }
        return 0;
    }
}
'@

        $envKeys = @('AGY_TEST_QUEUE_HELD', 'CI', 'GITHUB_ACTIONS')
        $savedEnv = @{}
        foreach ($k in $envKeys) {
            $savedEnv[$k] = [System.Environment]::GetEnvironmentVariable($k, 'Process')
        }

        $holderProc = $null
        try {
            Remove-Item Env:\AGY_TEST_QUEUE_HELD -ErrorAction SilentlyContinue
            Remove-Item Env:\CI -ErrorAction SilentlyContinue
            Remove-Item Env:\GITHUB_ACTIONS -ErrorAction SilentlyContinue

            $psi = New-Object System.Diagnostics.ProcessStartInfo
            $psi.FileName = $holderExe
            $psi.Arguments = "`"$isoMutex`" `"$readyFile`" `"$holderDoneFile`" `"$holderTimingFile`" 1500"
            $psi.WorkingDirectory = $caseDir
            $psi.UseShellExecute = $false
            $psi.CreateNoWindow = $true
            $holderProc = [System.Diagnostics.Process]::Start($psi)

            $waitDeadline = [DateTime]::UtcNow.AddSeconds(10)
            while ((-not [System.IO.File]::Exists($readyFile)) -and ([DateTime]::UtcNow -lt $waitDeadline)) {
                if ($holderProc.HasExited) {
                    throw "QueueHolder exited prematurely ($($holderProc.ExitCode))."
                }
                Start-Sleep -Milliseconds 15
            }
            Assert-True ([System.IO.File]::Exists($readyFile)) 'Holder signalled ready inside mutex'
            Assert-True (-not $holderProc.HasExited) 'Holder still holds mutex when Waiter enters queue'

            $script:PoolHookSelectedCount = -1
            $script:PoolHookSawHolderDone = $false
            $script:PoolHookSawQueueHeld = $false

            $allWaiterOut = @(Invoke-AgyTestSuiteMatrix `
                -Suites @([pscustomobject]@{ Name = 'WaiterSuite'; Kind = 'custom'; FilePath = 'cmd.exe'; Arguments = @('/d', '/c', 'echo DRIVE=%CRB_TEST_DRIVE_POOL% & echo [PASS] waiter_suite'); DriveQuota = 1; Weight = 10; CiSafe = $true }) `
                -ProjectName 'WaiterProj' `
                -RepoRoot $caseDir `
                -TestQueueMutexName $isoMutex `
                -TestQueueTimeoutSec 30 `
                -TotalBudgetSeconds 1.0 `
                -ResolveDrivePool {
                    param($selected)
                    $script:PoolHookSelectedCount = @($selected).Count
                    $script:PoolHookSawHolderDone = [System.IO.File]::Exists($holderDoneFile)
                    $script:PoolHookSawQueueHeld = ($env:AGY_TEST_QUEUE_HELD -eq '1')
                    return @('Z', 'Y')
                } `
                -OnSuiteComplete {
                    param($suite, $row, $ctx)
                    $null = $suite, $row, $ctx
                    [System.IO.File]::WriteAllText($waiterTimingFile, ((@{ DoneTicks = [DateTime]::UtcNow.Ticks }) | ConvertTo-Json -Compress))
                } `
                -NoRamTemp `
                -SkipRamScratch `
                -SkipMemWarmup 6>&1)

            Assert-True ($holderProc.WaitForExit(10000)) 'Holder child exited within 10s'
            Assert-Equal $holderProc.ExitCode 0 'Holder child exit 0'

            $res = $allWaiterOut | Where-Object { -not ($_ -is [System.Management.Automation.InformationRecord]) } | Select-Object -Last 1
            $waiterOut = (@($allWaiterOut | Where-Object { $_ -is [System.Management.Automation.InformationRecord] } | ForEach-Object { $_.ToString() })) -join "`n"

            Assert-Equal $res.Summary.TotalPassed 1 'WaiterSuite passed'
            Assert-Equal $res.Summary.TotalFailed 0 'WaiterSuite zero failures'
            Assert-True ($waiterOut -match '\[test-queue\] Waiting for active test run: HolderProj \(PID \d+, elapsed \d+s\)\.\.\.') "Waiter logged holder project and PID: $waiterOut"
            Assert-True ($waiterOut -match '\[test-queue\] Acquired after [0-9.]+s') "Waiter logged queue acquisition duration: $waiterOut"

            $hTiming = ([System.IO.File]::ReadAllText($holderTimingFile, $utf8NoBom)) | ConvertFrom-Json
            $wTiming = ([System.IO.File]::ReadAllText($waiterTimingFile, $utf8NoBom)) | ConvertFrom-Json

            Assert-True ([int64]$wTiming.DoneTicks -ge [int64]$hTiming.EndTicks) 'Waiter suite ran strictly after Holder suite finished'
            Assert-True ($res.Results[0].Stdout -match 'DRIVE=([ZY])\b') "Waiter received leased drive from ResolveDrivePool (stdout=$($res.Results[0].Stdout))"
            Assert-Equal $script:PoolHookSelectedCount 1 'ResolveDrivePool received selectedSuites'
            Assert-True $script:PoolHookSawHolderDone 'ResolveDrivePool ran after Holder released queue'
            Assert-True $script:PoolHookSawQueueHeld 'ResolveDrivePool ran while AGY_TEST_QUEUE_HELD=1'
            Assert-True ([double]$res.QueueWaitSeconds -ge 0.8) "QueueWaitSeconds recorded wait ($($res.QueueWaitSeconds)s >= 0.8s)"
            Assert-True ([double]$res.Summary.TotalElapsedSeconds -lt 1.0) "TestPerfBudget TotalElapsedSeconds ($($res.Summary.TotalElapsedSeconds)s) excluded QueueWaitSeconds"
            Assert-Equal ([bool]$res.Summary.BudgetBreached) $false 'TotalBudgetSeconds=1.0 not breached by QueueWaitSeconds'

            $expectedJsonKeys = @(
                'totalElapsedSeconds', 'cumulativeElapsedSeconds', 'parallelWorkers',
                'parallelUtilization', 'minParallelUtilization', 'totalBudgetSeconds',
                'suiteBudgetSeconds', 'budgetBreached', 'totalPassed', 'totalFailed',
                'totalSkipped', 'orderMode', 'orderSeed', 'suites'
            )
            Assert-Equal (@($res.Summary.JsonPayload.Keys) -join ',') ($expectedJsonKeys -join ',') 'TestPerfBudget JsonPayload preserves exact 14 canonical keys'
        }
        finally {
            if ($null -ne $holderProc) {
                try { if (-not $holderProc.HasExited) { $holderProc.Kill() } } catch {}
                try { $holderProc.Dispose() } catch {}
            }
            foreach ($k in $envKeys) {
                if ($null -eq $savedEnv[$k]) {
                    [System.Environment]::SetEnvironmentVariable($k, $null, 'Process')
                }
                else {
                    [System.Environment]::SetEnvironmentVariable($k, $savedEnv[$k], 'Process')
                }
            }
        }
    }

    Register-TestCase 'TestQueue: VmWarmupSeconds excluded from TestPerfBudget and low-vm-commit degrades to sequential' {
        $caseDir = Join-Path $tempRoot 'warmup_budget_excl'
        [void][System.IO.Directory]::CreateDirectory($caseDir)

        $origEnterCmd = Get-Command 'Enter-TestRamScratch' -ErrorAction SilentlyContinue
        $origExitCmd = Get-Command 'Exit-TestRamScratch' -ErrorAction SilentlyContinue
        $origEnterFn = if ($null -ne $origEnterCmd -and $origEnterCmd.CommandType -eq 'Function') { ${function:Enter-TestRamScratch} } else { $null }
        $origExitFn = if ($null -ne $origExitCmd -and $origExitCmd.CommandType -eq 'Function') { ${function:Exit-TestRamScratch} } else { $null }
        try {
            Set-Item -Path 'Function:\Enter-TestRamScratch' -Value {
                param(
                    [string]$ProjectName = '',
                    [int]$MinFreeMB = 0,
                    [switch]$NoRamTemp,
                    [switch]$CiOnly,
                    [string]$RamDiskRoot = '',
                    [switch]$Quiet,
                    [int]$EstimatedRamDiskMB = 64,
                    [int]$AdditionalRamTargetMB = 128,
                    [int]$AdditionalRamMinMB = 128,
                    [switch]$SkipMemWarmup
                )
                $null = $ProjectName, $MinFreeMB, $NoRamTemp, $CiOnly, $RamDiskRoot, $Quiet, $EstimatedRamDiskMB, $AdditionalRamTargetMB, $AdditionalRamMinMB, $SkipMemWarmup
                Start-Sleep -Milliseconds 1500
                return [pscustomobject]@{
                    Active          = $false
                    Reentrant       = $false
                    FallbackReason  = 'low-vm-commit'
                    VmWarmupSeconds = 1.5
                    VmWarmup        = [pscustomobject]@{ FinalFreeCommitMB = 512L }
                }
            }
            Set-Item -Path 'Function:\Exit-TestRamScratch' -Value {
                param(
                    [object]$Handle = $null,
                    [switch]$Quiet,
                    [switch]$Failed,
                    [Nullable[int]]$ExitCode = $null,
                    [switch]$AlwaysClean,
                    [int]$RetainSeconds = 600
                )
                $null = $Handle, $Quiet, $Failed, $ExitCode, $AlwaysClean, $RetainSeconds
            }

            $out = Invoke-AgyTestSuiteMatrix `
                -Suites @(
                    [pscustomobject]@{ Name = 'Fast1'; Kind = 'custom'; FilePath = 'cmd.exe'; Arguments = @('/d', '/c', 'echo [PASS] fast1'); Weight = 20; CiSafe = $true },
                    [pscustomobject]@{ Name = 'Fast2'; Kind = 'custom'; FilePath = 'cmd.exe'; Arguments = @('/d', '/c', 'echo [PASS] fast2'); Weight = 10; CiSafe = $true }
                ) `
                -ProjectName 'WarmupBudgetExcl' `
                -RepoRoot $caseDir `
                -MaxWorkers 4 `
                -TotalBudgetSeconds 1.0 `
                -NoTestQueue `
                -QuietPass 3>$null

            Assert-Equal $out.Summary.TotalPassed 2 'Both fast suites passed'
            Assert-Equal ([double]$out.VmWarmupSeconds) 1.5 'VmWarmupSeconds exposed on runner result'
            Assert-Equal ([int]$out.Summary.ParallelWorkers) 1 'low-vm-commit (< 768 MiB) degrades ParallelWorkers to 1'
            Assert-True ($out.Summary.TotalElapsedSeconds -lt 1.0) "TotalElapsedSeconds ($($out.Summary.TotalElapsedSeconds)s) excludes 1.5s VmWarmupSeconds"
            Assert-Equal ([bool]$out.Summary.BudgetBreached) $false 'TotalBudgetSeconds=1.0 not breached by 1.5s VmWarmupSeconds'
        }
        finally {
            if ($null -ne $origEnterFn) {
                Set-Item -Path 'Function:\Enter-TestRamScratch' -Value $origEnterFn
            }
            else {
                Remove-Item -Path 'Function:\Enter-TestRamScratch' -ErrorAction SilentlyContinue
            }
            if ($null -ne $origExitFn) {
                Set-Item -Path 'Function:\Exit-TestRamScratch' -Value $origExitFn
            }
            else {
                Remove-Item -Path 'Function:\Exit-TestRamScratch' -ErrorAction SilentlyContinue
            }
        }
    }

    Register-TestCase 'TestQueue: AbandonedMutexException recovery and AGY_TEST_QUEUE_HELD=1 / -NoTestQueue / -CiOnly re-entrancy' {
        $caseDir = Join-Path $tempRoot 'abandon_and_reentry'
        [void][System.IO.Directory]::CreateDirectory($caseDir)

        $isoMutex = 'Local\AgyTest-Abandon-' + [Guid]::NewGuid().ToString('N')
        $abandonExe = Join-Path $caseDir 'AbandonMutex.exe'
        Add-Type -OutputAssembly $abandonExe -OutputType ConsoleApplication -TypeDefinition @'
using System;
using System.IO.MemoryMappedFiles;
using System.Text;
using System.Threading;

public static class AbandonMutexProgram {
    public static int Main(string[] args) {
        string mutexName = args[0];
        var m = new Mutex(false, mutexName);
        if (!m.WaitOne(5000)) { return 2; }
        using (var mmf = MemoryMappedFile.CreateOrOpen(mutexName + "-Info", 4096))
        using (var acc = mmf.CreateViewAccessor(0, 4096)) {
            byte[] bytes = Encoding.UTF8.GetBytes("{\"pid\":999999,\"project\":\"CrashedProj\"}");
            acc.Write(0, bytes.Length);
            acc.WriteArray(4, bytes, 0, bytes.Length);
        }
        return 0;
    }
}
'@
        $smokeSuiteObj = [pscustomobject]@{ Name = 'Smoke'; Kind = 'custom'; FilePath = 'cmd.exe'; Arguments = @('/d', '/c', 'echo [PASS] smoke'); Weight = 10; CiSafe = $true }

        $envKeys = @('AGY_TEST_QUEUE_HELD', 'CI', 'GITHUB_ACTIONS')
        $savedEnv = @{}
        foreach ($k in $envKeys) {
            $savedEnv[$k] = [System.Environment]::GetEnvironmentVariable($k, 'Process')
        }
        try {
            Remove-Item Env:\AGY_TEST_QUEUE_HELD -ErrorAction SilentlyContinue
            Remove-Item Env:\CI -ErrorAction SilentlyContinue
            Remove-Item Env:\GITHUB_ACTIONS -ErrorAction SilentlyContinue

            # 1. AbandonedMutexException recovery after crashed holder process
            $psiAb = New-Object System.Diagnostics.ProcessStartInfo
            $psiAb.FileName = $abandonExe
            $psiAb.Arguments = "`"$isoMutex`""
            $psiAb.WorkingDirectory = $caseDir
            $psiAb.UseShellExecute = $false
            $psiAb.CreateNoWindow = $true
            $abandonChild = [System.Diagnostics.Process]::Start($psiAb)
            try {
                Assert-True ($abandonChild.WaitForExit(10000)) 'Abandoner child exited'
                Assert-Equal $abandonChild.ExitCode 0 'Abandoner child exit 0'
            }
            finally {
                $abandonChild.Dispose()
            }

            $recOut = Invoke-AgyTestSuiteMatrix `
                -Suites @($smokeSuiteObj) `
                -ProjectName 'RecoverProj' `
                -RepoRoot $caseDir `
                -TestQueueMutexName $isoMutex `
                -TestQueueTimeoutSec 10 `
                -NoRamTemp `
                -SkipRamScratch `
                -SkipMemWarmup `
                -QuietPass
            Assert-Equal $recOut.Summary.TotalPassed 1 'Recovered from AbandonedMutexException and ran suite'
            Assert-Equal $recOut.Summary.TotalFailed 0 'Zero failures after AbandonedMutexException recovery'
            Assert-True ($null -eq [System.Environment]::GetEnvironmentVariable('AGY_TEST_QUEUE_HELD', 'Process')) 'AGY_TEST_QUEUE_HELD restored to unset'

            # 2. AGY_TEST_QUEUE_HELD=1, -NoTestQueue, and -CiOnly skip queue without deadlock even when mutex is held
            $heldReady = New-Object System.Threading.ManualResetEventSlim($false)
            $heldRelease = New-Object System.Threading.ManualResetEventSlim($false)
            $psHolder = [System.Management.Automation.PowerShell]::Create()
            $null = $psHolder.AddScript({
                param($st)
                $m = New-Object System.Threading.Mutex($false, [string]$st.Name)
                $acq = $false
                try {
                    $acq = $m.WaitOne(5000)
                    $st.Ready.Set()
                    [void]$st.Release.Wait(15000)
                }
                finally {
                    if ($acq) { try { $m.ReleaseMutex() } catch {} }
                    $m.Dispose()
                }
            }).AddArgument([pscustomobject]@{ Name = $isoMutex; Ready = $heldReady; Release = $heldRelease })
            $asyncHolder = $psHolder.BeginInvoke()
            try {
                Assert-True ($heldReady.Wait(5000)) 'Background runspace holds test queue mutex'

                $env:AGY_TEST_QUEUE_HELD = '1'
                $reOut = Invoke-AgyTestSuiteMatrix `
                    -Suites @($smokeSuiteObj) `
                    -ProjectName 'ReentrantProj' `
                    -RepoRoot $caseDir `
                    -TestQueueMutexName $isoMutex `
                    -TestQueueTimeoutSec 1 `
                    -NoRamTemp -SkipRamScratch -SkipMemWarmup -QuietPass
                Assert-Equal $reOut.Summary.TotalPassed 1 'AGY_TEST_QUEUE_HELD=1 completes without deadlock'
                Assert-Equal ([double]$reOut.QueueWaitSeconds) 0.0 'AGY_TEST_QUEUE_HELD=1 has 0s queue wait'
                Assert-Equal ([System.Environment]::GetEnvironmentVariable('AGY_TEST_QUEUE_HELD', 'Process')) '1' 'Existing AGY_TEST_QUEUE_HELD=1 preserved'

                Remove-Item Env:\AGY_TEST_QUEUE_HELD -ErrorAction SilentlyContinue
                $noQOut = Invoke-AgyTestSuiteMatrix `
                    -Suites @($smokeSuiteObj) `
                    -ProjectName 'NoQueueProj' `
                    -RepoRoot $caseDir `
                    -TestQueueMutexName $isoMutex `
                    -TestQueueTimeoutSec 1 `
                    -NoTestQueue `
                    -NoRamTemp -SkipRamScratch -SkipMemWarmup -QuietPass
                Assert-Equal $noQOut.Summary.TotalPassed 1 '-NoTestQueue bypasses held mutex without deadlock'

                $ciOut = Invoke-AgyTestSuiteMatrix `
                    -Suites @($smokeSuiteObj) `
                    -ProjectName 'CiOnlyProj' `
                    -RepoRoot $caseDir `
                    -TestQueueMutexName $isoMutex `
                    -TestQueueTimeoutSec 1 `
                    -CiOnly `
                    -NoRamTemp -SkipRamScratch -SkipMemWarmup -QuietPass
                Assert-Equal $ciOut.Summary.TotalPassed 1 '-CiOnly bypasses held mutex without deadlock'
            }
            finally {
                $heldRelease.Set()
                try { $null = $psHolder.EndInvoke($asyncHolder) } catch {}
                $psHolder.Dispose()
                $heldReady.Dispose()
                $heldRelease.Dispose()
            }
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
        }
    }

    Register-TestCase 'TestQueue: MaxBrowserWorkers concurrency cap and Dynamic Memory commit-gated dispatch' {
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        $caseDir = Join-Path $tempRoot 'browser_and_commit_gate'
        $browserDir = Join-Path $caseDir 'browser_cap'
        $commitDir = Join-Path $caseDir 'commit_gate'
        $lowDir = Join-Path $caseDir 'low_commit'
        foreach ($d in @($browserDir, $commitDir, $lowDir)) {
            [void][System.IO.Directory]::CreateDirectory($d)
        }

        $sleepExe = Join-Path $caseDir 'SleepTick.exe'
        Add-Type -OutputAssembly $sleepExe -OutputType ConsoleApplication -TypeDefinition @'
using System;
using System.IO;
using System.Threading;

public static class SleepTickProgram {
    public static int Main(string[] args) {
        int ms = int.Parse(args[0]);
        string outPath = args[1];
        string label = args[2];
        long st = DateTime.UtcNow.Ticks;
        Thread.Sleep(ms);
        long et = DateTime.UtcNow.Ticks;
        File.WriteAllText(outPath, "{\"StartTicks\":" + st + ",\"EndTicks\":" + et + "}");
        Console.WriteLine("[PASS] " + label);
        return 0;
    }
}
'@

        $newTimedSuite = {
            param([string]$OutDir, [string]$SuiteName, [int]$SleepMs, [bool]$RequiresBrowser, [int]$Weight)
            $timingPath = Join-Path $OutDir ($SuiteName + '_timing.json')
            return [pscustomobject]@{
                Name            = $SuiteName
                Kind            = 'custom'
                FilePath        = $sleepExe
                Arguments       = @([string]$SleepMs, $timingPath, $SuiteName)
                RequiresBrowser = $RequiresBrowser
                Weight          = $Weight
                CiSafe          = $true
            }
        }

        $origDynCmd = Get-Command 'Get-VmDynamicMemoryEnabled' -ErrorAction SilentlyContinue
        $origSnapCmd = Get-Command 'Get-VmMemorySnapshot' -ErrorAction SilentlyContinue
        $origWarmCmd = Get-Command 'Invoke-VmMemoryWarmup' -ErrorAction SilentlyContinue
        $origDynFn = if ($null -ne $origDynCmd -and $origDynCmd.CommandType -eq 'Function') { ${function:Get-VmDynamicMemoryEnabled} } else { $null }
        $origSnapFn = if ($null -ne $origSnapCmd -and $origSnapCmd.CommandType -eq 'Function') { ${function:Get-VmMemorySnapshot} } else { $null }
        $origWarmFn = if ($null -ne $origWarmCmd -and $origWarmCmd.CommandType -eq 'Function') { ${function:Invoke-VmMemoryWarmup} } else { $null }
        $savedBrowser = [System.Environment]::GetEnvironmentVariable('ANTIGRAVITY_TEST_BROWSER', 'Process')

        try {
            $env:ANTIGRAVITY_TEST_BROWSER = 'mock-browser'

            # 1. MaxBrowserWorkers=1 prevents overlap between two RequiresBrowser=true suites
            Set-Item -Path 'Function:\Get-VmDynamicMemoryEnabled' -Value { return $false }

            $bOut = Invoke-AgyTestSuiteMatrix `
                -Suites @(
                    (& $newTimedSuite $browserDir 'B1' 350 $true 30),
                    (& $newTimedSuite $browserDir 'B2' 350 $true 20),
                    (& $newTimedSuite $browserDir 'N1' 150 $false 10)
                ) `
                -ProjectName 'BrowserCap1' `
                -RepoRoot $browserDir `
                -MaxWorkers 3 `
                -MaxBrowserWorkers 1 `
                -NoTestQueue -NoRamTemp -SkipRamScratch -QuietPass

            Assert-Equal $bOut.Summary.TotalPassed 3 'BrowserCap1 all 3 suites pass'
            $tB1 = ([System.IO.File]::ReadAllText((Join-Path $browserDir 'B1_timing.json'), $utf8NoBom)) | ConvertFrom-Json
            $tB2 = ([System.IO.File]::ReadAllText((Join-Path $browserDir 'B2_timing.json'), $utf8NoBom)) | ConvertFrom-Json
            $bNoOverlap = ([int64]$tB1.EndTicks -le [int64]$tB2.StartTicks) -or ([int64]$tB2.EndTicks -le [int64]$tB1.StartTicks)
            Assert-True $bNoOverlap 'MaxBrowserWorkers=1 serializes RequiresBrowser suites without overlap'

            # 2. DynamicMemory=true with FreeCommitMB=600: allows non-browser (>= 512) while holding browser (< 768) until idle
            Set-Item -Path 'Function:\Get-VmDynamicMemoryEnabled' -Value { return $true }
            Set-Item -Path 'Function:\Get-VmMemorySnapshot' -Value {
                return [pscustomobject]@{ FreeCommitMB = 600L; FreePhysMB = 600L; TotalPhysMB = 4096L; EffectiveFreeMB = 600L }
            }

            $cOut = Invoke-AgyTestSuiteMatrix `
                -Suites @(
                    (& $newTimedSuite $commitDir 'Anchor' 700 $false 100),
                    (& $newTimedSuite $commitDir 'BrowserGated' 100 $true 50),
                    (& $newTimedSuite $commitDir 'NonBrowserAllowed' 100 $false 40)
                ) `
                -ProjectName 'CommitGate600' `
                -RepoRoot $commitDir `
                -MaxWorkers 2 `
                -MaxBrowserWorkers 2 `
                -NoTestQueue -NoRamTemp -SkipRamScratch -QuietPass

            Assert-Equal $cOut.Summary.TotalPassed 3 'CommitGate600 all 3 suites pass'
            $tAnc = ([System.IO.File]::ReadAllText((Join-Path $commitDir 'Anchor_timing.json'), $utf8NoBom)) | ConvertFrom-Json
            $tBg = ([System.IO.File]::ReadAllText((Join-Path $commitDir 'BrowserGated_timing.json'), $utf8NoBom)) | ConvertFrom-Json
            $tNb = ([System.IO.File]::ReadAllText((Join-Path $commitDir 'NonBrowserAllowed_timing.json'), $utf8NoBom)) | ConvertFrom-Json
            Assert-True ([int64]$tNb.StartTicks -lt [int64]$tAnc.EndTicks) 'NonBrowserAllowed (>= 512 MiB) ran concurrently with Anchor'
            Assert-True ([int64]$tBg.StartTicks -ge [int64]$tAnc.EndTicks) 'BrowserGated (< 768 MiB) waited until runningWorkers drained'

            # 3. FreeCommitMB=400 (< 512): gates concurrent launches and runs progress-guarantee warmup when idle
            $script:IdleWarmupCalls = 0
            Set-Item -Path 'Function:\Get-VmMemorySnapshot' -Value {
                return [pscustomobject]@{ FreeCommitMB = 400L; FreePhysMB = 400L; TotalPhysMB = 4096L; EffectiveFreeMB = 400L }
            }
            Set-Item -Path 'Function:\Invoke-VmMemoryWarmup' -Value {
                param([int]$TargetMB = 2048, [switch]$Quiet)
                $null = $TargetMB, $Quiet
                $script:IdleWarmupCalls++
                return [pscustomobject]@{
                    Triggered = $true; Ramped = $false; TargetMet = $false; Reason = 'Stalled'
                    HotAddedMB = 0L; ElapsedSec = 0.01; InitialFreeMB = 400L
                    FinalFreeCommitMB = 400L; FinalTotalPhysMB = 4096L; MaxMemMB = 4096L; EmergencyReleases = 0
                }
            }

            $lOut = Invoke-AgyTestSuiteMatrix `
                -Suites @(
                    (& $newTimedSuite $lowDir 'L1' 250 $false 20),
                    (& $newTimedSuite $lowDir 'L2' 150 $false 10)
                ) `
                -ProjectName 'CommitGate400' `
                -RepoRoot $lowDir `
                -MaxWorkers 2 `
                -NoTestQueue -NoRamTemp -SkipRamScratch -QuietPass

            Assert-Equal $lOut.Summary.TotalPassed 2 'CommitGate400 all 2 suites pass'
            $tL1 = ([System.IO.File]::ReadAllText((Join-Path $lowDir 'L1_timing.json'), $utf8NoBom)) | ConvertFrom-Json
            $tL2 = ([System.IO.File]::ReadAllText((Join-Path $lowDir 'L2_timing.json'), $utf8NoBom)) | ConvertFrom-Json
            $lNoOverlap = ([int64]$tL1.EndTicks -le [int64]$tL2.StartTicks) -or ([int64]$tL2.EndTicks -le [int64]$tL1.StartTicks)
            Assert-True $lNoOverlap 'FreeCommitMB=400 (< 512) sequentializes concurrent launches'
            Assert-True ($script:IdleWarmupCalls -ge 1) 'Progress-guarantee Invoke-VmMemoryWarmup ran when idle under 512 MiB'
        }
        finally {
            [System.Environment]::SetEnvironmentVariable('ANTIGRAVITY_TEST_BROWSER', $savedBrowser, 'Process')
            if ($null -ne $origDynFn) { Set-Item -Path 'Function:\Get-VmDynamicMemoryEnabled' -Value $origDynFn }
            else { Remove-Item -Path 'Function:\Get-VmDynamicMemoryEnabled' -ErrorAction SilentlyContinue }
            if ($null -ne $origSnapFn) { Set-Item -Path 'Function:\Get-VmMemorySnapshot' -Value $origSnapFn }
            else { Remove-Item -Path 'Function:\Get-VmMemorySnapshot' -ErrorAction SilentlyContinue }
            if ($null -ne $origWarmFn) { Set-Item -Path 'Function:\Invoke-VmMemoryWarmup' -Value $origWarmFn }
            else { Remove-Item -Path 'Function:\Invoke-VmMemoryWarmup' -ErrorAction SilentlyContinue }
        }
    }

    Invoke-RegisteredTestCases -Salt 'Test-PluginCommonQueue'
}
finally {
    if (Test-Path -LiteralPath $tempRoot) {
        Remove-DirectoryReparseSafe -Path $tempRoot
    }
}

Complete-TestSuite -SuiteName 'Test-PluginCommonQueue.ps1'
