#Requires -Version 5.1
<#
.SYNOPSIS
    Unit tests for persistent ps1 worker pool exit, throw, and skip parity across shuffle, reverse, and canonical.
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

$tempRoot = Join-Path ([System.IO.Path]::GetTempPath()) ('pc_ps_pool_' + [Guid]::NewGuid().ToString('N'))
[void][System.IO.Directory]::CreateDirectory($tempRoot)

try {
    Register-TestCase 'TestRunnerCore: persistent ps1 worker pool exit, throw, and skip parity across orders' {
        $utf8Bom = New-Object System.Text.UTF8Encoding($true)
        $outDir = Join-Path $tempRoot 'ps_pool_outcomes'
        [void][System.IO.Directory]::CreateDirectory($outDir)
        $sOk = Join-Path $outDir 'S_Exit0.ps1'
        $sEof = Join-Path $outDir 'S_EofLastExit.ps1'
        $sExit3 = Join-Path $outDir 'S_Exit3.ps1'
        $sThrow = Join-Path $outDir 'S_Throw.ps1'
        $sSkip = Join-Path $outDir 'S_Skip.ps1'
        [System.IO.File]::WriteAllText($sOk, "Write-Host '[PASS] ok'; exit 0`r`n", $utf8Bom)
        [System.IO.File]::WriteAllText($sEof, "& cmd.exe /d /c 'exit 7' | Out-Null`r`nWrite-Output '[PASS] eof_lastexit'`r`n", $utf8Bom)
        [System.IO.File]::WriteAllText($sExit3, "Write-Host 'about_to_exit_3'; exit 3`r`n", $utf8Bom)
        [System.IO.File]::WriteAllText($sThrow, "throw 'intentional_boom'`r`n", $utf8Bom)
        [System.IO.File]::WriteAllText($sSkip, "Write-Host 'SKIP: host missing'; exit 0`r`n", $utf8Bom)

        foreach ($ord in @('shuffle', 'reverse', 'canonical')) {
            $ordOut = Invoke-AgyTestSuiteMatrix `
                -Suites @(
                    [pscustomobject]@{ Name = 'S_Exit0'; Kind = 'ps1'; Path = $sOk; Weight = 10; CiSafe = $true },
                    [pscustomobject]@{ Name = 'S_EofLastExit'; Kind = 'ps1'; Path = $sEof; Weight = 10; CiSafe = $true },
                    [pscustomobject]@{ Name = 'S_Exit3'; Kind = 'ps1'; Path = $sExit3; Weight = 10; CiSafe = $true },
                    [pscustomobject]@{ Name = 'S_Throw'; Kind = 'ps1'; Path = $sThrow; Weight = 10; CiSafe = $true },
                    [pscustomobject]@{ Name = 'S_Skip'; Kind = 'ps1'; Path = $sSkip; Weight = 10; CiSafe = $true }
                ) `
                -ProjectName "PsPool_$ord" `
                -RepoRoot $outDir `
                -MaxWorkers 1 `
                -Order $ord `
                -OrderExplicit `
                -OrderSeed 42 `
                -SeedExplicit `
                -NoRamTemp `
                -SkipRamScratch `
                -QuietPass

            Assert-Equal $ordOut.Summary.TotalPassed 2 "Order ${ord}: 2 PASS"
            Assert-Equal $ordOut.Summary.TotalFailed 2 "Order ${ord}: 2 FAIL"
            Assert-Equal $ordOut.Summary.TotalSkipped 1 "Order ${ord}: 1 SKIP"
            $r3 = $ordOut.Results | Where-Object { $_.Name -eq 'S_Exit3' } | Select-Object -First 1
            $rT = $ordOut.Results | Where-Object { $_.Name -eq 'S_Throw' } | Select-Object -First 1
            Assert-Equal $r3.ExitCode 3 "Order ${ord}: exit 3 preserved"
            Assert-True ($r3.Stdout -match 'about_to_exit_3') "Order ${ord}: S_Exit3 stdout captured"
            Assert-True ($rT.ExitCode -ne 0 -and $rT.Stderr -match 'intentional_boom') "Order ${ord}: S_Throw stderr captured"
        }
    }

    Invoke-OrderedTestCases -Cases @($script:RegisteredCases.ToArray()) -Salt 'Test-PluginCommonRunnerPool' -InvokeCase {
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
Write-Host ("Test-PluginCommonRunnerPool.ps1: {0} passed, {1} failed." -f $script:Passed, $script:Failed) -ForegroundColor $(if ($script:Failed -eq 0) { 'Green' } else { 'Red' })
if ($script:Failed -gt 0) {
    exit 1
}
