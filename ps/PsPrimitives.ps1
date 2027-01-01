#Requires -Version 5.1
<#
.SYNOPSIS
    Zero-dependency pure-.NET BCL PowerShell primitives shared across plugins,
    High-IL provisioners, and test harnesses.
#>

Set-StrictMode -Version Latest

function Format-NativeCommandArgument {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true, Position = 0)]
        [AllowEmptyString()]
        [string]$Argument
    )

    if ($Argument.Length -eq 0) {
        return '""'
    }
    if ($Argument -notmatch '[\s"]') {
        return $Argument
    }

    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append('"')
    $backslashCount = 0

    foreach ($ch in $Argument.ToCharArray()) {
        if ($ch -eq '\') {
            $backslashCount++
        }
        elseif ($ch -eq '"') {
            if ($backslashCount -gt 0) {
                [void]$sb.Append('\', $backslashCount * 2)
                $backslashCount = 0
            }
            [void]$sb.Append('\"')
        }
        else {
            if ($backslashCount -gt 0) {
                [void]$sb.Append('\', $backslashCount)
                $backslashCount = 0
            }
            [void]$sb.Append($ch)
        }
    }

    if ($backslashCount -gt 0) {
        [void]$sb.Append('\', $backslashCount * 2)
    }
    [void]$sb.Append('"')
    return $sb.ToString()
}

function Join-NativeCommandArgs {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false, Position = 0)]
        [AllowEmptyCollection()]
        [AllowEmptyString()]
        [AllowNull()]
        [string[]]$Arguments = @()
    )

    if ($null -eq $Arguments -or $Arguments.Count -eq 0) {
        return ''
    }

    $quoted = New-Object System.Collections.Generic.List[string]
    foreach ($arg in $Arguments) {
        $safeArg = if ($null -eq $arg) { '' } else { [string]$arg }
        $quoted.Add((Format-NativeCommandArgument -Argument $safeArg))
    }
    return ($quoted.ToArray() -join ' ')
}

function Get-AgyPropertyValue {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false, Position = 0)]
        [AllowNull()]
        [object]$Object,

        [Parameter(Mandatory = $true, Position = 1)]
        [string]$Name,

        [Parameter(Mandatory = $false, Position = 2)]
        [AllowNull()]
        [object]$Default = $null,

        [Parameter(Mandatory = $false)]
        [switch]$TrimString
    )

    $val = $Default
    if ($null -ne $Object) {
        if ($Object -is [System.Collections.IDictionary]) {
            $foundDirect = $false
            if (($Object -is [hashtable]) -or ($Object -is [System.Collections.Specialized.OrderedDictionary])) {
                if ($Object.Contains($Name)) {
                    $foundDirect = $true
                    $raw = $Object[$Name]
                    if ($null -ne $raw) {
                        $val = $raw
                    }
                }
            }
            elseif ($null -ne $Object.PSObject.Methods['ContainsKey']) {
                if ($Object.ContainsKey($Name)) {
                    $foundDirect = $true
                    $raw = $Object[$Name]
                    if ($null -ne $raw) {
                        $val = $raw
                    }
                }
            }

            if (-not $foundDirect) {
                foreach ($key in $Object.Keys) {
                    if (([string]$key).Equals($Name, [System.StringComparison]::OrdinalIgnoreCase)) {
                        $raw = $Object[$key]
                        if ($null -ne $raw) {
                            $val = $raw
                        }
                        break
                    }
                }
            }
        }
        else {
            $prop = $Object.PSObject.Properties[$Name]
            if ($null -ne $prop -and $null -ne $prop.Value) {
                $val = $prop.Value
            }
        }
    }

    if ($TrimString) {
        if ($null -eq $val) {
            return $Default
        }
        $str = [string]$val
        if ([string]::IsNullOrWhiteSpace($str)) {
            return $Default
        }
        return $str.Trim()
    }

    return $val
}

function Get-AgySha256Hex {
    [CmdletBinding(DefaultParameterSetName = 'Text')]
    param(
        [Parameter(Mandatory = $true, ParameterSetName = 'Text', Position = 0)]
        [AllowEmptyString()]
        [string]$Text,

        [Parameter(Mandatory = $true, ParameterSetName = 'Bytes')]
        [AllowEmptyCollection()]
        [byte[]]$Bytes,

        [Parameter(Mandatory = $true, ParameterSetName = 'FilePath')]
        [string]$FilePath,

        [Parameter(Mandatory = $false)]
        [ValidateRange(1, 64)]
        [int]$HexLength = 64,

        [Parameter(Mandatory = $false)]
        [switch]$UpperCase
    )

    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $hashBytes = $null
        switch ($PSCmdlet.ParameterSetName) {
            'Text' {
                $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
                $hashBytes = $sha.ComputeHash($utf8NoBom.GetBytes($Text))
            }
            'Bytes' {
                if ($null -eq $Bytes) {
                    throw 'Bytes must not be null.'
                }
                $hashBytes = $sha.ComputeHash($Bytes)
            }
            'FilePath' {
                if ([string]::IsNullOrWhiteSpace($FilePath) -or (-not [System.IO.File]::Exists($FilePath))) {
                    throw "Cannot compute SHA-256: file '$FilePath' does not exist."
                }
                $fs = [System.IO.File]::Open($FilePath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::Read)
                try {
                    $hashBytes = $sha.ComputeHash($fs)
                }
                finally {
                    $fs.Dispose()
                }
            }
        }

        $fmt = if ($UpperCase) { 'X2' } else { 'x2' }
        $byteCount = [int][math]::Ceiling($HexLength / 2.0)
        $sb = New-Object System.Text.StringBuilder ($byteCount * 2)
        for ($i = 0; $i -lt $byteCount; $i++) {
            [void]$sb.Append($hashBytes[$i].ToString($fmt, [System.Globalization.CultureInfo]::InvariantCulture))
        }
        $hex = $sb.ToString()
        if ($hex.Length -gt $HexLength) {
            return $hex.Substring(0, $HexLength)
        }
        return $hex
    }
    finally {
        $sha.Dispose()
    }
}
