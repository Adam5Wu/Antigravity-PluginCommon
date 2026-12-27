#Requires -Version 5.1
<#
.SYNOPSIS
    Deterministic test-ordering helpers for PowerShell test runners and unit suites.
#>

Set-StrictMode -Version Latest

function Get-OrderCasePropertyValue {
    param(
        [AllowNull()][object]$Object,
        [Parameter(Mandatory = $true)][string]$Name,
        [AllowNull()][object]$DefaultValue = $null
    )

    if ($null -eq $Object) {
        return $DefaultValue
    }
    if ($Object -is [System.Collections.IDictionary]) {
        if ($Object.Contains($Name)) {
            return $Object[$Name]
        }
        return $DefaultValue
    }
    $prop = $Object.PSObject.Properties[$Name]
    if ($null -ne $prop) {
        return $prop.Value
    }
    return $DefaultValue
}

function New-AgyTestCryptoPositiveInt32 {
    [CmdletBinding()]
    param()

    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try {
        $bytes = New-Object byte[] 4
        $rng.GetBytes($bytes)
        $raw = [System.BitConverter]::ToUInt32($bytes, 0)
        return [int](($raw % ([uint32]2147483647)) + ([uint32]1))
    }
    finally {
        $rng.Dispose()
    }
}

function Resolve-TestOrderConfig {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [ValidateSet('shuffle', 'reverse', 'canonical')]
        [string]$Order = 'shuffle',

        [Parameter(Mandatory = $false)]
        [switch]$OrderExplicit,

        [Parameter(Mandatory = $false)]
        [Nullable[int]]$OrderSeed = $null,

        [Parameter(Mandatory = $false)]
        [switch]$SeedExplicit,

        [Parameter(Mandatory = $false)]
        [switch]$Quiet
    )

    if ($OrderExplicit) {
        $effMode = $Order.ToLowerInvariant()
    }
    elseif ($PSBoundParameters.ContainsKey('Order') -and (-not $PSBoundParameters.ContainsKey('OrderExplicit'))) {
        $effMode = $Order.ToLowerInvariant()
    }
    elseif (-not [string]::IsNullOrWhiteSpace($env:AGY_TEST_ORDER)) {
        $envMode = $env:AGY_TEST_ORDER.Trim().ToLowerInvariant()
        if ($envMode -notin @('shuffle', 'reverse', 'canonical')) {
            throw "Invalid AGY_TEST_ORDER '$($env:AGY_TEST_ORDER)'. Expected shuffle, reverse, or canonical."
        }
        $effMode = $envMode
    }
    else {
        $effMode = 'shuffle'
    }

    $effSeed = $null
    $hasExplicitSeed = ($SeedExplicit -or ($PSBoundParameters.ContainsKey('OrderSeed') -and (-not $PSBoundParameters.ContainsKey('SeedExplicit')))) -and ($null -ne $OrderSeed)
    if ($hasExplicitSeed) {
        if ([int]$OrderSeed -lt 1 -or [int]$OrderSeed -gt [int]::MaxValue) {
            throw "Invalid OrderSeed '$OrderSeed'. Expected positive Int32 in [1..2147483647]."
        }
        $effSeed = [int]$OrderSeed
    }
    elseif (-not [string]::IsNullOrWhiteSpace($env:AGY_TEST_SEED)) {
        $parsedSeed = 0
        if (-not [int]::TryParse($env:AGY_TEST_SEED.Trim(), [ref]$parsedSeed) -or $parsedSeed -lt 1) {
            throw "Invalid AGY_TEST_SEED '$($env:AGY_TEST_SEED)'. Expected positive Int32 in [1..2147483647]."
        }
        $effSeed = $parsedSeed
    }
    else {
        $effSeed = New-AgyTestCryptoPositiveInt32
    }

    $env:AGY_TEST_ORDER = $effMode
    $env:AGY_TEST_SEED = [string]$effSeed

    if (-not $Quiet) {
        Write-Host ("[ORDER] Mode={0} Seed={1} (replay: -Order {0} -OrderSeed {1})" -f $effMode, $effSeed) -ForegroundColor Cyan
    }

    return [pscustomobject]@{
        Mode       = $effMode
        Seed       = [int]$effSeed
        ReplayArgs = ("-Order {0} -OrderSeed {1}" -f $effMode, $effSeed)
    }
}

function Get-OrderedTestItems {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [AllowEmptyCollection()]
        [object[]]$Items,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [ValidateSet('', 'shuffle', 'reverse', 'canonical')]
        [string]$Mode = '',

        [Parameter(Mandatory = $false)]
        [Nullable[int]]$Seed = $null,

        [Parameter(Mandatory = $false)]
        [string]$Salt = '',

        [Parameter(Mandatory = $false)]
        [switch]$Quiet
    )

    $effMode = if (-not [string]::IsNullOrWhiteSpace($Mode)) {
        $Mode.ToLowerInvariant()
    }
    elseif (-not [string]::IsNullOrWhiteSpace($env:AGY_TEST_ORDER)) {
        $envMode = $env:AGY_TEST_ORDER.Trim().ToLowerInvariant()
        if ($envMode -notin @('shuffle', 'reverse', 'canonical')) {
            throw "Invalid AGY_TEST_ORDER '$($env:AGY_TEST_ORDER)'."
        }
        $envMode
    }
    else {
        'shuffle'
    }

    if ($null -ne $Seed) {
        if ([int]$Seed -lt 1) { throw 'Seed must be a positive Int32.' }
        $effSeed = [int]$Seed
    }
    elseif (-not [string]::IsNullOrWhiteSpace($env:AGY_TEST_SEED)) {
        $parsed = 0
        if (-not [int]::TryParse($env:AGY_TEST_SEED.Trim(), [ref]$parsed) -or $parsed -lt 1) {
            throw "Invalid AGY_TEST_SEED '$($env:AGY_TEST_SEED)'."
        }
        $effSeed = $parsed
    }
    else {
        # Standalone invocation without prior Resolve-TestOrderConfig: persist seed & emit [ORDER]
        $effSeed = New-AgyTestCryptoPositiveInt32
        $env:AGY_TEST_ORDER = $effMode
        $env:AGY_TEST_SEED = [string]$effSeed
        if (-not $Quiet) {
            Write-Host ("[ORDER] Mode={0} Seed={1} (replay: -Order {0} -OrderSeed {1})" -f $effMode, $effSeed) -ForegroundColor Cyan
        }
    }

    $list = @($Items)
    if ($list.Count -le 1 -or $effMode -eq 'canonical') {
        return ,$list
    }

    if ($effMode -eq 'reverse') {
        $rev = @($list.Clone())
        [System.Array]::Reverse($rev)
        return ,$rev
    }

    $arr = @($list.Clone())
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        for ($i = $arr.Length - 1; $i -gt 0; $i--) {
            $tokenBytes = [System.Text.Encoding]::UTF8.GetBytes("${effSeed}:${Salt}:${i}")
            $hashBytes = $sha.ComputeHash($tokenBytes)
            $randVal = [System.BitConverter]::ToUInt32($hashBytes, 0)
            $j = [int]($randVal % [uint32]($i + 1))
            $tmp = $arr[$i]
            $arr[$i] = $arr[$j]
            $arr[$j] = $tmp
        }
    }
    finally {
        $sha.Dispose()
    }

    return ,$arr
}

function Invoke-OrderedTestCases {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [AllowEmptyCollection()]
        [object[]]$Cases,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [ValidateSet('', 'shuffle', 'reverse', 'canonical')]
        [string]$Mode = '',

        [Parameter(Mandatory = $false)]
        [Nullable[int]]$Seed = $null,

        [Parameter(Mandatory = $false)]
        [string]$Salt = '',

        [Parameter(Mandatory = $false)]
        [AllowNull()]
        [scriptblock]$InvokeCase = $null,

        [Parameter(Mandatory = $false)]
        [switch]$Quiet
    )

    $ordered = Get-OrderedTestItems -Items $Cases -Mode $Mode -Seed $Seed -Salt $Salt -Quiet:$Quiet
    foreach ($caseItem in $ordered) {
        if ($null -ne $InvokeCase) {
            & $InvokeCase $caseItem
        }
        elseif ($caseItem -is [scriptblock]) {
            & $caseItem
        }
        else {
            $body = Get-OrderCasePropertyValue $caseItem 'Body' $null
            if ($null -eq $body) { $body = Get-OrderCasePropertyValue $caseItem 'ScriptBlock' $null }
            if ($null -eq $body) { $body = Get-OrderCasePropertyValue $caseItem 'Action' $null }
            if ($null -eq $body -or (-not ($body -is [scriptblock]))) {
                $caseName = [string](Get-OrderCasePropertyValue $caseItem 'Name' '<unnamed>')
                throw "Test case '$caseName' does not define a Body scriptblock."
            }
            & $body
        }
    }
}
