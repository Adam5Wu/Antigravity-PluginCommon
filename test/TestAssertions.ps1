#Requires -Version 5.1
<#
.SYNOPSIS
    Shared assertion, ordered-registration, and fail-closed suite completion helpers for PowerShell tests.
#>

Set-StrictMode -Version Latest

$_agyTestAssertPrimitivesPath = Join-Path $PSScriptRoot 'TestAssertPrimitives.ps1'
if (-not [System.IO.File]::Exists($_agyTestAssertPrimitivesPath)) {
    throw "Required shared TestAssertPrimitives helper not found: '$_agyTestAssertPrimitivesPath'."
}
. $_agyTestAssertPrimitivesPath
$_agyTestOrderPath = Join-Path $PSScriptRoot 'TestOrder.ps1'
if (-not [System.IO.File]::Exists($_agyTestOrderPath)) {
    throw "Required shared TestOrder helper not found: '$_agyTestOrderPath'."
}
. $_agyTestOrderPath
Remove-Variable -Name _agyTestAssertPrimitivesPath, _agyTestOrderPath -ErrorAction SilentlyContinue

$script:AgyTestPassed = 0
$script:AgyTestFailed = 0
$script:AgyTestRegisteredCases = New-Object 'System.Collections.Generic.List[object]'

function Initialize-TestSuiteState {
    [CmdletBinding()]
    param()

    $script:AgyTestPassed = 0
    $script:AgyTestFailed = 0
    $script:AgyTestRegisteredCases = New-Object 'System.Collections.Generic.List[object]'
}

function Register-TestCase {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [Parameter(Mandatory = $true)][scriptblock]$Body
    )

    if ($null -eq $script:AgyTestRegisteredCases) {
        $script:AgyTestRegisteredCases = New-Object 'System.Collections.Generic.List[object]'
    }
    $script:AgyTestRegisteredCases.Add([pscustomobject]@{
        Name     = $Name
        Body     = $Body
        Executed = $false
    })
}

function Invoke-TestCase {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [Parameter(Mandatory = $true)][scriptblock]$Body
    )

    try {
        & $Body
        $script:AgyTestPassed++
        Write-Host ("  [PASS] {0}" -f $Name) -ForegroundColor Green
    }
    catch {
        $script:AgyTestFailed++
        Write-Host ("  [FAIL] {0}: {1}" -f $Name, $_.Exception.Message) -ForegroundColor Red
    }
}

function Invoke-RegisteredTestCases {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [string]$Salt = '',

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [ValidateSet('', 'shuffle', 'reverse', 'canonical')]
        [string]$Mode = '',

        [Parameter(Mandatory = $false)]
        [Nullable[int]]$Seed = $null,

        [Parameter(Mandatory = $false)]
        [switch]$Quiet
    )

    if ($null -eq $script:AgyTestRegisteredCases -or $script:AgyTestRegisteredCases.Count -eq 0) {
        return
    }

    $pending = @($script:AgyTestRegisteredCases | Where-Object { -not $_.Executed })
    if ($pending.Count -eq 0) {
        return
    }

    Invoke-OrderedTestCases -Cases $pending -Mode $Mode -Seed $Seed -Salt $Salt -Quiet:$Quiet -InvokeCase {
        param($caseItem)
        $caseItem.Executed = $true
        Invoke-TestCase -Name $caseItem.Name -Body $caseItem.Body
    }
}

function Complete-TestSuite {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [string]$SuiteName = 'TestSuite',

        [Parameter(Mandatory = $false)]
        [switch]$NoExit
    )

    $unexecuted = @(
        if ($null -ne $script:AgyTestRegisteredCases) {
            $script:AgyTestRegisteredCases | Where-Object { -not $_.Executed }
        }
    )
    if ($unexecuted.Count -gt 0) {
        $unexecutedNames = @($unexecuted | ForEach-Object { $_.Name }) -join '; '
        Write-Host ("  [FAIL] {0}: {1} registered test case(s) were never executed (missing Invoke-RegisteredTestCases): {2}" -f $SuiteName, $unexecuted.Count, $unexecutedNames) -ForegroundColor Red
    }

    $hasFailure = ($script:AgyTestFailed -gt 0) -or ($unexecuted.Count -gt 0)
    Write-Host ''
    Write-Host ("{0}: {1} passed, {2} failed." -f $SuiteName, $script:AgyTestPassed, $script:AgyTestFailed) -ForegroundColor $(if (-not $hasFailure) { 'Green' } else { 'Red' })

    if ($NoExit) {
        return $(if ($hasFailure) { 1 } else { 0 })
    }
    if ($hasFailure) {
        exit 1
    }
    exit 0
}
