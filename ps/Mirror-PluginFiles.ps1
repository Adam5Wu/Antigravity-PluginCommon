#Requires -Version 5.1
<#
.SYNOPSIS
    Canonical plugin bundle mirror, prune, atomic manifest writer, and layout validator.

.DESCRIPTION
    Consolidates plugin registration file-mirroring across Antigravity plugins.
    Delegates reparse-safe directory/junction deletion to SafeDelete.ps1 and ensures
    Python bytecode caches (__pycache__, *.pyc, *.pyo) are excluded during copy AND
    pruned during stale-entry cleanup.
#>

Set-StrictMode -Version Latest

. (Join-Path $PSScriptRoot 'SafeDelete.ps1')

$script:FileAtomicPath = Join-Path $PSScriptRoot 'FileAtomic.ps1'
if ((-not (Get-Command 'Write-FileAtomicUtf8' -ErrorAction SilentlyContinue)) -and [System.IO.File]::Exists($script:FileAtomicPath)) {
    . $script:FileAtomicPath
}

$script:AlwaysPruneCacheDirNames = @('__pycache__', '.pytest_cache', '.ruff_cache')
$script:AlwaysPruneCachePatterns = @('*.pyc', '*.pyo')

function Assert-SafePluginRoot {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [Alias('TargetDir')]
        [string]$PluginRoot,

        [Parameter(Mandatory = $false)]
        [string]$ExpectedPluginId = '',

        [Parameter(Mandatory = $false)]
        [switch]$AllowForce
    )

    if ([string]::IsNullOrWhiteSpace($PluginRoot)) {
        throw 'PluginRoot must not be empty or whitespace.'
    }

    $trimmed = $PluginRoot.Trim()
    if ($trimmed.StartsWith('\\') -or -not [System.IO.Path]::IsPathRooted($trimmed)) {
        throw "Unsafe PluginRoot '$PluginRoot': must be a rooted local filesystem path (UNC and relative paths are disallowed)."
    }

    $fullTarget = [System.IO.Path]::GetFullPath($trimmed).TrimEnd('\', '/')
    $pathRoot = [System.IO.Path]::GetPathRoot($fullTarget)
    if (-not [string]::IsNullOrWhiteSpace($pathRoot) -and
        $fullTarget.Equals($pathRoot.TrimEnd('\', '/'), [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "Unsafe PluginRoot '$PluginRoot': cannot target a drive root."
    }

    $forbiddenExact = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($candidate in @(
        $env:SystemRoot,
        $env:ProgramFiles,
        ${env:ProgramFiles(x86)},
        $env:ProgramData,
        $HOME,
        $env:USERPROFILE
    )) {
        if (-not [string]::IsNullOrWhiteSpace($candidate)) {
            [void]$forbiddenExact.Add([System.IO.Path]::GetFullPath($candidate).TrimEnd('\', '/'))
        }
    }
    if ($forbiddenExact.Contains($fullTarget)) {
        throw "Unsafe PluginRoot '$PluginRoot': cannot target system or user profile root directory."
    }

    if (Test-Path -LiteralPath $fullTarget) {
        $attrs = [System.IO.File]::GetAttributes($fullTarget)
        if (($attrs -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw "Unsafe PluginRoot '$PluginRoot': target directory must not be a reparse point."
        }
        if (($attrs -band [System.IO.FileAttributes]::Directory) -eq 0) {
            throw "Refusing to modify non-directory PluginRoot '$PluginRoot'."
        }
    }

    if ($AllowForce) {
        return
    }

    $defaultPluginsRoot = [System.IO.Path]::GetFullPath((Join-Path $HOME '.gemini\config\plugins')).TrimEnd('\', '/')
    if ($fullTarget.StartsWith(($defaultPluginsRoot + '\'), [System.StringComparison]::OrdinalIgnoreCase)) {
        return
    }

    if (-not (Test-Path -LiteralPath $fullTarget)) {
        return
    }

    $entries = @([System.IO.Directory]::GetFileSystemEntries($fullTarget))
    if ($entries.Count -eq 0) {
        return
    }

    $existingManifest = Join-Path $fullTarget 'plugin.json'
    if (Test-Path -LiteralPath $existingManifest -PathType Leaf) {
        try {
            $utf8Strict = New-Object System.Text.UTF8Encoding($false, $true)
            $parsedManifest = ([System.IO.File]::ReadAllText($existingManifest, $utf8Strict)) | ConvertFrom-Json
            if ($null -ne $parsedManifest) {
                $manifestId = ''
                if ($parsedManifest.PSObject.Properties['id'] -and -not [string]::IsNullOrWhiteSpace([string]$parsedManifest.id)) {
                    $manifestId = [string]$parsedManifest.id
                }
                elseif ($parsedManifest.PSObject.Properties['name'] -and -not [string]::IsNullOrWhiteSpace([string]$parsedManifest.name)) {
                    $manifestId = [string]$parsedManifest.name
                }
                if (-not [string]::IsNullOrWhiteSpace($manifestId)) {
                    if ([string]::IsNullOrWhiteSpace($ExpectedPluginId) -or
                        $manifestId.Equals($ExpectedPluginId, [System.StringComparison]::OrdinalIgnoreCase)) {
                        return
                    }
                }
            }
        }
        catch {}
    }

    $expectedDesc = if ([string]::IsNullOrWhiteSpace($ExpectedPluginId)) { 'a valid' } else { "a '$ExpectedPluginId'" }
    throw "Refusing to modify or prune non-empty directory '$PluginRoot' outside '$defaultPluginsRoot' without $expectedDesc plugin.json. Pass -Force to override."
}

function Test-ExcludedMirrorEntry {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Name,

        [Parameter(Mandatory = $false)]
        [string[]]$ExcludeNames = @(),

        [Parameter(Mandatory = $false)]
        [string[]]$ExcludePatterns = @()
    )

    foreach ($ex in @($ExcludeNames)) {
        if (-not [string]::IsNullOrEmpty($ex) -and $Name.Equals($ex, [System.StringComparison]::OrdinalIgnoreCase)) {
            return $true
        }
    }
    foreach ($pat in @($ExcludePatterns)) {
        if (-not [string]::IsNullOrEmpty($pat) -and ($Name -ilike $pat)) {
            return $true
        }
    }
    return $false
}

function Remove-EmptySubdirectoriesBottomUp {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$RootDir,

        [Parameter(Mandatory = $false)]
        [string[]]$ExcludeNames = @()
    )

    if (-not (Test-Path -LiteralPath $RootDir -PathType Container)) {
        return
    }
    $rootItem = Get-Item -LiteralPath $RootDir -Force
    if (($rootItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
        return
    }

    $dirInfo = New-Object System.IO.DirectoryInfo($RootDir)
    foreach ($sub in $dirInfo.GetDirectories()) {
        if (($sub.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
            continue
        }
        if (Test-ExcludedMirrorEntry -Name $sub.Name -ExcludeNames $ExcludeNames) {
            continue
        }
        Remove-EmptySubdirectoriesBottomUp -RootDir $sub.FullName -ExcludeNames $ExcludeNames
        try {
            $remaining = @([System.IO.Directory]::GetFileSystemEntries($sub.FullName))
            if ($remaining.Count -eq 0) {
                [System.IO.Directory]::Delete($sub.FullName, $false)
            }
        }
        catch {}
    }
}

function Remove-StaleMirrorEntries {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$DestDir,

        [Parameter(Mandatory = $true)]
        [System.Collections.Generic.HashSet[string]]$ExpectedRelPaths,

        [Parameter(Mandatory = $false)]
        [string[]]$PreserveNames = @('node_modules', '.git', 'runtime.json'),

        [Parameter(Mandatory = $false)]
        [string[]]$PreservePatterns = @('*.log')
    )

    if (-not (Test-Path -LiteralPath $DestDir -PathType Container)) {
        return 0
    }
    $destItem = Get-Item -LiteralPath $DestDir -Force
    if (($destItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
        return 0
    }

    # Never allow transient Python cache dirs/files to be accidentally preserved via PreserveNames/PreservePatterns.
    $effectivePreserveNames = @(
        foreach ($n in @($PreserveNames)) {
            if (-not [string]::IsNullOrEmpty($n) -and ($script:AlwaysPruneCacheDirNames -notcontains $n.ToLowerInvariant())) {
                $n
            }
        }
    )
    $effectivePreservePatterns = @(
        foreach ($p in @($PreservePatterns)) {
            if (-not [string]::IsNullOrEmpty($p) -and ($script:AlwaysPruneCachePatterns -notcontains $p.ToLowerInvariant())) {
                $p
            }
        }
    )

    $prunedCount = 0
    $normDest = [System.IO.Path]::GetFullPath($DestDir).TrimEnd('\', '/')
    $stack = New-Object 'System.Collections.Generic.Stack[System.IO.DirectoryInfo]'
    $stack.Push((New-Object System.IO.DirectoryInfo($normDest)))

    while ($stack.Count -gt 0) {
        $cur = $stack.Pop()
        foreach ($sub in $cur.GetDirectories()) {
            if (($sub.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                $relSub = $sub.FullName.Substring($normDest.Length).TrimStart('\')
                if (-not $ExpectedRelPaths.Contains($relSub) -and
                    -not (Test-ExcludedMirrorEntry -Name $sub.Name -ExcludeNames $effectivePreserveNames)) {
                    Remove-DirectoryReparseSafe -Path $sub.FullName
                    $prunedCount++
                }
                continue
            }
            if (Test-ExcludedMirrorEntry -Name $sub.Name -ExcludeNames $script:AlwaysPruneCacheDirNames) {
                Remove-DirectoryReparseSafe -Path $sub.FullName
                $prunedCount++
                continue
            }
            if (Test-ExcludedMirrorEntry -Name $sub.Name -ExcludeNames $effectivePreserveNames) {
                continue
            }
            $stack.Push($sub)
        }

        foreach ($file in $cur.GetFiles()) {
            $rel = $file.FullName.Substring($normDest.Length).TrimStart('\')
            if ($ExpectedRelPaths.Contains($rel)) {
                continue
            }
            if (-not (Test-ExcludedMirrorEntry -Name $file.Name -ExcludeNames $script:AlwaysPruneCacheDirNames -ExcludePatterns $script:AlwaysPruneCachePatterns)) {
                if (Test-ExcludedMirrorEntry -Name $file.Name -ExcludeNames $effectivePreserveNames -ExcludePatterns $effectivePreservePatterns) {
                    continue
                }
            }
            Remove-DirectoryReparseSafe -Path $file.FullName
            $prunedCount++
        }
    }

    Remove-EmptySubdirectoriesBottomUp -RootDir $normDest -ExcludeNames $effectivePreserveNames
    return $prunedCount
}

function Sync-PluginMirror {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$SourceDir,

        [Parameter(Mandatory = $true)]
        [string]$DestDir,

        [Parameter(Mandatory = $false)]
        [string[]]$ExcludeNames = @('.git', 'node_modules', '__pycache__', '.pytest_cache', '.ruff_cache'),

        [Parameter(Mandatory = $false)]
        [string[]]$ExcludePatterns = @('*.pyc', '*.pyo'),

        [Parameter(Mandatory = $false)]
        [string[]]$ExcludeSourceRelPaths = @(),

        [Parameter(Mandatory = $false)]
        [string[]]$PreserveDestRelPaths = @(),

        [Parameter(Mandatory = $false)]
        [string[]]$PrunePreserveNames = @('node_modules', '.git', 'runtime.json'),

        [Parameter(Mandatory = $false)]
        [string[]]$PrunePreservePatterns = @('*.log'),

        [Parameter(Mandatory = $false)]
        [switch]$Prune
    )

    $normSrc = [System.IO.Path]::GetFullPath($SourceDir).TrimEnd('\', '/')
    $normDest = [System.IO.Path]::GetFullPath($DestDir).TrimEnd('\', '/')

    if (-not (Test-Path -LiteralPath $normSrc -PathType Container)) {
        throw "Mirror source directory does not exist: '$SourceDir'"
    }

    if (Test-Path -LiteralPath $normDest) {
        $destItem = Get-Item -LiteralPath $normDest -Force
        if ((($destItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) -or (-not $destItem.PSIsContainer)) {
            Remove-DirectoryReparseSafe -Path $normDest
        }
    }
    if (-not (Test-Path -LiteralPath $normDest -PathType Container)) {
        [void][System.IO.Directory]::CreateDirectory($normDest)
    }

    $skipSrcSet = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($sr in @($ExcludeSourceRelPaths)) {
        if (-not [string]::IsNullOrWhiteSpace($sr)) {
            [void]$skipSrcSet.Add(($sr -replace '/', '\').TrimStart('\'))
        }
    }

    $expectedRelPaths = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($pr in @($PreserveDestRelPaths)) {
        if (-not [string]::IsNullOrWhiteSpace($pr)) {
            [void]$expectedRelPaths.Add(($pr -replace '/', '\').TrimStart('\'))
        }
    }

    $copiedCount = 0
    $stack = New-Object 'System.Collections.Generic.Stack[System.IO.DirectoryInfo]'
    $stack.Push((New-Object System.IO.DirectoryInfo($normSrc)))

    while ($stack.Count -gt 0) {
        $cur = $stack.Pop()
        foreach ($sub in $cur.GetDirectories()) {
            if (($sub.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                continue
            }
            if (Test-ExcludedMirrorEntry -Name $sub.Name -ExcludeNames $ExcludeNames) {
                continue
            }
            $stack.Push($sub)
        }
        foreach ($file in $cur.GetFiles()) {
            if (Test-ExcludedMirrorEntry -Name $file.Name -ExcludeNames $ExcludeNames -ExcludePatterns $ExcludePatterns) {
                continue
            }
            $rel = $file.FullName.Substring($normSrc.Length).TrimStart('\')
            if ($skipSrcSet.Contains($rel)) {
                continue
            }
            $destFile = Join-Path $normDest $rel
            $destParent = Split-Path -Parent $destFile
            if (-not [System.IO.Directory]::Exists($destParent)) {
                [void][System.IO.Directory]::CreateDirectory($destParent)
            }
            [System.IO.File]::Copy($file.FullName, $destFile, $true)
            [void]$expectedRelPaths.Add($rel)
            $copiedCount++
        }
    }

    $prunedCount = 0
    if ($Prune) {
        $prunedCount = Remove-StaleMirrorEntries `
            -DestDir $normDest `
            -ExpectedRelPaths $expectedRelPaths `
            -PreserveNames $PrunePreserveNames `
            -PreservePatterns $PrunePreservePatterns
    }

    return [pscustomobject]@{
        CopiedCount      = $copiedCount
        PrunedCount      = $prunedCount
        ExpectedRelPaths = $expectedRelPaths
    }
}

function Sync-PluginBundleFiles {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$SourceRoot,

        [Parameter(Mandatory = $true)]
        [string]$DestRoot,

        [Parameter(Mandatory = $false)]
        [string[]]$BundleFiles = @(),

        [Parameter(Mandatory = $false)]
        [string[]]$OptionalFiles = @(),

        [Parameter(Mandatory = $false)]
        [hashtable]$CopyMap = @{},

        [Parameter(Mandatory = $false)]
        [string[]]$MirrorDirs = @(),

        [Parameter(Mandatory = $false)]
        [string[]]$PruneDirs = @(),

        [Parameter(Mandatory = $false)]
        [string[]]$PreserveDestRelPaths = @(),

        [Parameter(Mandatory = $false)]
        [string[]]$ExcludeNames = @('.git', 'node_modules', '__pycache__', '.pytest_cache', '.ruff_cache'),

        [Parameter(Mandatory = $false)]
        [string[]]$ExcludePatterns = @('*.pyc', '*.pyo'),

        [Parameter(Mandatory = $false)]
        [string[]]$PrunePreserveNames = @('node_modules', '.git', 'runtime.json'),

        [Parameter(Mandatory = $false)]
        [string[]]$PrunePreservePatterns = @('*.log')
    )

    $normSrc = [System.IO.Path]::GetFullPath($SourceRoot).TrimEnd('\', '/')
    $normDest = [System.IO.Path]::GetFullPath($DestRoot).TrimEnd('\', '/')

    if (-not [System.IO.Directory]::Exists($normDest)) {
        [void][System.IO.Directory]::CreateDirectory($normDest)
    }

    $optionalSet = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($opt in @($OptionalFiles)) {
        if (-not [string]::IsNullOrWhiteSpace($opt)) {
            [void]$optionalSet.Add(($opt -replace '/', '\').TrimStart('\'))
        }
    }

    foreach ($relRaw in @($BundleFiles)) {
        if ([string]::IsNullOrWhiteSpace($relRaw)) { continue }
        $rel = ($relRaw -replace '/', '\').TrimStart('\')
        if ($optionalSet.Contains($rel)) { continue }
        $srcFile = Join-Path $normSrc $rel
        if (-not [System.IO.File]::Exists($srcFile)) {
            throw "Required plugin source file not found: $srcFile"
        }
    }

    foreach ($entry in $CopyMap.GetEnumerator()) {
        $srcRel = ([string]$entry.Value -replace '/', '\').TrimStart('\')
        $srcFile = Join-Path $normSrc $srcRel
        if (-not [System.IO.File]::Exists($srcFile)) {
            throw "Required mapped source file not found: $srcFile"
        }
    }

    $expectedAll = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($pr in @($PreserveDestRelPaths)) {
        if (-not [string]::IsNullOrWhiteSpace($pr)) {
            [void]$expectedAll.Add(($pr -replace '/', '\').TrimStart('\'))
        }
    }

    $copiedCount = 0
    foreach ($relRaw in @($BundleFiles) + @($OptionalFiles)) {
        if ([string]::IsNullOrWhiteSpace($relRaw)) { continue }
        $rel = ($relRaw -replace '/', '\').TrimStart('\')
        $srcFile = Join-Path $normSrc $rel
        if (-not [System.IO.File]::Exists($srcFile)) { continue }
        $dstFile = Join-Path $normDest $rel
        $dstParent = Split-Path -Parent $dstFile
        if (-not [System.IO.Directory]::Exists($dstParent)) {
            [void][System.IO.Directory]::CreateDirectory($dstParent)
        }
        [System.IO.File]::Copy($srcFile, $dstFile, $true)
        if ($expectedAll.Add($rel)) { $copiedCount++ }
    }

    foreach ($entry in $CopyMap.GetEnumerator()) {
        $dstRel = ([string]$entry.Key -replace '/', '\').TrimStart('\')
        $srcRel = ([string]$entry.Value -replace '/', '\').TrimStart('\')
        $srcFile = Join-Path $normSrc $srcRel
        $dstFile = Join-Path $normDest $dstRel
        $dstParent = Split-Path -Parent $dstFile
        if (-not [System.IO.Directory]::Exists($dstParent)) {
            [void][System.IO.Directory]::CreateDirectory($dstParent)
        }
        [System.IO.File]::Copy($srcFile, $dstFile, $true)
        if ($expectedAll.Add($dstRel)) { $copiedCount++ }
    }

    foreach ($dirRelRaw in @($MirrorDirs)) {
        if ([string]::IsNullOrWhiteSpace($dirRelRaw)) { continue }
        $dirRel = ($dirRelRaw -replace '/', '\').Trim('\')
        $srcSub = Join-Path $normSrc $dirRel
        $dstSub = Join-Path $normDest $dirRel
        if (-not [System.IO.Directory]::Exists($srcSub)) { continue }
        $syncRes = Sync-PluginMirror `
            -SourceDir $srcSub `
            -DestDir $dstSub `
            -ExcludeNames $ExcludeNames `
            -ExcludePatterns $ExcludePatterns
        $copiedCount += $syncRes.CopiedCount
        foreach ($subRel in $syncRes.ExpectedRelPaths) {
            [void]$expectedAll.Add((Join-Path $dirRel $subRel))
        }
    }

    $prunedCount = 0
    foreach ($optRel in $optionalSet) {
        if ($expectedAll.Contains($optRel)) {
            continue
        }
        $optDst = Join-Path $normDest $optRel
        if (-not (Test-Path -LiteralPath $optDst)) {
            continue
        }
        $optAttrs = [System.IO.File]::GetAttributes($optDst)
        if ((($optAttrs -band [System.IO.FileAttributes]::Directory) -ne 0) -or
            (($optAttrs -band [System.IO.FileAttributes]::ReparsePoint) -ne 0)) {
            Remove-DirectoryReparseSafe -Path $optDst
        }
        else {
            [System.IO.File]::Delete($optDst)
        }
        $prunedCount++
    }

    foreach ($pruneRelRaw in @($PruneDirs)) {
        if ([string]::IsNullOrWhiteSpace($pruneRelRaw)) { continue }
        $pruneRel = ($pruneRelRaw -replace '/', '\').Trim('\')
        $pruneFull = Join-Path $normDest $pruneRel
        if (-not [System.IO.Directory]::Exists($pruneFull)) { continue }

        $prefix = $pruneRel + '\'
        $subExpected = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
        foreach ($exp in $expectedAll) {
            if ($exp.StartsWith($prefix, [System.StringComparison]::OrdinalIgnoreCase)) {
                [void]$subExpected.Add($exp.Substring($prefix.Length))
            }
        }

        $prunedCount += Remove-StaleMirrorEntries `
            -DestDir $pruneFull `
            -ExpectedRelPaths $subExpected `
            -PreserveNames $PrunePreserveNames `
            -PreservePatterns $PrunePreservePatterns

        if ((Test-Path -LiteralPath $pruneFull -PathType Container)) {
            $rem = @([System.IO.Directory]::GetFileSystemEntries($pruneFull))
            if ($rem.Count -eq 0) {
                Remove-DirectoryReparseSafe -Path $pruneFull
            }
        }
    }

    return [pscustomobject]@{
        CopiedCount      = $copiedCount
        PrunedCount      = $prunedCount
        ExpectedRelPaths = $expectedAll
    }
}

function Test-PluginRegisteredLayout {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$PluginRoot,

        [Parameter(Mandatory = $false)]
        [string[]]$RequiredRelPaths = @(),

        [Parameter(Mandatory = $false)]
        [string[]]$ForbiddenRelPaths = @(),

        [Parameter(Mandatory = $false)]
        [switch]$AllowPyCache,

        [Parameter(Mandatory = $false)]
        [switch]$ThrowOnFailure
    )

    $normRoot = [System.IO.Path]::GetFullPath($PluginRoot).TrimEnd('\', '/')
    $missing = New-Object System.Collections.Generic.List[string]
    $forbidden = New-Object System.Collections.Generic.List[string]
    $pyArtifacts = New-Object System.Collections.Generic.List[string]

    if (-not [System.IO.Directory]::Exists($normRoot)) {
        if ($ThrowOnFailure) {
            throw "Registered plugin root does not exist: '$PluginRoot'"
        }
        return $false
    }

    foreach ($req in @($RequiredRelPaths)) {
        if ([string]::IsNullOrWhiteSpace($req)) { continue }
        $rel = ($req -replace '/', '\').TrimStart('\')
        $full = Join-Path $normRoot $rel
        if (-not [System.IO.File]::Exists($full)) {
            $missing.Add($rel)
        }
    }

    foreach ($forb in @($ForbiddenRelPaths)) {
        if ([string]::IsNullOrWhiteSpace($forb)) { continue }
        $rel = ($forb -replace '/', '\').TrimStart('\')
        $full = Join-Path $normRoot $rel
        if ((Test-Path -LiteralPath $full)) {
            $forbidden.Add($rel)
        }
    }

    if (-not $AllowPyCache) {
        $stack = New-Object 'System.Collections.Generic.Stack[System.IO.DirectoryInfo]'
        $stack.Push((New-Object System.IO.DirectoryInfo($normRoot)))
        while ($stack.Count -gt 0) {
            $cur = $stack.Pop()
            foreach ($sub in $cur.GetDirectories()) {
                if (($sub.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                    continue
                }
                if (Test-ExcludedMirrorEntry -Name $sub.Name -ExcludeNames $script:AlwaysPruneCacheDirNames) {
                    $pyArtifacts.Add($sub.FullName.Substring($normRoot.Length).TrimStart('\'))
                    continue
                }
                $stack.Push($sub)
            }
            foreach ($file in $cur.GetFiles()) {
                if (Test-ExcludedMirrorEntry -Name $file.Name -ExcludePatterns $script:AlwaysPruneCachePatterns) {
                    $pyArtifacts.Add($file.FullName.Substring($normRoot.Length).TrimStart('\'))
                }
            }
        }
    }

    $valid = ($missing.Count -eq 0 -and $forbidden.Count -eq 0 -and $pyArtifacts.Count -eq 0)
    if ((-not $valid) -and $ThrowOnFailure) {
        $parts = New-Object System.Collections.Generic.List[string]
        if ($missing.Count -gt 0) { $parts.Add("missing=[$($missing -join ', ')]") }
        if ($forbidden.Count -gt 0) { $parts.Add("forbidden=[$($forbidden -join ', ')]") }
        if ($pyArtifacts.Count -gt 0) { $parts.Add("pyArtifacts=[$($pyArtifacts -join ', ')]") }
        throw "Plugin layout validation failed for '$PluginRoot': $($parts -join '; ')"
    }

    return $valid
}

function Write-TextAtomicUtf8NoBom {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path,

        [Parameter(Mandatory = $true)]
        [AllowEmptyString()]
        [string]$Content
    )

    Write-FileAtomicUtf8 -Path $Path -Content $Content -EnsureParentDir
}

function Write-RegisteredSidecarManifest {
    [CmdletBinding(PositionalBinding = $false)]
    param(
        [Parameter(Mandatory = $true)]
        [Alias('SourceManifestPath')]
        [string]$SourcePath,

        [Parameter(Mandatory = $true)]
        [Alias('DestManifestPath')]
        [string]$DestPath,

        [Parameter(Mandatory = $true)]
        [string[]]$CommandArgs,

        [Parameter(Mandatory = $false)]
        [hashtable]$SetEnv = @{},

        [Parameter(Mandatory = $false)]
        [string[]]$RemoveEnvKeys = @(),

        [Parameter(Mandatory = $false)]
        [string[]]$RemoveEnvPrefixes = @(),

        [Parameter(Mandatory = $false)]
        [string]$SyncTimestampEnvVar = '',

        [Parameter(Mandatory = $false)]
        [ValidateRange(2, 32)]
        [int]$JsonDepth = 8,

        [Parameter(Mandatory = $false)]
        [switch]$PassThru
    )

    if (-not [System.IO.File]::Exists($SourcePath)) {
        throw "Source sidecar manifest not found: '$SourcePath'"
    }

    $utf8Strict = New-Object System.Text.UTF8Encoding($false, $true)
    $rawText = [System.IO.File]::ReadAllText($SourcePath, $utf8Strict)
    if ([string]::IsNullOrWhiteSpace($rawText)) {
        throw "Source sidecar manifest is empty: '$SourcePath'"
    }
    $template = $rawText | ConvertFrom-Json
    if ($null -eq $template) {
        throw "Parsed null JSON from sidecar manifest '$SourcePath'"
    }

    $removeSet = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($rk in @($RemoveEnvKeys)) {
        if (-not [string]::IsNullOrWhiteSpace($rk)) {
            [void]$removeSet.Add($rk.Trim())
        }
    }

    $sidecarEnv = [ordered]@{}
    if ($template.PSObject.Properties['env'] -and $null -ne $template.env) {
        foreach ($ep in $template.env.PSObject.Properties) {
            $name = [string]$ep.Name
            if ($removeSet.Contains($name)) {
                continue
            }
            $skipPrefix = $false
            foreach ($pfx in @($RemoveEnvPrefixes)) {
                if (-not [string]::IsNullOrEmpty($pfx) -and $name.StartsWith($pfx, [System.StringComparison]::OrdinalIgnoreCase)) {
                    $skipPrefix = $true
                    break
                }
            }
            if ($skipPrefix) {
                continue
            }
            $sidecarEnv[$name] = $ep.Value
        }
    }

    foreach ($k in $SetEnv.Keys) {
        $keyStr = [string]$k
        if ($null -eq $SetEnv[$k]) {
            if ($sidecarEnv.Contains($keyStr)) {
                $sidecarEnv.Remove($keyStr)
            }
        }
        else {
            $sidecarEnv[$keyStr] = $SetEnv[$k]
        }
    }

    if (-not [string]::IsNullOrWhiteSpace($SyncTimestampEnvVar)) {
        $sidecarEnv[$SyncTimestampEnvVar] = [DateTime]::UtcNow.ToString('o')
    }

    $extraProps = [ordered]@{}
    foreach ($prop in $template.PSObject.Properties) {
        if ($prop.Name -in @('command', 'args', 'restart_policy', 'env')) {
            continue
        }
        $extraProps[$prop.Name] = $prop.Value
    }

    $ordered = [ordered]@{}
    $ordered['command'] = if ($template.PSObject.Properties['command'] -and -not [string]::IsNullOrWhiteSpace([string]$template.command)) {
        [string]$template.command
    }
    else {
        'node'
    }
    $ordered['args'] = [string[]]@($CommandArgs)
    $ordered['restart_policy'] = if ($template.PSObject.Properties['restart_policy'] -and -not [string]::IsNullOrWhiteSpace([string]$template.restart_policy)) {
        [string]$template.restart_policy
    }
    else {
        'always'
    }
    $ordered['env'] = $sidecarEnv
    foreach ($ek in $extraProps.Keys) {
        $ordered[$ek] = $extraProps[$ek]
    }

    $jsonOut = ($ordered | ConvertTo-Json -Depth $JsonDepth) + "`n"
    Write-TextAtomicUtf8NoBom -Path $DestPath -Content $jsonOut

    if ($PassThru) {
        return $ordered
    }
}
