#Requires -Version 5.1
<#
.SYNOPSIS
    Timing accumulator and slowest-first performance-budget reporter for test runners.
#>

Set-StrictMode -Version Latest

function New-PerfBudgetTracker {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [double]$TotalBudgetSeconds = 180.0,

        [Parameter(Mandatory = $false)]
        [double]$SuiteBudgetSeconds = 60.0,

        [Parameter(Mandatory = $false)]
        [double]$MinParallelUtilization = 0.85
    )

    return [pscustomobject]@{
        Stopwatch              = [System.Diagnostics.Stopwatch]::StartNew()
        Entries                = (New-Object System.Collections.Generic.List[object])
        TotalBudgetSeconds     = $TotalBudgetSeconds
        SuiteBudgetSeconds     = $SuiteBudgetSeconds
        MinParallelUtilization = $MinParallelUtilization
    }
}

function Add-PerfBudgetEntry {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [pscustomobject]$Tracker,

        [Parameter(Mandatory = $true)]
        [string]$Name,

        [Parameter(Mandatory = $false)]
        [ValidateSet('PASS', 'FAIL', 'SKIP')]
        [string]$Status = 'PASS',

        [Parameter(Mandatory = $false)]
        [double]$ElapsedSeconds = 0.0,

        [Parameter(Mandatory = $false)]
        [string]$Details = '',

        [Parameter(Mandatory = $false)]
        [Nullable[int]]$Passed = $null,

        [Parameter(Mandatory = $false)]
        [Nullable[int]]$Failed = $null,

        [Parameter(Mandatory = $false)]
        [Nullable[int]]$Skipped = $null
    )

    $effPassed = if ($null -ne $Passed) { [int]$Passed } elseif ($Status -eq 'PASS') { 1 } else { 0 }
    $effFailed = if ($null -ne $Failed) { [int]$Failed } elseif ($Status -eq 'FAIL') { 1 } else { 0 }
    $effSkipped = if ($null -ne $Skipped) { [int]$Skipped } elseif ($Status -eq 'SKIP') { 1 } else { 0 }

    $Tracker.Entries.Add([pscustomobject]@{
        Name           = $Name
        Status         = $Status
        ElapsedSeconds = $ElapsedSeconds
        Details        = $Details
        Passed         = $effPassed
        Failed         = $effFailed
        Skipped        = $effSkipped
    })
}

function Write-PerfBudgetSummary {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [AllowEmptyCollection()]
        [object[]]$Results,

        [Parameter(Mandatory = $false)]
        [double]$TotalBudgetSeconds = 180.0,

        [Parameter(Mandatory = $false)]
        [double]$SuiteBudgetSeconds = 60.0,

        [Parameter(Mandatory = $false)]
        [double]$TotalElapsedSeconds = -1.0,

        [Parameter(Mandatory = $false)]
        [ValidateRange(1, 1024)]
        [int]$ParallelWorkers = 1,

        [Parameter(Mandatory = $false)]
        [ValidateRange(0.0, 1.0)]
        [double]$MinParallelUtilization = 0.85,

        [Parameter(Mandatory = $false)]
        [string]$JsonReport = '',

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [ValidateSet('', 'shuffle', 'reverse', 'canonical')]
        [string]$OrderMode = '',

        [Parameter(Mandatory = $false)]
        [Nullable[int]]$OrderSeed = $null,

        [Parameter(Mandatory = $false)]
        [switch]$QuietPass
    )

    $normalized = @(
        foreach ($r in $Results) {
            if ($null -eq $r) { continue }
            $name = if ($r.PSObject.Properties['Name']) { [string]$r.Name } elseif ($r.PSObject.Properties['Suite']) { [string]$r.Suite } else { 'Unknown' }
            $status = if ($r.PSObject.Properties['Status']) { [string]$r.Status } else { 'PASS' }
            $elapsed = if ($r.PSObject.Properties['ElapsedSeconds']) { [double]$r.ElapsedSeconds } else { 0.0 }
            $details = if ($r.PSObject.Properties['Details']) { [string]$r.Details } else { '' }
            $passed = if ($r.PSObject.Properties['Passed']) { [int]$r.Passed } else { $(if ($status -eq 'PASS') { 1 } else { 0 }) }
            $failed = if ($r.PSObject.Properties['Failed']) { [int]$r.Failed } else { $(if ($status -eq 'FAIL') { 1 } else { 0 }) }
            $skipped = if ($r.PSObject.Properties['Skipped']) { [int]$r.Skipped } else { $(if ($status -eq 'SKIP') { 1 } else { 0 }) }

            [pscustomobject]@{
                Name           = $name
                Status         = $status
                ElapsedSeconds = [math]::Round($elapsed, 3)
                Details        = $details
                Passed         = $passed
                Failed         = $failed
                Skipped        = $skipped
            }
        }
    )

    $sorted = @($normalized | Sort-Object ElapsedSeconds -Descending)
    $sumElapsed = 0.0
    $totalPassed = 0
    $totalFailed = 0
    $totalSkipped = 0
    $slowSuites = New-Object System.Collections.Generic.List[object]

    foreach ($item in $sorted) {
        $sumElapsed += $item.ElapsedSeconds
        $totalPassed += $item.Passed
        $totalFailed += $item.Failed
        $totalSkipped += $item.Skipped
        if ($item.ElapsedSeconds -gt $SuiteBudgetSeconds) {
            $slowSuites.Add($item)
        }
    }

    $cumulativeSeconds = [math]::Round($sumElapsed, 3)
    $wallSeconds = if ($TotalElapsedSeconds -ge 0.0) { [math]::Round($TotalElapsedSeconds, 3) } else { $cumulativeSeconds }
    $parallelUtilization = if ($ParallelWorkers -gt 1 -and $wallSeconds -gt 0.0) {
        [math]::Round($sumElapsed / ($wallSeconds * $ParallelWorkers), 4)
    }
    else {
        $null
    }
    $totalExceeded = $wallSeconds -gt $TotalBudgetSeconds
    $utilizationExempt = ($ParallelWorkers -gt 1) -and ($null -ne $parallelUtilization) -and ($parallelUtilization -gt $MinParallelUtilization)
    $totalBreached = $totalExceeded -and (-not $utilizationExempt)
    $budgetBreached = $totalBreached -or ($slowSuites.Count -gt 0)

    $effOrderMode = if (-not [string]::IsNullOrWhiteSpace($OrderMode)) {
        $OrderMode.ToLowerInvariant()
    }
    elseif (-not [string]::IsNullOrWhiteSpace($env:AGY_TEST_ORDER)) {
        $env:AGY_TEST_ORDER.Trim().ToLowerInvariant()
    }
    else {
        $null
    }

    $effOrderSeed = if ($null -ne $OrderSeed) {
        [int]$OrderSeed
    }
    elseif (-not [string]::IsNullOrWhiteSpace($env:AGY_TEST_SEED)) {
        $parsedSeed = 0
        if ([int]::TryParse($env:AGY_TEST_SEED.Trim(), [ref]$parsedSeed) -and $parsedSeed -ge 1) {
            $parsedSeed
        }
        else {
            $null
        }
    }
    else {
        $null
    }

    if (-not $QuietPass -or $totalFailed -gt 0 -or $budgetBreached) {
        Write-Host ''
        Write-Host '=== Sub-Suite Timing Summary (Slowest-First) ===' -ForegroundColor Cyan
        Write-Host ('{0,-32} {1,-8} {2,10}  {3}' -f 'Sub-Suite', 'Status', 'Elapsed(s)', 'Details')
        Write-Host ('{0,-32} {1,-8} {2,10}  {3}' -f ('-' * 32), ('-' * 8), ('-' * 10), ('-' * 24))
        foreach ($row in $sorted) {
            $color = switch ($row.Status) {
                'FAIL' { 'Red' }
                'SKIP' { 'Yellow' }
                default { if ($row.ElapsedSeconds -gt $SuiteBudgetSeconds) { 'Yellow' } else { 'Gray' } }
            }
            Write-Host ('{0,-32} {1,-8} {2,10:F2}  {3}' -f $row.Name, $row.Status, $row.ElapsedSeconds, $row.Details) -ForegroundColor $color
        }
        Write-Host ('Total wall time: {0:F2}s (budget <= {1:F0}s) | Passed: {2} | Failed: {3} | Skipped: {4}' -f $wallSeconds, $TotalBudgetSeconds, $totalPassed, $totalFailed, $totalSkipped) -ForegroundColor Cyan
        if ($ParallelWorkers -gt 1 -and $null -ne $parallelUtilization) {
            $utilPct = [math]::Round($parallelUtilization * 100.0, 1)
            $minUtilPct = [math]::Round($MinParallelUtilization * 100.0, 0)
            Write-Host ('Cumulative suite time: {0:F2}s | Parallel utilization: {1:F1}% across {2} workers (exemption > {3:F0}%)' -f $cumulativeSeconds, $utilPct, $ParallelWorkers, $minUtilPct) -ForegroundColor Cyan
        }
    }

    if ($slowSuites.Count -gt 0) {
        $offenders = ($slowSuites | ForEach-Object { "$($_.Name) ($('{0:F2}' -f $_.ElapsedSeconds)s)" }) -join ', '
        Write-Warning "[PERF-BUDGET] Sub-suite(s) exceeded ${SuiteBudgetSeconds}s budget: $offenders"
    }
    if ($totalExceeded -and $utilizationExempt) {
        if (-not $QuietPass -or $totalFailed -gt 0) {
            $utilPct = [math]::Round($parallelUtilization * 100.0, 1)
            $minUtilPct = [math]::Round($MinParallelUtilization * 100.0, 0)
            Write-Host ("[PERF-INFO] Total run time ({0:F2}s) exceeded {1:F0}s target, exempted by {2:F1}% parallel utilization (> {3:F0}% across {4} workers)." -f $wallSeconds, $TotalBudgetSeconds, $utilPct, $minUtilPct, $ParallelWorkers) -ForegroundColor Green
        }
    }
    elseif ($totalBreached) {
        Write-Warning "[PERF-BUDGET] Total run time ($('{0:F2}' -f $wallSeconds)s) exceeded ${TotalBudgetSeconds}s budget."
    }

    if (-not [string]::IsNullOrWhiteSpace($JsonReport)) {
        $reportFull = [System.IO.Path]::GetFullPath($JsonReport)
        $reportParent = [System.IO.Path]::GetDirectoryName($reportFull)
        if (-not [string]::IsNullOrWhiteSpace($reportParent) -and -not [System.IO.Directory]::Exists($reportParent)) {
            [void][System.IO.Directory]::CreateDirectory($reportParent)
        }
        $payload = [ordered]@{
            totalElapsedSeconds      = $wallSeconds
            cumulativeElapsedSeconds = $cumulativeSeconds
            parallelWorkers          = $ParallelWorkers
            parallelUtilization      = $parallelUtilization
            minParallelUtilization   = $MinParallelUtilization
            totalBudgetSeconds       = $TotalBudgetSeconds
            suiteBudgetSeconds       = $SuiteBudgetSeconds
            budgetBreached           = $budgetBreached
            totalPassed              = $totalPassed
            totalFailed              = $totalFailed
            totalSkipped             = $totalSkipped
            orderMode                = $effOrderMode
            orderSeed                = $effOrderSeed
            suites                   = @($sorted)
        }
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        [System.IO.File]::WriteAllText($reportFull, ($payload | ConvertTo-Json -Depth 6) + "`n", $utf8NoBom)
    }

    return [pscustomobject]@{
        TotalElapsedSeconds      = $wallSeconds
        CumulativeElapsedSeconds = $cumulativeSeconds
        ParallelWorkers          = $ParallelWorkers
        ParallelUtilization      = $parallelUtilization
        MinParallelUtilization   = $MinParallelUtilization
        BudgetBreached           = $budgetBreached
        SlowSuites               = @($slowSuites.ToArray())
        TotalPassed              = $totalPassed
        TotalFailed              = $totalFailed
        TotalSkipped             = $totalSkipped
        OrderMode                = $effOrderMode
        OrderSeed                = $effOrderSeed
    }
}
