#Requires -Version 5.1
<#
.SYNOPSIS
    Shared Node script invocation and standalone release-archive smoke verification helpers.
#>

Set-StrictMode -Version Latest

if (-not (Get-Command 'Resolve-AgyNodeCommand' -ErrorAction SilentlyContinue)) {
    . (Join-Path $PSScriptRoot 'TestCliResolvers.ps1')
}
if (-not (Get-Command 'Invoke-AgyCapturedProcess' -ErrorAction SilentlyContinue)) {
    . (Join-Path $PSScriptRoot 'ProcessCapture.ps1')
}

function Invoke-AgyNodeScript {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$ScriptPath,
        [Parameter(Mandatory = $false)][string[]]$Arguments = @(),
        [Parameter(Mandatory = $false)][string]$WorkingDirectory = '',
        [Parameter(Mandatory = $false)][AllowNull()][hashtable]$Environment = $null,
        [Parameter(Mandatory = $false)][string]$NodePath = '',
        [Parameter(Mandatory = $false)][int]$TimeoutMs = 30000
    )

    $effNode = if (-not [string]::IsNullOrWhiteSpace($NodePath)) {
        $NodePath
    }
    else {
        Resolve-AgyNodeCommand -AllowSystemNodeFallback
    }
    $launch = Resolve-NodeLaunchSpec -NodePath $effNode
    $mergedEnv = @{}
    foreach ($lk in $launch.Env.Keys) {
        $mergedEnv[$lk] = [string]$launch.Env[$lk]
    }
    if ($null -ne $Environment) {
        foreach ($ek in $Environment.Keys) {
            $mergedEnv[[string]$ek] = $Environment[$ek]
        }
    }

    if ($launch.UseCmd) {
        $rawArgs = '/d /c "' + (Join-NativeCommandArgs -Arguments (@($launch.CmdPath, $ScriptPath) + $Arguments)) + '"'
        return Invoke-AgyCapturedProcess `
            -FilePath 'cmd.exe' `
            -RawArguments $rawArgs `
            -WorkingDirectory $WorkingDirectory `
            -Environment $mergedEnv `
            -TimeoutMs $TimeoutMs
    }

    return Invoke-AgyCapturedProcess `
        -FilePath $launch.FilePath `
        -Arguments (@($ScriptPath) + $Arguments) `
        -WorkingDirectory $WorkingDirectory `
        -Environment $mergedEnv `
        -TimeoutMs $TimeoutMs
}

function Invoke-PluginReleaseSmokeCheck {
    [CmdletBinding(PositionalBinding = $false)]
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [Parameter(Mandatory = $true)][string]$TagName,
        [Parameter(Mandatory = $true)][string]$WorkDir,
        [Parameter(Mandatory = $true)][string]$SidecarRelDir,
        [Parameter(Mandatory = $true)][string]$SidecarExportName,
        [Parameter(Mandatory = $false)][string[]]$SharedInclude = @(),
        [Parameter(Mandatory = $false)][string]$ExtraAssetsScript = '',
        [Parameter(Mandatory = $false)][string[]]$RequiredUnpackedRelPaths = @(),
        [Parameter(Mandatory = $false)][string[]]$ForbiddenUnpackedRelPaths = @(),
        [Parameter(Mandatory = $false)][string[]]$RequiredInstalledRelPaths = @(),
        [Parameter(Mandatory = $false)][string[]]$ForbiddenInstalledRelPaths = @(),
        [Parameter(Mandatory = $false)][switch]$VerifySourceBundleParity,
        [Parameter(Mandatory = $false)][AllowNull()][scriptblock]$ExtraChecks = $null
    )

    $resolvedRepo = (Resolve-Path -LiteralPath $RepoRoot).Path.TrimEnd('\', '/')
    $sharedRoot = Split-Path -Parent $PSScriptRoot
    $buildReleaseScript = Join-Path $sharedRoot 'ps\Build-PluginRelease.ps1'
    $docsCheckScript = Join-Path $sharedRoot 'test\Invoke-RepoEncodingAndDocsCheck.ps1'
    $mirrorScript = Join-Path $sharedRoot 'ps\Mirror-PluginFiles.ps1'
    if (-not (Get-Command 'Test-PluginRegisteredLayout' -ErrorAction SilentlyContinue)) {
        . $mirrorScript
    }

    $distDir = Join-Path $WorkDir 'dist'
    $unpackedDir = Join-Path $WorkDir 'unpacked_zip'
    $installedDir = Join-Path $WorkDir 'installed_from_zip'
    [void][System.IO.Directory]::CreateDirectory($WorkDir)

    $buildArgs = @{
        RepoRoot  = $resolvedRepo
        TagName   = $TagName
        OutputDir = $distDir
    }
    if (@($SharedInclude).Count -gt 0) {
        $buildArgs['SharedInclude'] = $SharedInclude
    }
    if (-not [string]::IsNullOrWhiteSpace($ExtraAssetsScript)) {
        $buildArgs['ExtraAssetsScript'] = $ExtraAssetsScript
    }
    $releaseRes = & $buildReleaseScript @buildArgs
    $zipPath = [string]$releaseRes.ZipPath
    $sumsPath = [string]$releaseRes.Sha256Sums

    if (-not [System.IO.File]::Exists($zipPath)) {
        throw "Release zip missing: '$zipPath'"
    }
    if (-not [System.IO.File]::Exists($sumsPath)) {
        throw "SHA256SUMS.txt missing: '$sumsPath'"
    }

    $utf8Strict = New-Object System.Text.UTF8Encoding($false, $true)
    $zipFileName = [System.IO.Path]::GetFileName($zipPath)
    $sumsLines = @([System.IO.File]::ReadAllLines($sumsPath, $utf8Strict))
    $zipSumLine = $sumsLines | Where-Object { $_ -match ('^([0-9a-fA-F]{64})\s+\*?' + [regex]::Escape($zipFileName) + '$') } | Select-Object -First 1
    if ([string]::IsNullOrWhiteSpace($zipSumLine)) {
        throw "SHA256SUMS.txt missing digest entry for '$zipFileName'."
    }
    $null = $zipSumLine -match '^([0-9a-fA-F]{64})\s+'
    $expectedHash = $Matches[1].ToLowerInvariant()
    $actualHash = (Get-FileHash -LiteralPath $zipPath -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($actualHash -ne $expectedHash) {
        throw "Release zip SHA-256 mismatch for '$zipFileName': expected '$expectedHash', got '$actualHash'."
    }

    Add-Type -AssemblyName System.IO.Compression.FileSystem
    [System.IO.Compression.ZipFile]::ExtractToDirectory($zipPath, $unpackedDir)

    $defaultForbiddenUnpacked = @(
        '.git',
        'shared\.git',
        'shared\test',
        'shared\tests',
        'DEVELOPMENT.md',
        'TODO.md',
        'SLoC.md',
        'sloc.config.json',
        'tests',
        'scripts',
        'assets\panel-dark.png',
        'assets\panel-light.png'
    )
    foreach ($fp in ($defaultForbiddenUnpacked + @($ForbiddenUnpackedRelPaths))) {
        if ([string]::IsNullOrWhiteSpace($fp)) { continue }
        $target = Join-Path $unpackedDir $fp
        if (Test-Path -LiteralPath $target) {
            throw "Unpacked release zip contains forbidden path '$fp'."
        }
    }
    foreach ($rp in @($RequiredUnpackedRelPaths)) {
        if ([string]::IsNullOrWhiteSpace($rp)) { continue }
        $target = Join-Path $unpackedDir $rp
        if (-not (Test-Path -LiteralPath $target)) {
            throw "Unpacked release zip missing required path '$rp'."
        }
    }

    $global:LASTEXITCODE = 0
    & $docsCheckScript -RepoRoot $unpackedDir -CheckRelativeLinksOnly -Quiet
    if ($null -ne $LASTEXITCODE -and [int]$LASTEXITCODE -ne 0) {
        throw "Unpacked release zip failed relative link check (exit $LASTEXITCODE)."
    }

    $null = & (Join-Path $unpackedDir 'Register-Plugin.ps1') -PluginRoot $installedDir 6>$null
    $defaultForbiddenInstalled = @(
        'assets\panel-dark.png',
        'assets\panel-light.png',
        'scripts',
        'SLoC.md',
        'sloc.config.json',
        'DEVELOPMENT.md',
        'TODO.md',
        'shared\.git',
        'shared\test',
        'shared\tests'
    )
    $allForbiddenInstalled = @($defaultForbiddenInstalled + @($ForbiddenInstalledRelPaths) | Select-Object -Unique)
    $null = Test-PluginRegisteredLayout `
        -PluginRoot $installedDir `
        -RequiredRelPaths $RequiredInstalledRelPaths `
        -ForbiddenRelPaths $allForbiddenInstalled `
        -ThrowOnFailure

    $global:LASTEXITCODE = 0
    & $docsCheckScript -RepoRoot $installedDir -CheckRelativeLinksOnly -Quiet
    if ($null -ne $LASTEXITCODE -and [int]$LASTEXITCODE -ne 0) {
        throw "Zip-installed plugin bundle failed relative link check (exit $LASTEXITCODE)."
    }

    $smokeJsPath = Join-Path $WorkDir 'release_smoke_check.mjs'
    $smokeJs = @'
import path from 'node:path';
import vm from 'node:vm';
import { pathToFileURL } from 'node:url';

const [installedRoot, sourceRoot, sidecarRelDir, exportName, checkParityFlag] = process.argv.slice(2);
const installedSidecarDir = path.join(installedRoot, sidecarRelDir);
const mainPath = path.join(installedSidecarDir, 'main.mjs');
const mainMod = await import(pathToFileURL(mainPath).href);
if (typeof mainMod[exportName] !== 'function') {
  throw new Error(`Unpacked main.mjs missing export '${exportName}'`);
}

const installedBundleMod = await import(pathToFileURL(path.join(installedRoot, 'shared', 'js', 'classicUiBundle.mjs')).href);
const installedSharedUiDir = path.join(installedRoot, 'shared', 'ui');
const installedBundle = installedBundleMod.buildClassicUiBundle({
  entryPath: path.join(installedSidecarDir, 'app.js'),
  allowedRoots: [installedSidecarDir, installedSharedUiDir],
});
if (!installedBundle || typeof installedBundle.code !== 'string' || installedBundle.code.length === 0 || !/^[0-9a-f]{12}$/.test(installedBundle.hash)) {
  throw new Error('Installed classic-UI bundle smoke check produced invalid output');
}
new vm.Script(installedBundle.code, { filename: path.join(installedSidecarDir, 'app.js') });

if (checkParityFlag === '1') {
  const sourceBundleMod = await import(pathToFileURL(path.join(sourceRoot, 'shared', 'js', 'classicUiBundle.mjs')).href);
  const sourceSidecarDir = path.join(sourceRoot, sidecarRelDir);
  const sourceSharedUiDir = path.join(sourceRoot, 'shared', 'ui');
  const sourceBundle = sourceBundleMod.buildClassicUiBundle({
    entryPath: path.join(sourceSidecarDir, 'app.js'),
    allowedRoots: [sourceSidecarDir, sourceSharedUiDir],
  });
  if (installedBundle.hash !== sourceBundle.hash || installedBundle.code !== sourceBundle.code) {
    throw new Error(`Classic-UI bundle parity mismatch: installed=${installedBundle.hash} source=${sourceBundle.hash}`);
  }
}

process.stdout.write(`SMOKE_OK:${installedBundle.hash}:${installedBundle.files.length}`);
'@
    [System.IO.File]::WriteAllText($smokeJsPath, ($smokeJs + "`n"), (New-Object System.Text.UTF8Encoding($false)))

    $nodeRes = Invoke-AgyNodeScript `
        -ScriptPath $smokeJsPath `
        -Arguments @($installedDir, $resolvedRepo, $SidecarRelDir, $SidecarExportName, $(if ($VerifySourceBundleParity) { '1' } else { '0' })) `
        -WorkingDirectory $installedDir `
        -Environment @{ SIDECAR_SDK_LOADER = $null; NODE_OPTIONS = $null } `
        -TimeoutMs 30000
    if ($nodeRes.TimedOut -or $nodeRes.ExitCode -ne 0 -or $nodeRes.Stdout.Trim() -notmatch '^SMOKE_OK:([0-9a-f]{12}):(\d+)$') {
        throw "Standalone main.mjs + classicUiBundle smoke check failed (exit=$($nodeRes.ExitCode), timedOut=$($nodeRes.TimedOut)): $($nodeRes.Stdout)`n$($nodeRes.Stderr)"
    }
    $bundleHash = $Matches[1]

    $ctx = [pscustomobject]@{
        ReleaseResult   = $releaseRes
        DistDir         = $distDir
        ZipPath         = $zipPath
        Sha256SumsPath  = $sumsPath
        UnpackedDir     = $unpackedDir
        InstalledDir    = $installedDir
        BundleHash      = $bundleHash
    }
    if ($null -ne $ExtraChecks) {
        & $ExtraChecks $ctx
    }
    return $ctx
}
