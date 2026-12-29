#Requires -Version 5.1
<#
.SYNOPSIS
    Atomic UTF-8 (without BOM) file writer with Windows file-lock retry semantics.
#>

Set-StrictMode -Version Latest

function Write-FileAtomicUtf8 {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path,

        [Parameter(Mandatory = $true)]
        [AllowEmptyString()]
        [string]$Content,

        [Parameter(Mandatory = $false)]
        [switch]$EnsureParentDir
    )

    $fullPath = [System.IO.Path]::GetFullPath($Path)
    if ($EnsureParentDir) {
        $parentDir = [System.IO.Path]::GetDirectoryName($fullPath)
        if (-not [string]::IsNullOrWhiteSpace($parentDir) -and (-not [System.IO.Directory]::Exists($parentDir))) {
            [void][System.IO.Directory]::CreateDirectory($parentDir)
        }
    }

    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    $tmpPath = "$fullPath.tmp.$PID.$([Guid]::NewGuid().ToString('N'))"

    try {
        [System.IO.File]::WriteAllText($tmpPath, $Content, $utf8NoBom)

        $maxAttempts = 8
        $lastErr = $null
        for ($attempt = 1; $attempt -le $maxAttempts; $attempt++) {
            try {
                if ([System.IO.File]::Exists($fullPath)) {
                    [System.IO.File]::Replace($tmpPath, $fullPath, [NullString]::Value)
                }
                else {
                    [System.IO.File]::Move($tmpPath, $fullPath)
                }
                $lastErr = $null
                break
            }
            catch {
                $lastErr = $_
                if ($attempt -lt $maxAttempts) {
                    Start-Sleep -Milliseconds (25 * $attempt)
                }
            }
        }

        if ($null -ne $lastErr) {
            throw $lastErr
        }
    }
    finally {
        if ([System.IO.File]::Exists($tmpPath)) {
            try {
                [System.IO.File]::Delete($tmpPath)
            }
            catch {}
        }
    }
}
