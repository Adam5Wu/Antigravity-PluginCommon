#Requires -Version 5.1
<#
.SYNOPSIS
    Unit tests for persistent ps1 worker pool timeout tree-kill and fresh respawn recovery.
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

$tempRoot = Join-Path ([System.IO.Path]::GetTempPath()) ('pc_ps_timeout_' + [Guid]::NewGuid().ToString('N'))
[void][System.IO.Directory]::CreateDirectory($tempRoot)

try {
    Register-TestCase 'TestRunnerCore: persistent ps1 worker pool timeout worker-tree kill and fresh respawn' {
        $utf8Bom = New-Object System.Text.UTF8Encoding($true)
        $toDir = Join-Path $tempRoot 'ps_pool_timeout'
        [void][System.IO.Directory]::CreateDirectory($toDir)
        $hungPidFile = Join-Path $toDir 'hung_pid.txt'
        $sWarm = Join-Path $toDir 'S_Warm.ps1'
        $sHang = Join-Path $toDir 'S_Hang.ps1'
        $sRecover = Join-Path $toDir 'S_Recover.ps1'
        [System.IO.File]::WriteAllText($sWarm, "Write-Host ('WARM_PID=' + `$PID)`r`nWrite-Host '[PASS] warmed'`r`nexit 0`r`n", $utf8Bom)
        [System.IO.File]::WriteAllText($sHang, "[System.IO.File]::WriteAllText('$hungPidFile', [string]`$PID)`r`nStart-Sleep -Seconds 15`r`n", $utf8Bom)
        [System.IO.File]::WriteAllText($sRecover, "Write-Host ('RECOVER_PID=' + `$PID)`r`nWrite-Host '[PASS] recovered'`r`nexit 0`r`n", $utf8Bom)

        $toOut = Invoke-AgyTestSuiteMatrix `
            -Suites @(
                [pscustomobject]@{ Name = 'S_Warm'; Kind = 'ps1'; Path = $sWarm; Weight = 100; TimeoutMs = 30000; CiSafe = $true },
                [pscustomobject]@{ Name = 'S_Hang'; Kind = 'ps1'; Path = $sHang; Weight = 50; TimeoutMs = 1200; CiSafe = $true },
                [pscustomobject]@{ Name = 'S_Recover'; Kind = 'ps1'; Path = $sRecover; Weight = 10; TimeoutMs = 30000; CiSafe = $true }
            ) `
            -ProjectName 'PsPoolTimeout' `
            -RepoRoot $toDir `
            -MaxWorkers 1 `
            -NoRamTemp `
            -SkipRamScratch `
            -QuietPass

        $rWarm = $toOut.Results | Where-Object { $_.Name -eq 'S_Warm' } | Select-Object -First 1
        $rHang = $toOut.Results | Where-Object { $_.Name -eq 'S_Hang' } | Select-Object -First 1
        $rRec = $toOut.Results | Where-Object { $_.Name -eq 'S_Recover' } | Select-Object -First 1
        Assert-Equal $rWarm.Status 'PASS' 'Warmup ps1 suite passes'
        Assert-Equal $rHang.Status 'FAIL' 'Timed-out ps1 suite fails'
        Assert-Equal $rHang.ExitCode 124 'Timed-out ps1 suite reports exit 124'
        Assert-True ($rHang.Stderr -match 'Timed out') 'Timeout diagnostic recorded on stderr'
        Assert-Equal $rRec.Status 'PASS' 'Subsequent ps1 suite recovers on fresh worker'
        Assert-True ([System.IO.File]::Exists($hungPidFile)) 'Hung worker recorded its PID'
        $hungPid = [int]([System.IO.File]::ReadAllText($hungPidFile).Trim())
        Assert-True ($rWarm.Stdout -match 'WARM_PID=(\d+)') 'Warmup worker reported its PID'
        $warmPid = [int]$Matches[1]
        Assert-Equal $hungPid $warmPid 'S_Hang ran on the warmed persistent worker before timing out'
        Assert-True ($rRec.Stdout -match 'RECOVER_PID=(\d+)') 'Recovered worker reported its PID'
        $recPid = [int]$Matches[1]
        Assert-True ($recPid -ne $hungPid) 'Fresh worker PID differs from killed hung worker PID'
        Assert-True ($null -eq (Get-Process -Id $hungPid -ErrorAction SilentlyContinue)) 'Hung worker process no longer running'
    }

    Invoke-OrderedTestCases -Cases @($script:RegisteredCases.ToArray()) -Salt 'Test-PluginCommonRunnerTimeout' -InvokeCase {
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
Write-Host ("Test-PluginCommonRunnerTimeout.ps1: {0} passed, {1} failed." -f $script:Passed, $script:Failed) -ForegroundColor $(if ($script:Failed -eq 0) { 'Green' } else { 'Red' })
if ($script:Failed -gt 0) {
    exit 1
}
