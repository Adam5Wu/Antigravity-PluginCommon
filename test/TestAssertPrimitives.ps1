#Requires -Version 5.1
<#
.SYNOPSIS
    Minimal, zero-harness PowerShell assertion primitives (Assert-True, Assert-Equal, Assert-Throws).
#>

Set-StrictMode -Version Latest

function Assert-True {
    [CmdletBinding()]
    param(
        [bool]$Condition,
        [string]$Message = 'Assertion failed'
    )

    if (-not $Condition) {
        throw "Assertion failed: $Message"
    }
}

function Assert-Equal {
    [CmdletBinding()]
    param(
        $Actual,
        $Expected,
        [string]$Message = 'Values are not equal'
    )

    if ($Actual -ne $Expected) {
        throw "Assertion failed ($Message): expected '$Expected', got '$Actual'."
    }
}

function Assert-Throws {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][scriptblock]$Body,
        [string]$ExpectedPattern = '',
        [string]$Message = 'Expected exception',
        [switch]$PassThru
    )

    $threw = $false
    $errMsg = ''
    try {
        & $Body | Out-Null
    }
    catch {
        $threw = $true
        $errMsg = $_.Exception.Message
    }

    if (-not $threw) {
        throw "$Message (did not throw)"
    }
    if (-not [string]::IsNullOrEmpty($ExpectedPattern) -and ($errMsg -notmatch $ExpectedPattern)) {
        throw "$Message (error '$errMsg' did not match '$ExpectedPattern')"
    }
    if ($PassThru) {
        return $errMsg
    }
}
