#Requires -Version 5.1
<#
.SYNOPSIS
    Shared repository encoding, syntax, manifest parity, and DOCS_STYLE.md verification gate.
#>
[CmdletBinding(PositionalBinding = $false)]
param(
    [Parameter(Mandatory = $false)]
    [string]$RepoRoot = '.',

    [Parameter(Mandatory = $false)]
    [string]$ExpectedPluginId = '',

    [Parameter(Mandatory = $false)]
    [string[]]$ExtraForbiddenDocTokens = @(),

    [Parameter(Mandatory = $false)]
    [string[]]$ExtraBomExtensions = @('.cs'),

    [Parameter(Mandatory = $false)]
    [switch]$RequirePluginManifest,

    [Parameter(Mandatory = $false)]
    [switch]$RequireReadmeSkeleton,

    [Parameter(Mandatory = $false)]
    [switch]$IncludeShared,

    [Parameter(Mandatory = $false)]
    [switch]$SkipNodeCheck,

    [Parameter(Mandatory = $false)]
    [switch]$SkipPythonCheck,

    [Parameter(Mandatory = $false)]
    [switch]$SkipDocsCheck,

    [Parameter(Mandatory = $false)]
    [switch]$CheckRelativeLinksOnly,

    [Parameter(Mandatory = $false)]
    [switch]$ReleaseReady,

    [Parameter(Mandatory = $false)]
    [switch]$Quiet
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestCliResolvers.ps1')
. (Join-Path $PSScriptRoot 'ProcessCapture.ps1')

$resolvedRoot = (Resolve-Path -LiteralPath $RepoRoot).Path.TrimEnd('\', '/')
$rootFullInput = if ($resolvedRoot -match '^[A-Za-z]:$') { "$resolvedRoot\" } else { $resolvedRoot }
$resolvedRootPrefix = [System.IO.Path]::GetFullPath($rootFullInput).TrimEnd('\', '/') + '\'
$utf8Strict = New-Object System.Text.UTF8Encoding($false, $true)
$errors = New-Object System.Collections.Generic.List[string]

$excludeDirPattern = if ($IncludeShared) {
    '(^|\\)(\.git|dist|node_modules|__pycache__|\.pytest_cache|\.ruff_cache)(\\|$)'
}
else {
    '(^|\\)(\.git|dist|node_modules|__pycache__|\.pytest_cache|\.ruff_cache|shared)(\\|$)'
}

$allFiles = @(
    Get-ChildItem -LiteralPath $resolvedRoot -Recurse -File -Force | Where-Object {
        $rel = $_.FullName.Substring($resolvedRoot.Length).TrimStart('\')
        $rel -notmatch $excludeDirPattern
    }
)

if ($allFiles.Count -eq 0) {
    throw "No files discovered under '$resolvedRoot'."
}

$bomExtensions = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
foreach ($ext in @('.ps1', '.psd1', '.psm1')) { [void]$bomExtensions.Add($ext) }
foreach ($ext in @($ExtraBomExtensions)) {
    if (-not [string]::IsNullOrWhiteSpace($ext)) {
        $normExt = if ($ext.StartsWith('.')) { $ext } else { ".$ext" }
        [void]$bomExtensions.Add($normExt)
    }
}

$noBomExtensions = @('.md', '.json', '.mjs', '.js', '.py', '.yml', '.yaml', '.toml', '.svg', '.css', '.html', '.txt')
$noBomExactNames = @('.gitignore', '.gitmodules', 'LICENSE')

$checkedCount = 0
$mdFiles = New-Object System.Collections.Generic.List[object]
$jsonMap = @{}
$jsFiles = New-Object System.Collections.Generic.List[string]
$pyFiles = New-Object System.Collections.Generic.List[string]

foreach ($f in $allFiles) {
    $rel = $f.FullName.Substring($resolvedRoot.Length).TrimStart('\')
    $ext = $f.Extension.ToLowerInvariant()
    if ($CheckRelativeLinksOnly) {
        if ($ext -ne '.md') {
            continue
        }
        $checkedCount++
        $bytes = [System.IO.File]::ReadAllBytes($f.FullName)
        $hasBom = ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF)
        try {
            if ($hasBom) {
                $payload = New-Object byte[] ($bytes.Length - 3)
                [Array]::Copy($bytes, 3, $payload, 0, $payload.Length)
                $text = $utf8Strict.GetString($payload)
            }
            else {
                $text = $utf8Strict.GetString($bytes)
            }
            $mdFiles.Add([pscustomobject]@{
                Rel      = $rel
                FullName = $f.FullName
                Text     = $text
            })
        }
        catch {
            $errors.Add("${rel}: $($_.Exception.Message)")
        }
        continue
    }

    $isBomReq = $bomExtensions.Contains($ext)
    $isNoBomReq = ($noBomExtensions -contains $ext) -or ($noBomExactNames -contains $f.Name)
    if (-not $isBomReq -and -not $isNoBomReq) {
        continue
    }

    $checkedCount++
    $bytes = [System.IO.File]::ReadAllBytes($f.FullName)
    $hasBom = ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF)

    if ($isBomReq) {
        if (-not $hasBom) {
            $errors.Add("${rel}: expected UTF-8 BOM")
        }
        else {
            $payload = New-Object byte[] ($bytes.Length - 3)
            [Array]::Copy($bytes, 3, $payload, 0, $payload.Length)
            try { [void]$utf8Strict.GetString($payload) } catch { $errors.Add("${rel}: invalid UTF-8") }
        }

        if ($ext -in @('.ps1', '.psd1', '.psm1')) {
            $parseErrors = $null
            $tokens = $null
            [void][System.Management.Automation.Language.Parser]::ParseFile($f.FullName, [ref]$tokens, [ref]$parseErrors)
            if ($null -ne $parseErrors -and $parseErrors.Count -gt 0) {
                foreach ($pe in $parseErrors) {
                    $errors.Add("${rel}:$($pe.Extent.StartLineNumber): $($pe.Message)")
                }
            }
        }
    }
    else {
        if ($hasBom) {
            $errors.Add("${rel}: unexpected UTF-8 BOM")
        }
        try {
            $text = $utf8Strict.GetString($bytes)
            if ($ext -eq '.json') {
                $parsed = $text | ConvertFrom-Json
                if ($null -eq $parsed) {
                    $errors.Add("${rel}: parsed null JSON")
                }
                else {
                    $jsonMap[$rel.ToLowerInvariant()] = $parsed
                }
            }
            elseif ($ext -eq '.md') {
                $mdFiles.Add([pscustomobject]@{
                    Rel      = $rel
                    FullName = $f.FullName
                    Text     = $text
                })
            }
            elseif ($ext -in @('.mjs', '.js')) {
                $jsFiles.Add($f.FullName)
            }
            elseif ($ext -eq '.py') {
                $pyFiles.Add($f.FullName)
            }
        }
        catch {
            $errors.Add("${rel}: $($_.Exception.Message)")
        }
    }
}

# Manifest & version parity checks
$hasPluginJson = $jsonMap.ContainsKey('plugin.json')
if (-not $CheckRelativeLinksOnly -and ($RequirePluginManifest -or $hasPluginJson)) {
    if (-not $hasPluginJson) {
        $errors.Add('Missing plugin.json')
    }
    else {
        $pluginJson = $jsonMap['plugin.json']
        $pluginId = if ($pluginJson.PSObject.Properties['id'] -and -not [string]::IsNullOrWhiteSpace([string]$pluginJson.id)) {
            [string]$pluginJson.id
        }
        elseif ($pluginJson.PSObject.Properties['name'] -and -not [string]::IsNullOrWhiteSpace([string]$pluginJson.name)) {
            [string]$pluginJson.name
        }
        else {
            ''
        }
        if ([string]::IsNullOrWhiteSpace($pluginId)) {
            $errors.Add('plugin.json missing id/name')
        }
        elseif (-not [string]::IsNullOrWhiteSpace($ExpectedPluginId) -and $pluginId -ne $ExpectedPluginId) {
            $errors.Add("plugin.json id/name expected '$ExpectedPluginId', got '$pluginId'")
        }

        $pluginVer = if ($pluginJson.PSObject.Properties['version']) { [string]$pluginJson.version } else { '' }
        if ([string]::IsNullOrWhiteSpace($pluginVer)) {
            $errors.Add('plugin.json missing non-empty version')
        }

        foreach ($jk in $jsonMap.Keys) {
            if ($jk -match '^sidecars\\[^\\]+\\package\.json$') {
                $pkgJson = $jsonMap[$jk]
                $pkgVer = if ($pkgJson.PSObject.Properties['version']) { [string]$pkgJson.version } else { '' }
                if ([string]::IsNullOrWhiteSpace($pkgVer)) {
                    $errors.Add("${jk}: missing non-empty version")
                }
                elseif (-not [string]::IsNullOrWhiteSpace($pluginVer) -and $pkgVer -cne $pluginVer) {
                    $errors.Add("${jk}: version '$pkgVer' does not match plugin.json version '$pluginVer'")
                }
                if ($pkgJson.PSObject.Properties['type'] -and [string]$pkgJson.type -ne 'module') {
                    $errors.Add("${jk}: type expected 'module', got '$($pkgJson.type)'")
                }
            }
            elseif ($jk -match '^sidecars\\[^\\]+\\sidecar\.json$') {
                $scJson = $jsonMap[$jk]
                if ($scJson.PSObject.Properties['version']) {
                    $errors.Add("${jk}: sidecar.json must not declare a version field")
                }
                if (-not $scJson.PSObject.Properties['command'] -or [string]::IsNullOrWhiteSpace([string]$scJson.command)) {
                    $errors.Add("${jk}: missing command")
                }
                if (-not $scJson.PSObject.Properties['args'] -or @($scJson.args).Count -eq 0) {
                    $errors.Add("${jk}: missing non-empty args")
                }
                if (-not $scJson.PSObject.Properties['restart_policy'] -or [string]::IsNullOrWhiteSpace([string]$scJson.restart_policy)) {
                    $errors.Add("${jk}: missing restart_policy")
                }
                $views = @(
                    if ($scJson.PSObject.Properties['ui_config'] -and $null -ne $scJson.ui_config -and $scJson.ui_config.PSObject.Properties['views']) {
                        $scJson.ui_config.views
                    }
                )
                if ($views.Count -eq 0 -or (-not $views[0].PSObject.Properties['entrypoint']) -or [string]::IsNullOrWhiteSpace([string]$views[0].entrypoint)) {
                    $errors.Add("${jk}: missing ui_config.views[0].entrypoint")
                }
            }
        }
    }
}

# JS/MJS syntax check via single Node invocation (checkSyntax.mjs)
if (-not $CheckRelativeLinksOnly -and -not $SkipNodeCheck -and $jsFiles.Count -gt 0) {
    $checkSyntaxScript = Join-Path $PSScriptRoot 'checkSyntax.mjs'
    if (-not [System.IO.File]::Exists($checkSyntaxScript)) {
        $errors.Add("Missing checkSyntax.mjs at '$checkSyntaxScript'")
    }
    else {
        $nodeExe = Resolve-AgyNodeCommand -AllowSystemNodeFallback
        $launch = Resolve-NodeLaunchSpec -NodePath $nodeExe
        $jsListJson = ConvertTo-Json -InputObject @($jsFiles.ToArray()) -Compress
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        $capRes = if ($launch.UseCmd) {
            Invoke-AgyCapturedProcess `
                -FilePath 'cmd.exe' `
                -RawArguments ("/d /c `"`"$($launch.CmdPath)`" `"$checkSyntaxScript`" --stdin --json`"") `
                -Environment $launch.Env `
                -StdIn $jsListJson `
                -OutputEncoding $utf8NoBom
        }
        else {
            Invoke-AgyCapturedProcess `
                -FilePath $launch.FilePath `
                -Arguments @($checkSyntaxScript, '--stdin', '--json') `
                -Environment $launch.Env `
                -StdIn $jsListJson `
                -OutputEncoding $utf8NoBom
        }
        if ($capRes.TimedOut -or $capRes.ExitCode -ne 0) {
            $stdOut = $capRes.Stdout
            $stdErr = $capRes.Stderr
            $parsedErrs = $null
            try { $parsedErrs = $stdOut | ConvertFrom-Json } catch {}
            if ($null -ne $parsedErrs) {
                foreach ($pe in @($parsedErrs)) {
                    $errors.Add("node --check failed for '$($pe.file)' (exit $($pe.code)): $($pe.error)")
                }
            }
            else {
                $errors.Add("checkSyntax.mjs failed (exit $($capRes.ExitCode)): $stdErr $stdOut")
            }
        }
    }
}

# Batched Python py_compile check (zero __pycache__ left in repo)
if (-not $CheckRelativeLinksOnly -and -not $SkipPythonCheck -and $pyFiles.Count -gt 0) {
    $pyExe = Resolve-PythonToolCommand
    $tempPycDir = Join-Path ([System.IO.Path]::GetTempPath()) ('agy_pyc_' + [Guid]::NewGuid().ToString('N'))
    [void][System.IO.Directory]::CreateDirectory($tempPycDir)
    try {
        $pyScript = 'import os, py_compile, sys; out_dir = sys.argv[1]; [py_compile.compile(p, cfile=os.path.join(out_dir, str(i) + ''.pyc''), doraise=True) for i, p in enumerate(sys.argv[2:])]'
        $prevEap = $ErrorActionPreference
        try {
            $ErrorActionPreference = 'Continue'
            $pyArgs = @('-B', '-c', $pyScript, $tempPycDir) + @($pyFiles.ToArray())
            $pyOut = & $pyExe @pyArgs 2>&1
            $pyEc = if ($null -ne $LASTEXITCODE) { [int]$LASTEXITCODE } else { 0 }
        }
        finally {
            $ErrorActionPreference = $prevEap
        }
        if ($pyEc -ne 0) {
            $errors.Add("py_compile failed (exit $pyEc): $($pyOut | Out-String)")
        }
    }
    finally {
        if ([System.IO.Directory]::Exists($tempPycDir)) {
            try { [System.IO.Directory]::Delete($tempPycDir, $true) } catch {}
        }
    }
}

# DOCS_STYLE.md hygiene checks
if (-not $SkipDocsCheck) {
    $extraTokens = New-Object System.Collections.Generic.List[string]
    $userPathPattern = '(?i)(?:\b[A-Za-z]:[/\\]Users[/\\](?!<|\{|Public\b|Default\b)[A-Za-z0-9._-]+[/\\]|(?<![A-Za-z0-9_])/(?:Users|home)/(?!<|\{)[A-Za-z0-9._-]+/)'
    $timingClaimPattern = '(?i)(?:(?:typically|usually|normally|roughly|about|approx\.?|approximately)\s+(?:finishes|takes|completes|runs)\s+in\s+~?\d+|(?:finishes|completes)\s+in\s+~\d+(?:\s*[-–—]\s*\d+)?\s*(?:s|sec|secs|seconds|min|mins|minutes)\b)'
    if (-not $CheckRelativeLinksOnly) {
        foreach ($rawTok in @($ExtraForbiddenDocTokens)) {
            if ([string]::IsNullOrWhiteSpace($rawTok)) { continue }
            foreach ($part in ($rawTok -split '[,;\r\n]+')) {
                $trimmed = $part.Trim()
                if (-not [string]::IsNullOrWhiteSpace($trimmed)) {
                    $extraTokens.Add($trimmed)
                }
            }
        }
    }

    $validateRelTarget = {
        param(
            [string]$DocRel,
            [string]$DocDir,
            [string]$RawTarget,
            [bool]$RequireFile
        )
        if ([string]::IsNullOrWhiteSpace($RawTarget)) { return }
        if ($RawTarget.StartsWith('#') -or $RawTarget -match '^(?:https?|mailto|file|data|sidecar):') { return }
        $pathOnly = ($RawTarget -split '[?#]', 2)[0]
        if ([string]::IsNullOrWhiteSpace($pathOnly)) { return }
        $decoded = $null
        $resolvedTarget = $null
        try {
            $decoded = [System.Uri]::UnescapeDataString($pathOnly) -replace '/', '\'
            if ([System.IO.Path]::IsPathRooted($decoded)) {
                $errors.Add("${DocRel}: relative link '$RawTarget' escapes bundle root '$resolvedRoot'")
                return
            }
            $resolvedTarget = [System.IO.Path]::GetFullPath((Join-Path $DocDir $decoded))
        }
        catch {
            $errors.Add("${DocRel}: invalid relative link '$RawTarget' ($($_.Exception.Message))")
            return
        }
        $inRoot = $resolvedTarget.Equals($resolvedRoot, [System.StringComparison]::OrdinalIgnoreCase) -or $resolvedTarget.StartsWith($resolvedRootPrefix, [System.StringComparison]::OrdinalIgnoreCase)
        if (-not $inRoot) {
            $errors.Add("${DocRel}: relative link '$RawTarget' escapes bundle root '$resolvedRoot'")
            return
        }
        $exists = if ($RequireFile) {
            [System.IO.File]::Exists($resolvedTarget)
        }
        else {
            [System.IO.File]::Exists($resolvedTarget) -or [System.IO.Directory]::Exists($resolvedTarget)
        }
        if (-not $exists) {
            $errors.Add("${DocRel}: broken relative link '$RawTarget'")
        }
    }

    foreach ($mf in $mdFiles) {
        $noCodeBlocks = [regex]::Replace($mf.Text, '```[\s\S]*?```', ' ')
        $noFrontmatter = [regex]::Replace($noCodeBlocks, '\A---[\s\S]*?---\s*', ' ')

        if (-not $CheckRelativeLinksOnly) {
            foreach ($tok in $extraTokens) {
                if ($mf.Text.IndexOf($tok, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) {
                    $errors.Add("$($mf.Rel): contains forbidden token '$tok'")
                }
            }

            if ($mf.Text -match $userPathPattern) {
                $errors.Add("$($mf.Rel): contains hardcoded machine user path '$($Matches[0])'")
            }
            if ($mf.Text -match $timingClaimPattern) {
                $errors.Add("$($mf.Rel): contains stale runtime timing claim '$($Matches[0])'")
            }

            $proseOnly = [regex]::Replace($noFrontmatter, '(?m)^[ \t]*\|.*\|[ \t]*\r?$', ' ')
            $codeSpans = @([regex]::Matches($proseOnly, '`[^`]+`'))
            $plainProse = [regex]::Replace($proseOnly, '`[^`]+`', ' word ')
            $plainProse = [regex]::Replace($plainProse, '\[([^\]]+)\]\([^)]+\)', '$1')
            $words = @([regex]::Matches($plainProse, '\b[A-Za-z0-9_]+\b'))
            if ($words.Count -ge 40) {
                $density = ($codeSpans.Count / $words.Count) * 100.0
                if ($density -gt 15.0) {
                    $errors.Add(("{0}: inline code span density {1:F1}/100 prose words exceeds 15 ({2} spans / {3} words)" -f $mf.Rel, $density, $codeSpans.Count, $words.Count))
                }
            }
        }

        # Verify relative links inside non-code markdown
        $noInlineCode = [regex]::Replace($noFrontmatter, '`[^`]+`', ' ')
        $mdDir = [System.IO.Path]::GetDirectoryName($mf.FullName)
        foreach ($lm in [regex]::Matches($noInlineCode, '!?\[[^\]]*\]\((?:<([^>\r\n]+)>|([^)\s]+))(?:\s+"[^"]*")?\)')) {
            $rawTarget = if ($lm.Groups[1].Success) { $lm.Groups[1].Value.Trim() } else { $lm.Groups[2].Value.Trim() }
            & $validateRelTarget $mf.Rel $mdDir $rawTarget $false
        }

        # Verify HTML <img> / <source> src and srcset relative links
        foreach ($tagMatch in [regex]::Matches($noInlineCode, '(?i)<(?:img|source)\b([^>]*)>')) {
            $attrsText = $tagMatch.Groups[1].Value
            foreach ($attrMatch in [regex]::Matches($attrsText, '(?i)\b(src|srcset)\s*=\s*(?:"([^"]*)"|''([^'']*)'')')) {
                $attrName = $attrMatch.Groups[1].Value.ToLowerInvariant()
                $attrVal = if ($attrMatch.Groups[2].Success) { $attrMatch.Groups[2].Value } else { $attrMatch.Groups[3].Value }
                if ($attrName -eq 'srcset') {
                    foreach ($entry in ($attrVal -split ',')) {
                        $trimmedEntry = $entry.Trim()
                        if ([string]::IsNullOrWhiteSpace($trimmedEntry)) { continue }
                        $urlToken = ($trimmedEntry -split '\s+')[0]
                        & $validateRelTarget $mf.Rel $mdDir $urlToken $true
                    }
                }
                else {
                    & $validateRelTarget $mf.Rel $mdDir $attrVal.Trim() $true
                }
            }
        }
    }

    if (-not $CheckRelativeLinksOnly -and ($RequireReadmeSkeleton -or $hasPluginJson)) {
        $readmeEntry = $mdFiles | Where-Object { $_.Rel -ieq 'README.md' } | Select-Object -First 1
        if ($null -eq $readmeEntry) {
            $errors.Add('Missing README.md')
        }
        else {
            $readmeNoCode = [regex]::Replace($readmeEntry.Text, '```[\s\S]*?```', ' ')
            foreach ($sec in @(
                '## Overview',
                '## Quick Start / Install',
                '## Usage',
                '## Configuration / Env Vars',
                '## Troubleshooting',
                '## Uninstall',
                '## License'
            )) {
                if (-not [regex]::IsMatch($readmeNoCode, ('(?m)^' + [regex]::Escape($sec) + '[ \t]*\r?$'))) {
                    $errors.Add("README.md missing required section '$sec'")
                }
            }
            if ([regex]::IsMatch($readmeNoCode, '(?m)^## Testing[ \t]*\r?$')) {
                $errors.Add("README.md must not contain '## Testing' (move testing instructions to DEVELOPMENT.md)")
            }
        }

        $devEntry = $mdFiles | Where-Object { $_.Rel -ieq 'DEVELOPMENT.md' } | Select-Object -First 1
        if ($null -eq $devEntry) {
            $errors.Add('Missing DEVELOPMENT.md')
        }
        else {
            $devNoCode = [regex]::Replace($devEntry.Text, '```[\s\S]*?```', ' ')
            foreach ($devSec in @(
                '## Setup & Dev Registration',
                '## Testing',
                '## Screenshots & Docs Hygiene'
            )) {
                if (-not [regex]::IsMatch($devNoCode, ('(?m)^' + [regex]::Escape($devSec) + '[ \t]*\r?$'))) {
                    $errors.Add("DEVELOPMENT.md missing required section '$devSec'")
                }
            }
            if (-not [regex]::IsMatch($devNoCode, '\[[^\]]+\]\((?:<)?(?:\./)?shared/TESTING_STANDARDS\.md(?:[?#][^)\r\n>]+)?(?:>)?\)')) {
                $errors.Add("DEVELOPMENT.md must include a relative Markdown link to 'shared/TESTING_STANDARDS.md'")
            }
        }
    }

    $effectiveReleaseReady = $false
    if (-not $CheckRelativeLinksOnly) {
        if ($ReleaseReady) {
            $effectiveReleaseReady = $true
        }
        elseif (Test-Path -LiteralPath (Join-Path $resolvedRoot '.git')) {
            if (($env:GITHUB_BASE_REF -ceq 'main') -or ($env:GITHUB_REF -ceq 'refs/heads/main') -or ($env:GITHUB_REF -match '^refs/tags/v')) {
                $effectiveReleaseReady = $true
            }
            elseif (Get-Command 'git' -ErrorAction SilentlyContinue) {
                $branch = (& {
                    $ErrorActionPreference = 'Continue'
                    git -C $resolvedRoot symbolic-ref --short -q HEAD 2>$null
                })
                $global:LASTEXITCODE = 0
                $branchText = "$branch".Trim()
                if ($branchText -ceq 'main') {
                    $effectiveReleaseReady = $true
                }
            }
        }
    }

    if ($effectiveReleaseReady) {
        $changelogEntry = $mdFiles | Where-Object { $_.Rel -ieq 'CHANGELOG.md' } | Select-Object -First 1
        if ($null -eq $changelogEntry) {
            if (-not [System.IO.File]::Exists((Join-Path $resolvedRoot 'CHANGELOG.md'))) {
                $errors.Add('Missing CHANGELOG.md')
            }
        }
        else {
            $clText = $changelogEntry.Text
            if ($clText -match '(?m)^## \[Unreleased\]') {
                $errors.Add("CHANGELOG.md must not contain '## [Unreleased]' when release-ready.")
            }
            $firstH2 = [regex]::Match($clText, '(?m)^## [^\r\n]*')
            if (-not $firstH2.Success) {
                $errors.Add("CHANGELOG.md missing a dated release heading '## [X.Y.Z] - YYYY-MM-DD'.")
            }
            elseif ($firstH2.Value -notmatch '^## \[(\d+\.\d+\.\d+(?:-rc\.\d+)?)\]\s+-\s+\d{4}-\d{2}-\d{2}[ \t]*\r?$') {
                $errors.Add("CHANGELOG.md first release heading '$($firstH2.Value.Trim())' must match '## [X.Y.Z] - YYYY-MM-DD'.")
            }
            else {
                $clVersion = $Matches[1]
                $afterHeading = $clText.Substring($firstH2.Index + $firstH2.Length)
                $nextH2 = [regex]::Match($afterHeading, '(?m)^## \[')
                $rawBody = if ($nextH2.Success) { $afterHeading.Substring(0, $nextH2.Index) } else { $afterHeading }
                $trimmedBody = ($rawBody -replace '(?m)^[ \t]*---[ \t]*\r?$', '').Trim()
                if ([string]::IsNullOrWhiteSpace($trimmedBody)) {
                    $errors.Add("CHANGELOG.md release section '## [$clVersion]' must have a non-empty body.")
                }
                if ($hasPluginJson) {
                    $pjVer = if ($jsonMap['plugin.json'].PSObject.Properties['version']) { [string]$jsonMap['plugin.json'].version } else { '' }
                    if (-not [string]::IsNullOrWhiteSpace($pjVer) -and $clVersion -cne $pjVer) {
                        $errors.Add("CHANGELOG.md release version '$clVersion' does not match plugin.json version '$pjVer'.")
                    }
                }
                if ($env:GITHUB_REF -match '^refs/tags/v(.+)$') {
                    $tagVer = $Matches[1]
                    if ($clVersion -cne $tagVer) {
                        $errors.Add("CHANGELOG.md release version '$clVersion' does not match tag version '$tagVer'.")
                    }
                }
            }
        }

        $workflowsDir = Join-Path $resolvedRoot '.github\workflows'
        if ([System.IO.Directory]::Exists($workflowsDir)) {
            foreach ($wf in @(Get-ChildItem -LiteralPath $workflowsDir -Filter '*.yml' -File -ErrorAction SilentlyContinue)) {
                $wfRel = $wf.FullName.Substring($resolvedRoot.Length).TrimStart('\')
                try {
                    $wfText = $utf8Strict.GetString([System.IO.File]::ReadAllBytes($wf.FullName))
                }
                catch {
                    continue
                }
                foreach ($wm in [regex]::Matches($wfText, 'Adam5Wu/Antigravity-PluginCommon/\.github/workflows/[^@\s]+@([^\s''"]+)')) {
                    $wfRef = $wm.Groups[1].Value
                    if ($wfRef -notmatch '^v\d+\.\d+\.\d+(?:-rc\.\d+)?$') {
                        $errors.Add("${wfRel}: reusable workflow reference '@$wfRef' must pin a release tag '@vX.Y.Z' when release-ready.")
                    }
                }
            }
        }
    }
}

if ($errors.Count -gt 0) {
    foreach ($e in $errors) {
        Write-Host ("  [FAIL] {0}" -f $e) -ForegroundColor Red
    }
    exit 1
}

if (-not $Quiet) {
    Write-Host ("Invoke-RepoEncodingAndDocsCheck: checked {0} files, {1} markdown docs passed." -f $checkedCount, $mdFiles.Count) -ForegroundColor Green
}
exit 0
