#Requires -Version 5.1
<#
.SYNOPSIS
    Unit tests for fail-closed handling and respawn on hard persistent ps1 worker termination.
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

$tempRoot = Join-Path ([System.IO.Path]::GetTempPath()) ('pc_ps_crash_' + [Guid]::NewGuid().ToString('N'))
[void][System.IO.Directory]::CreateDirectory($tempRoot)

try {
    Register-TestCase 'TestRunnerCore: hard worker termination ([Environment]::Exit(9)/(0)) fails closed and respawns' {
        $utf8Bom = New-Object System.Text.UTF8Encoding($true)
        $crashDir = Join-Path $tempRoot 'ps_pool_crash'
        [void][System.IO.Directory]::CreateDirectory($crashDir)
        $sCrash9 = Join-Path $crashDir 'S_Crash9.ps1'
        $sCrash0 = Join-Path $crashDir 'S_Crash0.ps1'
        $sRecCrash = Join-Path $crashDir 'S_RecoverCrash.ps1'
        [System.IO.File]::WriteAllText($sCrash9, "Write-Host ('CRASH9_PID=' + `$PID)`r`n[Environment]::Exit(9)`r`n", $utf8Bom)
        [System.IO.File]::WriteAllText($sCrash0, "Write-Host ('CRASH0_PID=' + `$PID)`r`n[Environment]::Exit(0)`r`n", $utf8Bom)
        [System.IO.File]::WriteAllText($sRecCrash, "Write-Host ('REC_PID=' + `$PID)`r`nWrite-Host '[PASS] crash_recovered'`r`nexit 0`r`n", $utf8Bom)

        $crashOut = Invoke-AgyTestSuiteMatrix `
            -Suites @(
                [pscustomobject]@{ Name = 'S_Crash9'; Kind = 'ps1'; Path = $sCrash9; Weight = 100; TimeoutMs = 30000; CiSafe = $true },
                [pscustomobject]@{ Name = 'S_Crash0'; Kind = 'ps1'; Path = $sCrash0; Weight = 90; TimeoutMs = 30000; CiSafe = $true },
                [pscustomobject]@{ Name = 'S_RecoverCrash'; Kind = 'ps1'; Path = $sRecCrash; Weight = 10; TimeoutMs = 30000; CiSafe = $true }
            ) `
            -ProjectName 'PsPoolCrash' `
            -RepoRoot $crashDir `
            -MaxWorkers 2 `
            -NoRamTemp `
            -SkipRamScratch `
            -QuietPass

        $r9 = $crashOut.Results | Where-Object { $_.Name -eq 'S_Crash9' } | Select-Object -First 1
        $r0 = $crashOut.Results | Where-Object { $_.Name -eq 'S_Crash0' } | Select-Object -First 1
        $rRec = $crashOut.Results | Where-Object { $_.Name -eq 'S_RecoverCrash' } | Select-Object -First 1

        Assert-Equal $r9.Status 'FAIL' '[Environment]::Exit(9) must fail closed'
        Assert-Equal $r9.ExitCode 9 '[Environment]::Exit(9) preserves non-zero process exit code 9'
        Assert-Equal $r0.Status 'FAIL' '[Environment]::Exit(0) without job-end markers must fail closed'
        Assert-True ($r0.ExitCode -ne 0) '[Environment]::Exit(0) must never report exit code 0'
        Assert-Equal $rRec.Status 'PASS' 'S_RecoverCrash respawns fresh worker and passes'
        Assert-True ($r9.Stdout -match 'CRASH9_PID=(\d+)') 'S_Crash9 logged PID'
        $pid9 = [int]$Matches[1]
        Assert-True ($r0.Stdout -match 'CRASH0_PID=(\d+)') 'S_Crash0 logged PID'
        $pid0 = [int]$Matches[1]
        Assert-True ($rRec.Stdout -match 'REC_PID=(\d+)') 'S_RecoverCrash logged PID'
        $pidRec = [int]$Matches[1]
        Assert-True ($pidRec -ne $pid9 -and $pidRec -ne $pid0) 'S_RecoverCrash ran on a fresh worker PID'
    }

    Invoke-OrderedTestCases -Cases @($script:RegisteredCases.ToArray()) -Salt 'Test-PluginCommonRunnerCrash' -InvokeCase {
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
Write-Host ("Test-PluginCommonRunnerCrash.ps1: {0} passed, {1} failed." -f $script:Passed, $script:Failed) -ForegroundColor $(if ($script:Failed -eq 0) { 'Green' } else { 'Red' })
if ($script:Failed -gt 0) {
    exit 1
}
