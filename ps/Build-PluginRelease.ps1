#Requires -Version 5.1
<#
.SYNOPSIS
    Deterministic release archive and unified SHA256SUMS.txt builder for Antigravity plugins.

.DESCRIPTION
    Validates tag/manifest version parity, stages runtime plugin files (flattening needed
    shared/ runtime helpers so unpacked release zips run standalone without git or submodules),
    emits a deterministic <plugin.json.id>-<TagName>.zip, optionally invokes -ExtraAssetsScript,
    and writes a unified SHA256SUMS.txt covering every asset in -OutputDir.
#>

[CmdletBinding(PositionalBinding = $false)]
param(
    [Parameter(Mandatory = $true)]
    [string]$RepoRoot,

    [Parameter(Mandatory = $true)]
    [string]$TagName,

    [Parameter(Mandatory = $false)]
    [string]$OutputDir = '',

    [Parameter(Mandatory = $false)]
    [string[]]$ExcludePaths = @(
        '.git',
        '.gitmodules',
        '.gitignore',
        '.github',
        'dist',
        'tests',
        'scripts',
        'eslint.config.mjs',
        'assets/*.png',
        '__pycache__',
        '*.pyc',
        '*.pyo',
        '.pytest_cache',
        '.ruff_cache',
        'node_modules',
        'TODO.md',
        '*.log',
        '*.tmp',
        '*.lock',
        'runtime.json',
        'state.json'
    ),

    [Parameter(Mandatory = $false)]
    [string]$ExtraAssetsScript = '',

    [Parameter(Mandatory = $false)]
    [hashtable]$ExtraAssetsArgs = @{},

    [Parameter(Mandatory = $false)]
    [string[]]$SharedInclude = @(),

    [Parameter(Mandatory = $false)]
    [switch]$SkipVersionCheck
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

if ($TagName -notmatch '^v(\d+\.\d+\.\d+(?:-rc\.\d+)?)$') {
    throw "Unsupported tag format '$TagName'. Expected vX.Y.Z or vX.Y.Z-rc.N."
}
$tagVersion = $Matches[1]

$resolvedRepoRoot = (Resolve-Path -LiteralPath $RepoRoot).Path.TrimEnd('\', '/')
if ([string]::IsNullOrWhiteSpace($OutputDir)) {
    $OutputDir = Join-Path $resolvedRepoRoot 'dist'
}
$outFull = [System.IO.Path]::GetFullPath($OutputDir).TrimEnd('\', '/')

$utf8Strict = New-Object System.Text.UTF8Encoding($false, $true)
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)

$pluginJsonPath = Join-Path $resolvedRepoRoot 'plugin.json'
if (-not [System.IO.File]::Exists($pluginJsonPath)) {
    throw "Missing plugin.json in '$resolvedRepoRoot'."
}
$pluginJson = ([System.IO.File]::ReadAllText($pluginJsonPath, $utf8Strict)) | ConvertFrom-Json
$pluginId = if ($pluginJson.PSObject.Properties['id'] -and -not [string]::IsNullOrWhiteSpace([string]$pluginJson.id)) {
    [string]$pluginJson.id
}
elseif ($pluginJson.PSObject.Properties['name'] -and -not [string]::IsNullOrWhiteSpace([string]$pluginJson.name)) {
    [string]$pluginJson.name
}
else {
    throw "plugin.json must define 'id' or 'name'."
}

if (-not $SkipVersionCheck) {
    $pluginVer = [string]$pluginJson.version
    if ($pluginVer -ne $tagVersion) {
        throw "Version mismatch: plugin.json.version='$pluginVer', expected '$tagVersion' for tag '$TagName'."
    }

    $sidecarsDir = Join-Path $resolvedRepoRoot 'sidecars'
    if ([System.IO.Directory]::Exists($sidecarsDir)) {
        foreach ($pkgFile in @(Get-ChildItem -LiteralPath $sidecarsDir -Filter 'package.json' -Recurse -File -ErrorAction SilentlyContinue)) {
            $pkgJson = ([System.IO.File]::ReadAllText($pkgFile.FullName, $utf8Strict)) | ConvertFrom-Json
            if ([string]$pkgJson.version -ne $tagVersion) {
                throw "Version mismatch: '$($pkgFile.FullName)' version='$($pkgJson.version)', expected '$tagVersion'."
            }
        }
    }

    $provMetaPath = Join-Path $resolvedRepoRoot 'provisioner\manifest-meta.json'
    if ([System.IO.File]::Exists($provMetaPath)) {
        $provMeta = ([System.IO.File]::ReadAllText($provMetaPath, $utf8Strict)) | ConvertFrom-Json
        if ([string]$provMeta.version -ne $tagVersion) {
            throw "Version mismatch: provisioner/manifest-meta.json version='$($provMeta.version)', expected '$tagVersion'."
        }
        if ($provMeta.PSObject.Properties['releaseTag'] -and [string]$provMeta.releaseTag -ne $TagName) {
            throw "Version mismatch: provisioner/manifest-meta.json releaseTag='$($provMeta.releaseTag)', expected '$TagName'."
        }
    }
}

function Test-ReleaseExcludedRelPath {
    param(
        [Parameter(Mandatory = $true)][string]$RelForwardPath,
        [Parameter(Mandatory = $true)][string[]]$Patterns
    )

    $segments = $RelForwardPath.Split('/')
    $fileName = $segments[$segments.Length - 1]
    foreach ($rawPat in $Patterns) {
        if ([string]::IsNullOrWhiteSpace($rawPat)) { continue }
        $pat = ($rawPat -replace '\\', '/').Trim('/')
        if ($pat.Contains('/')) {
            if ($RelForwardPath -ilike $pat -or $RelForwardPath.StartsWith(($pat + '/'), [System.StringComparison]::OrdinalIgnoreCase)) {
                return $true
            }
        }
        else {
            if ($fileName -ilike $pat) {
                return $true
            }
            foreach ($seg in $segments) {
                if ($seg -ilike $pat) {
                    return $true
                }
            }
        }
    }
    return $false
}

$normalizedSharedInclude = @(
    foreach ($rawEntry in @($SharedInclude)) {
        if ([string]::IsNullOrWhiteSpace($rawEntry)) { continue }
        foreach ($part in ($rawEntry -split '[,;\s]+')) {
            $trimmed = ($part -replace '\\', '/').Trim().TrimStart('/')
            if ($trimmed.StartsWith('shared/', [System.StringComparison]::OrdinalIgnoreCase)) {
                $trimmed = $trimmed.Substring(7)
            }
            if (-not [string]::IsNullOrWhiteSpace($trimmed)) {
                $trimmed
            }
        }
    }
)

function Test-SharedRuntimeRelPath {
    param(
        [Parameter(Mandatory = $true)][string]$RelInSharedForward,
        [Parameter(Mandatory = $false)][string[]]$ExtraIncludePatterns = @()
    )

    if ($RelInSharedForward -ieq 'LICENSE') { return $true }
    if ($RelInSharedForward -ieq 'ps/SafeDelete.ps1') { return $true }
    if ($RelInSharedForward -ieq 'ps/FileAtomic.ps1') { return $true }
    if ($RelInSharedForward -ieq 'ps/ProcessLiveness.ps1') { return $true }
    if ($RelInSharedForward -ieq 'ps/Mirror-PluginFiles.ps1') { return $true }
    if ($RelInSharedForward -ilike 'js/*.mjs') { return $true }
    if ($RelInSharedForward -ilike 'ui/*.js') { return $true }
    if ($RelInSharedForward -ilike 'ui/*.css') { return $true }

    foreach ($pat in @($ExtraIncludePatterns)) {
        if ([string]::IsNullOrWhiteSpace($pat)) { continue }
        if ($RelInSharedForward -ieq $pat -or $RelInSharedForward -ilike $pat) {
            return $true
        }
    }
    return $false
}

function Get-ValidatedZipEntryBytes {
    param(
        [Parameter(Mandatory = $true)][string]$SourcePath,
        [Parameter(Mandatory = $true)][string]$RelForwardPath
    )

    $rawBytes = [System.IO.File]::ReadAllBytes($SourcePath)
    $ext = [System.IO.Path]::GetExtension($RelForwardPath).ToLowerInvariant()
    if ($ext -eq '.ps1' -or $ext -eq '.psd1' -or $ext -eq '.psm1') {
        $hasBom = ($rawBytes.Length -ge 3 -and $rawBytes[0] -eq 0xEF -and $rawBytes[1] -eq 0xBB -and $rawBytes[2] -eq 0xBF)
        if (-not $hasBom) {
            $text = $utf8Strict.GetString($rawBytes)
            return ([System.Text.UTF8Encoding]::new($true)).GetPreamble() + $utf8NoBom.GetBytes($text)
        }
    }
    elseif ($ext -eq '.json') {
        $hasBom = ($rawBytes.Length -ge 3 -and $rawBytes[0] -eq 0xEF -and $rawBytes[1] -eq 0xBB -and $rawBytes[2] -eq 0xBF)
        if ($hasBom) {
            $payload = New-Object byte[] ($rawBytes.Length - 3)
            [Array]::Copy($rawBytes, 3, $payload, 0, $payload.Length)
            [void]$utf8Strict.GetString($payload)
            return $payload
        }
        [void]$utf8Strict.GetString($rawBytes)
    }
    return ,$rawBytes
}

if (-not [System.IO.Directory]::Exists($outFull)) {
    [void][System.IO.Directory]::CreateDirectory($outFull)
}

$zipName = "$pluginId-$TagName.zip"
$zipOutPath = Join-Path $outFull $zipName
$zipTmpPath = "$zipOutPath.tmp.$([Guid]::NewGuid().ToString('N'))"

try {
    $stagedFiles = New-Object 'System.Collections.Generic.SortedDictionary[string, string]' ([System.StringComparer]::Ordinal)

    # 1. Collect repository files (excluding shared/, tests/, dist/, .git*, screenshots, bytecode)
    $stack = New-Object 'System.Collections.Generic.Stack[System.IO.DirectoryInfo]'
    $stack.Push((New-Object System.IO.DirectoryInfo($resolvedRepoRoot)))
    while ($stack.Count -gt 0) {
        $cur = $stack.Pop()
        foreach ($sub in $cur.GetDirectories()) {
            if (($sub.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                continue
            }
            $relDir = $sub.FullName.Substring($resolvedRepoRoot.Length).TrimStart('\') -replace '\\', '/'
            if ($relDir -ieq 'shared' -or (Test-ReleaseExcludedRelPath -RelForwardPath $relDir -Patterns $ExcludePaths)) {
                continue
            }
            $stack.Push($sub)
        }
        foreach ($file in $cur.GetFiles()) {
            $relFile = $file.FullName.Substring($resolvedRepoRoot.Length).TrimStart('\') -replace '\\', '/'
            if (Test-ReleaseExcludedRelPath -RelForwardPath $relFile -Patterns $ExcludePaths) {
                continue
            }
            $stagedFiles[$relFile] = $file.FullName
        }
    }

    # 2. Flatten needed shared/ runtime files cleanly so unpacked zips run standalone
    $sharedDir = Join-Path $resolvedRepoRoot 'shared'
    if ([System.IO.Directory]::Exists($sharedDir)) {
        $sharedStack = New-Object 'System.Collections.Generic.Stack[System.IO.DirectoryInfo]'
        $sharedStack.Push((New-Object System.IO.DirectoryInfo($sharedDir)))
        while ($sharedStack.Count -gt 0) {
            $cur = $sharedStack.Pop()
            foreach ($sub in $cur.GetDirectories()) {
                if (($sub.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) { continue }
                if ($sub.Name -ieq '.git' -or $sub.Name -ieq '__pycache__' -or $sub.Name -ieq '.pytest_cache' -or $sub.Name -ieq '.ruff_cache' -or $sub.Name -ieq 'node_modules') {
                    continue
                }
                $sharedStack.Push($sub)
            }
            foreach ($file in $cur.GetFiles()) {
                if ($file.Name -ilike '*.pyc' -or $file.Name -ilike '*.pyo') { continue }
                $relInShared = $file.FullName.Substring($sharedDir.Length).TrimStart('\') -replace '\\', '/'
                if (Test-SharedRuntimeRelPath -RelInSharedForward $relInShared -ExtraIncludePatterns $normalizedSharedInclude) {
                    $stagedFiles["shared/$relInShared"] = $file.FullName
                }
            }
        }
    }

    Add-Type -AssemblyName System.IO.Compression
    Add-Type -AssemblyName System.IO.Compression.FileSystem

    $fixedTimestamp = [DateTimeOffset]::new(2026, 1, 1, 0, 0, 0, [TimeSpan]::Zero)
    $fsOut = [System.IO.File]::Open($zipTmpPath, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
    try {
        $archive = New-Object System.IO.Compression.ZipArchive($fsOut, [System.IO.Compression.ZipArchiveMode]::Create, $false)
        try {
            foreach ($kv in $stagedFiles.GetEnumerator()) {
                $entryBytes = Get-ValidatedZipEntryBytes -SourcePath $kv.Value -RelForwardPath $kv.Key
                $entry = $archive.CreateEntry($kv.Key, [System.IO.Compression.CompressionLevel]::Optimal)
                $entry.LastWriteTime = $fixedTimestamp
                $entryStream = $entry.Open()
                try {
                    if ($null -ne $entryBytes -and $entryBytes.Length -gt 0) {
                        $entryStream.Write($entryBytes, 0, $entryBytes.Length)
                    }
                }
                finally {
                    $entryStream.Dispose()
                }
            }
        }
        finally {
            $archive.Dispose()
        }
    }
    finally {
        $fsOut.Dispose()
    }

    if ([System.IO.File]::Exists($zipOutPath)) {
        [System.IO.File]::Delete($zipOutPath)
    }
    [System.IO.File]::Move($zipTmpPath, $zipOutPath)

    if (-not [string]::IsNullOrWhiteSpace($ExtraAssetsScript)) {
        $extraPath = if ([System.IO.Path]::IsPathRooted($ExtraAssetsScript)) {
            $ExtraAssetsScript
        }
        else {
            Join-Path $resolvedRepoRoot $ExtraAssetsScript
        }
        if (-not [System.IO.File]::Exists($extraPath)) {
            throw "ExtraAssetsScript not found: $extraPath"
        }
        $extraInvokeParams = @{ OutputDir = $outFull }
        foreach ($ek in $ExtraAssetsArgs.Keys) {
            $extraInvokeParams[$ek] = $ExtraAssetsArgs[$ek]
        }
        $global:LASTEXITCODE = 0
        & $extraPath @extraInvokeParams
        if ($null -ne $LASTEXITCODE -and $LASTEXITCODE -ne 0) {
            throw "ExtraAssetsScript '$extraPath' exited with code $LASTEXITCODE."
        }
    }

    # Unified SHA256SUMS.txt over EVERY non-temp release asset in OutputDir (generated last)
    $assetFiles = @(
        Get-ChildItem -LiteralPath $outFull -File |
            Where-Object { ($_.Name -ne 'SHA256SUMS.txt') -and ($_.Name -notlike '*.tmp.*') } |
            Sort-Object Name -CaseSensitive
    )
    $shaLines = New-Object System.Collections.Generic.List[string]
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        foreach ($af in $assetFiles) {
            $stream = [System.IO.File]::OpenRead($af.FullName)
            try {
                $hashBytes = $sha.ComputeHash($stream)
                $hex = ([BitConverter]::ToString($hashBytes) -replace '-', '').ToLowerInvariant()
                $shaLines.Add("$hex  $($af.Name)")
            }
            finally {
                $stream.Dispose()
            }
        }
    }
    finally {
        $sha.Dispose()
    }

    $sumsPath = Join-Path $outFull 'SHA256SUMS.txt'
    $sumsContent = if ($shaLines.Count -gt 0) { ($shaLines -join "`n") + "`n" } else { '' }
    [System.IO.File]::WriteAllText($sumsPath, $sumsContent, $utf8NoBom)

    [pscustomobject]@{
        PluginId      = $pluginId
        TagName       = $TagName
        ZipPath       = $zipOutPath
        Sha256Sums    = $sumsPath
        Assets        = @($assetFiles | ForEach-Object { $_.Name })
        EntryCount    = $stagedFiles.Count
    }
}
finally {
    if ([System.IO.File]::Exists($zipTmpPath)) {
        try { [System.IO.File]::Delete($zipTmpPath) } catch {}
    }
}
