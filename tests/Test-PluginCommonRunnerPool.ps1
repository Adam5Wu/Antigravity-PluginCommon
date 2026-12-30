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
. (Join-Path $repoRoot 'test\TestAssertions.ps1')
. (Join-Path $repoRoot 'test\TestRunnerCore.ps1')

Initialize-TestSuiteState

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
        $recordPrefix = "if (-not [string]::IsNullOrWhiteSpace(`$env:AGY_POOL_ORDER_LOG)) { [System.IO.File]::AppendAllText(`$env:AGY_POOL_ORDER_LOG, (`$env:AGY_POOL_SUITE_NAME + '|' + `$env:AGY_TEST_ORDER + '|' + `$env:AGY_TEST_SEED + `"`n`")) }`r`n"
        [System.IO.File]::WriteAllText($sOk, ($recordPrefix + "Write-Host '[PASS] ok'; exit 0`r`n"), $utf8Bom)
        [System.IO.File]::WriteAllText($sEof, ($recordPrefix + "& cmd.exe /d /c 'exit 7' | Out-Null`r`nWrite-Output '[PASS] eof_lastexit'`r`n"), $utf8Bom)
        [System.IO.File]::WriteAllText($sExit3, ($recordPrefix + "Write-Host 'about_to_exit_3'; exit 3`r`n"), $utf8Bom)
        [System.IO.File]::WriteAllText($sThrow, ($recordPrefix + "throw 'intentional_boom'`r`n"), $utf8Bom)
        [System.IO.File]::WriteAllText($sSkip, ($recordPrefix + "Write-Host 'SKIP: host missing'; exit 0`r`n"), $utf8Bom)

        $orders = @{}
        foreach ($ord in @('shuffle', 'reverse', 'canonical')) {
            $orderLog = Join-Path $outDir ("order_{0}.log" -f $ord)
            if ([System.IO.File]::Exists($orderLog)) { [System.IO.File]::Delete($orderLog) }

            $ordOut = Invoke-AgyTestSuiteMatrix `
                -Suites @(
                    [pscustomobject]@{ Name = 'S_Exit0'; Kind = 'ps1'; Path = $sOk; Weight = 10; CiSafe = $true; Environment = @{ AGY_POOL_ORDER_LOG = $orderLog; AGY_POOL_SUITE_NAME = 'S_Exit0' } },
                    [pscustomobject]@{ Name = 'S_EofLastExit'; Kind = 'ps1'; Path = $sEof; Weight = 10; CiSafe = $true; Environment = @{ AGY_POOL_ORDER_LOG = $orderLog; AGY_POOL_SUITE_NAME = 'S_EofLastExit' } },
                    [pscustomobject]@{ Name = 'S_Exit3'; Kind = 'ps1'; Path = $sExit3; Weight = 10; CiSafe = $true; Environment = @{ AGY_POOL_ORDER_LOG = $orderLog; AGY_POOL_SUITE_NAME = 'S_Exit3' } },
                    [pscustomobject]@{ Name = 'S_Throw'; Kind = 'ps1'; Path = $sThrow; Weight = 10; CiSafe = $true; Environment = @{ AGY_POOL_ORDER_LOG = $orderLog; AGY_POOL_SUITE_NAME = 'S_Throw' } },
                    [pscustomobject]@{ Name = 'S_Skip'; Kind = 'ps1'; Path = $sSkip; Weight = 10; CiSafe = $true; Environment = @{ AGY_POOL_ORDER_LOG = $orderLog; AGY_POOL_SUITE_NAME = 'S_Skip' } }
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

            Assert-True ([System.IO.File]::Exists($orderLog)) "Order ${ord}: worker execution order log written"
            $orderLines = @([System.IO.File]::ReadAllLines($orderLog) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
            Assert-Equal $orderLines.Count 5 "Order ${ord}: all 5 equal-weight suites recorded execution order"
            $seenNames = New-Object System.Collections.Generic.List[string]
            foreach ($ol in $orderLines) {
                $parts = $ol -split '\|'
                Assert-Equal $parts.Count 3 "Order ${ord}: valid log line '$ol'"
                $seenNames.Add($parts[0])
                Assert-Equal $parts[1] $ord "Order ${ord}: worker saw AGY_TEST_ORDER=$ord"
                Assert-Equal $parts[2] '42' "Order ${ord}: worker saw AGY_TEST_SEED=42"
            }
            $orders[$ord] = @($seenNames.ToArray())
        }

        $expectedReverse = @($orders['canonical'].Clone())
        [System.Array]::Reverse($expectedReverse)
        Assert-Equal ($orders['reverse'] -join ',') ($expectedReverse -join ',') 'Equal-weight reverse order is exact reverse of canonical'
        Assert-True (($orders['shuffle'] -join ',') -ne ($orders['canonical'] -join ',')) 'Equal-weight shuffle order differs from canonical'
    }

    Invoke-RegisteredTestCases -Salt 'Test-PluginCommonRunnerPool'
}
finally {
    if (Test-Path -LiteralPath $tempRoot) {
        Remove-DirectoryReparseSafe -Path $tempRoot
    }
}

Complete-TestSuite -SuiteName 'Test-PluginCommonRunnerPool.ps1'
