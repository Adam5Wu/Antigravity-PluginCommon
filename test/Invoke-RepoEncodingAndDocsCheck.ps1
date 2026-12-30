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
    [switch]$Quiet
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestCliResolvers.ps1')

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

        if ($jsonMap.ContainsKey('provisioner\manifest-meta.json')) {
            $metaJson = $jsonMap['provisioner\manifest-meta.json']
            $metaVer = if ($metaJson.PSObject.Properties['version']) { [string]$metaJson.version } else { '' }
            if ([string]::IsNullOrWhiteSpace($metaVer)) {
                $errors.Add('provisioner\manifest-meta.json: missing non-empty version')
            }
            elseif (-not [string]::IsNullOrWhiteSpace($pluginVer) -and $metaVer -cne $pluginVer) {
                $errors.Add("provisioner\manifest-meta.json: version '$metaVer' does not match plugin.json version '$pluginVer'")
            }
            if ($metaJson.PSObject.Properties['releaseTag'] -and [string]$metaJson.releaseTag -cne "v$metaVer") {
                $errors.Add("provisioner\manifest-meta.json: releaseTag '$($metaJson.releaseTag)' expected 'v$metaVer'")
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
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $launch.FilePath
        if ($launch.UseCmd) {
            $psi.Arguments = "/d /c `"`"$($launch.CmdPath)`" `"$checkSyntaxScript`" --stdin --json`""
        }
        else {
            $psi.Arguments = "`"$checkSyntaxScript`" --stdin --json"
        }
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $psi.RedirectStandardInput = $true
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        $psi.StandardOutputEncoding = $utf8NoBom
        $psi.StandardErrorEncoding = $utf8NoBom
        foreach ($lk in $launch.Env.Keys) {
            $psi.EnvironmentVariables[$lk] = $launch.Env[$lk]
        }

        $proc = New-Object System.Diagnostics.Process
        $proc.StartInfo = $psi
        try {
            if (-not $proc.Start()) { throw "Failed starting Node syntax check." }
            $stdinBytes = $utf8NoBom.GetBytes($jsListJson)
            if ($stdinBytes.Length -gt 0) {
                $proc.StandardInput.BaseStream.Write($stdinBytes, 0, $stdinBytes.Length)
                $proc.StandardInput.BaseStream.Flush()
            }
            $proc.StandardInput.Close()
            $outTask = $proc.StandardOutput.ReadToEndAsync()
            $errTask = $proc.StandardError.ReadToEndAsync()
            $proc.WaitForExit()
            $stdOut = $outTask.Result
            $stdErr = $errTask.Result
            if ($proc.ExitCode -ne 0) {
                $parsedErrs = $null
                try { $parsedErrs = $stdOut | ConvertFrom-Json } catch {}
                if ($null -ne $parsedErrs) {
                    foreach ($pe in @($parsedErrs)) {
                        $errors.Add("node --check failed for '$($pe.file)' (exit $($pe.code)): $($pe.error)")
                    }
                }
                else {
                    $errors.Add("checkSyntax.mjs failed (exit $($proc.ExitCode)): $stdErr $stdOut")
                }
            }
        }
        finally {
            try { $proc.Dispose() } catch {}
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

            $codeSpans = @([regex]::Matches($noFrontmatter, '`[^`]+`'))
            $plainProse = [regex]::Replace($noFrontmatter, '`[^`]+`', ' word ')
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
            if ([string]::IsNullOrWhiteSpace($rawTarget)) { continue }
            if ($rawTarget.StartsWith('#') -or $rawTarget -match '^(?:https?|mailto|file|data|sidecar):') { continue }
            $pathOnly = ($rawTarget -split '[?#]', 2)[0]
            if ([string]::IsNullOrWhiteSpace($pathOnly)) { continue }
            $decoded = $null
            $resolvedTarget = $null
            try {
                $decoded = [System.Uri]::UnescapeDataString($pathOnly) -replace '/', '\'
                if ([System.IO.Path]::IsPathRooted($decoded)) {
                    $errors.Add("$($mf.Rel): relative link '$rawTarget' escapes bundle root '$resolvedRoot'")
                    continue
                }
                $resolvedTarget = [System.IO.Path]::GetFullPath((Join-Path $mdDir $decoded))
            }
            catch {
                $errors.Add("$($mf.Rel): invalid relative link '$rawTarget' ($($_.Exception.Message))")
                continue
            }
            $inRoot = $resolvedTarget.Equals($resolvedRoot, [System.StringComparison]::OrdinalIgnoreCase) -or $resolvedTarget.StartsWith($resolvedRootPrefix, [System.StringComparison]::OrdinalIgnoreCase)
            if (-not $inRoot) {
                $errors.Add("$($mf.Rel): relative link '$rawTarget' escapes bundle root '$resolvedRoot'")
                continue
            }
            if (-not ([System.IO.File]::Exists($resolvedTarget) -or [System.IO.Directory]::Exists($resolvedTarget))) {
                $errors.Add("$($mf.Rel): broken relative link '$rawTarget'")
            }
        }
    }

    if (-not $CheckRelativeLinksOnly -and ($RequireReadmeSkeleton -or $hasPluginJson)) {
        $readmeEntry = $mdFiles | Where-Object { $_.Rel -ieq 'README.md' } | Select-Object -First 1
        if ($null -eq $readmeEntry) {
            $errors.Add('Missing README.md')
        }
        else {
            foreach ($sec in @(
                '## Overview',
                '## Quick Start / Install',
                '## Usage',
                '## Configuration / Env Vars',
                '## Testing',
                '## Troubleshooting',
                '## Uninstall',
                '## License'
            )) {
                if ($readmeEntry.Text.IndexOf($sec, [System.StringComparison]::Ordinal) -lt 0) {
                    $errors.Add("README.md missing required section '$sec'")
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
