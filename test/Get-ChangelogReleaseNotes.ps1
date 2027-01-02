#Requires -Version 5.1
<#
.SYNOPSIS
    Extracts release notes for a specific SemVer release heading from CHANGELOG.md.
#>
[CmdletBinding(PositionalBinding = $false)]
param(
    [Parameter(Mandatory = $true)]
    [string]$ChangelogPath,

    [Parameter(Mandatory = $true)]
    [string]$Version,

    [Parameter(Mandatory = $true)]
    [string]$OutputPath
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

if ($Version -notmatch '^\d+\.\d+\.\d+(?:-rc\.\d+)?$') {
    throw "Unsupported version '$Version'. Expected X.Y.Z or X.Y.Z-rc.N."
}

if (-not [System.IO.File]::Exists($ChangelogPath)) {
    throw "CHANGELOG.md not found: '$ChangelogPath'"
}

$rawBytes = [System.IO.File]::ReadAllBytes($ChangelogPath)
if ($rawBytes.Length -ge 3 -and $rawBytes[0] -eq 0xEF -and $rawBytes[1] -eq 0xBB -and $rawBytes[2] -eq 0xBF) {
    throw "CHANGELOG.md must not contain a UTF-8 BOM: '$ChangelogPath'"
}

$utf8Strict = New-Object System.Text.UTF8Encoding($false, $true)
$text = $utf8Strict.GetString($rawBytes)

if ($text -match '(?m)^## \[Unreleased\]') {
    throw "CHANGELOG.md must not contain an '## [Unreleased]' heading when extracting release notes."
}

$headingPattern = '(?m)^## \[' + [regex]::Escape($Version) + '\](?:\s+-\s+\d{4}-\d{2}-\d{2})?[ \t]*\r?$'
$headingMatch = [regex]::Match($text, $headingPattern)
if (-not $headingMatch.Success) {
    throw "CHANGELOG.md does not contain a matching '## [$Version]' release heading."
}

$afterHeading = $text.Substring($headingMatch.Index + $headingMatch.Length)
$nextHeading = [regex]::Match($afterHeading, '(?m)^## \[')
$rawSection = if ($nextHeading.Success) { $afterHeading.Substring(0, $nextHeading.Index) } else { $afterHeading }

$lines = New-Object System.Collections.Generic.List[string]
foreach ($ln in ($rawSection -split '\r?\n')) {
    $lines.Add($ln)
}

while ($lines.Count -gt 0 -and [string]::IsNullOrWhiteSpace($lines[0])) {
    $lines.RemoveAt(0)
}
while ($lines.Count -gt 0 -and ([string]::IsNullOrWhiteSpace($lines[$lines.Count - 1]) -or $lines[$lines.Count - 1].Trim() -eq '---')) {
    $lines.RemoveAt($lines.Count - 1)
}

if ($lines.Count -eq 0) {
    throw "CHANGELOG.md section '## [$Version]' has no release notes body."
}

$outFull = [System.IO.Path]::GetFullPath($OutputPath)
$outDir = Split-Path -Parent $outFull
if (-not [string]::IsNullOrWhiteSpace($outDir) -and -not [System.IO.Directory]::Exists($outDir)) {
    [void][System.IO.Directory]::CreateDirectory($outDir)
}

$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$notesText = ($lines.ToArray() -join "`n") + "`n"
[System.IO.File]::WriteAllText($outFull, $notesText, $utf8NoBom)
