#Requires -Version 5.1
<#
.SYNOPSIS
    Generates or checks a deterministic, tokenizer-backed SLoC.md summary for an Antigravity repository.
#>
[CmdletBinding(PositionalBinding = $false)]
param(
    [Parameter(Mandatory = $false)]
    [string]$RepoRoot = '.',

    [Parameter(Mandatory = $false)]
    [string]$RepoName = '',

    [Parameter(Mandatory = $false)]
    [string]$OutputPath = '',

    [Parameter(Mandatory = $false)]
    [string]$FeatureMapPath = '',

    [Parameter(Mandatory = $false)]
    [switch]$Check,

    [Parameter(Mandatory = $false)]
    [switch]$PassThru
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$_slocSharedRoot = Split-Path -Parent $PSScriptRoot
$_slocFileAtomicPath = Join-Path $_slocSharedRoot 'ps\FileAtomic.ps1'
if ([System.IO.File]::Exists($_slocFileAtomicPath)) {
    . $_slocFileAtomicPath
}
$_slocResolversPath = Join-Path $PSScriptRoot 'TestCliResolvers.ps1'
if ([System.IO.File]::Exists($_slocResolversPath)) {
    . $_slocResolversPath
}
Remove-Variable -Name _slocSharedRoot, _slocFileAtomicPath, _slocResolversPath -ErrorAction SilentlyContinue

$script:SlocUtf8NoBomStrict = New-Object System.Text.UTF8Encoding($false, $true)
$script:SlocUtf8NoBom = New-Object System.Text.UTF8Encoding($false)

$script:RepoAliasMap = @{
    'antigravity-plugincommon'      = 'Antigravity-PluginCommon'
    'plugin-common'                 = 'Antigravity-PluginCommon'
    'antigravity-cachedrambuild'    = 'Antigravity-CachedRAMBuild'
    'cached-ram-build'              = 'Antigravity-CachedRAMBuild'
    'antigravity-elevatedexecution' = 'Antigravity-ElevatedExecution'
    'elevated-exec'                 = 'Antigravity-ElevatedExecution'
    'antigravity-espremoteserial'   = 'Antigravity-ESPRemoteSerial'
    'serial-monitor'                = 'Antigravity-ESPRemoteSerial'
    'antigravity-zwappsscanner'     = 'Antigravity-ZWAppsScanner'
    'esp-zw-app-scanner'            = 'Antigravity-ZWAppsScanner'
}

function ConvertTo-CanonicalRepoName {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Candidate
    )

    $trimmed = $Candidate.Trim()
    $lower = $trimmed.ToLowerInvariant()
    if ($script:RepoAliasMap.ContainsKey($lower)) {
        return $script:RepoAliasMap[$lower]
    }
    return $trimmed
}

function Get-GitRemoteRepoStem {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$RootPath
    )

    $gitCmd = Get-Command 'git.exe' -ErrorAction SilentlyContinue
    if ($null -eq $gitCmd) {
        $gitCmd = Get-Command 'git' -ErrorAction SilentlyContinue
    }
    if ($null -eq $gitCmd) {
        return ''
    }

    $gitArgs = if (Test-Path -LiteralPath 'Function:\Join-NativeCommandArgs') {
        Join-NativeCommandArgs -Arguments @('-C', $RootPath, 'config', '--get', 'remote.origin.url')
    }
    else {
        "-C `"$RootPath`" config --get remote.origin.url"
    }

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $gitCmd.Source
    $psi.Arguments = $gitArgs
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = $script:SlocUtf8NoBom
    $psi.StandardErrorEncoding = $script:SlocUtf8NoBom

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    try {
        if (-not $proc.Start()) {
            return ''
        }
        $outTask = $proc.StandardOutput.ReadToEndAsync()
        $errTask = $proc.StandardError.ReadToEndAsync()
        $proc.WaitForExit()
        $rawUrl = $outTask.Result
        [void]$errTask.Result
        if ($proc.ExitCode -ne 0 -or [string]::IsNullOrWhiteSpace($rawUrl)) {
            return ''
        }
        $cleanUrl = $rawUrl.Trim().TrimEnd('/')
        if ($cleanUrl.EndsWith('.git', [System.StringComparison]::OrdinalIgnoreCase)) {
            $cleanUrl = $cleanUrl.Substring(0, $cleanUrl.Length - 4)
        }
        $lastSep = [Math]::Max($cleanUrl.LastIndexOf('/'), $cleanUrl.LastIndexOf(':'))
        if ($lastSep -ge 0 -and ($lastSep + 1) -lt $cleanUrl.Length) {
            return $cleanUrl.Substring($lastSep + 1)
        }
        return $cleanUrl
    }
    catch {
        return ''
    }
    finally {
        try { $proc.Dispose() } catch {}
    }
}

function Resolve-SlocRepoName {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$RootPath,
        [Parameter(Mandatory = $false)][string]$ExplicitRepoName = ''
    )

    if (-not [string]::IsNullOrWhiteSpace($ExplicitRepoName)) {
        return (ConvertTo-CanonicalRepoName -Candidate $ExplicitRepoName)
    }

    $pluginJsonPath = Join-Path $RootPath 'plugin.json'
    if ([System.IO.File]::Exists($pluginJsonPath)) {
        $rawJson = Read-Utf8TextNoBomAware -Path $pluginJsonPath
        $parsed = $rawJson | ConvertFrom-Json
        if ($null -ne $parsed) {
            foreach ($propName in @('id', 'name')) {
                if ($parsed.PSObject.Properties[$propName]) {
                    $val = [string]$parsed.$propName
                    if (-not [string]::IsNullOrWhiteSpace($val)) {
                        return (ConvertTo-CanonicalRepoName -Candidate $val)
                    }
                }
            }
            if ($parsed.PSObject.Properties['repository']) {
                $repoField = ([string]$parsed.repository).Trim().TrimEnd('/')
                if (-not [string]::IsNullOrWhiteSpace($repoField)) {
                    $stem = $repoField.Substring($repoField.LastIndexOf('/') + 1)
                    if ($stem.EndsWith('.git', [System.StringComparison]::OrdinalIgnoreCase)) {
                        $stem = $stem.Substring(0, $stem.Length - 4)
                    }
                    if (-not [string]::IsNullOrWhiteSpace($stem)) {
                        return (ConvertTo-CanonicalRepoName -Candidate $stem)
                    }
                }
            }
        }
    }

    if ([System.IO.File]::Exists((Join-Path $RootPath 'ps\TestRamScratch.ps1')) -and
        [System.IO.File]::Exists((Join-Path $RootPath 'test\TestRunnerCore.ps1'))) {
        return 'Antigravity-PluginCommon'
    }

    if (Test-Path -LiteralPath (Join-Path $RootPath '.git')) {
        $remoteStem = Get-GitRemoteRepoStem -RootPath $RootPath
        if (-not [string]::IsNullOrWhiteSpace($remoteStem)) {
            return (ConvertTo-CanonicalRepoName -Candidate $remoteStem)
        }
    }

    throw "Unable to resolve repository identity for '$RootPath' without relying on directory leaf name. Pass -RepoName explicitly."
}

function Read-Utf8TextNoBomAware {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Path
    )

    $bytes = [System.IO.File]::ReadAllBytes($Path)
    if ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) {
        $payload = New-Object byte[] ($bytes.Length - 3)
        [Array]::Copy($bytes, 3, $payload, 0, $payload.Length)
        return $script:SlocUtf8NoBomStrict.GetString($payload)
    }
    return $script:SlocUtf8NoBomStrict.GetString($bytes)
}

function Get-BuiltinFeatureMaps {
    [CmdletBinding()]
    param()

    return @{
        'Antigravity-PluginCommon' = @(
            @{
                Name           = 'PowerShell Core, SafeDelete & Release Packaging'
                Implementation = @('ps/SafeDelete.ps1', 'ps/FileAtomic.ps1', 'ps/ProcessLiveness.ps1', 'ps/Mirror-PluginFiles.ps1', 'ps/Build-PluginRelease.ps1')
                Tests          = @('tests/Test-PluginCommon.ps1')
            },
            @{
                Name           = 'RAMDisk Scratch & VM Memory Warm-Up'
                Implementation = @('ps/TestRamScratch.ps1', 'ps/VmMemoryWarmup.ps1')
                Tests          = @('tests/Test-PluginCommonScratch.ps1', 'tests/Test-PluginCommonWarmup.ps1')
            },
            @{
                Name           = 'Node.js Sidecar Bootstrap, IPC & Atomic I/O'
                Implementation = @('js/*.mjs')
                Tests          = @('tests/Test-PluginCommonJs.mjs')
            },
            @{
                Name           = 'Browser UI Toolkit & Theme Tokens'
                Implementation = @('ui/*')
                Tests          = @('tests/Test-PluginCommonBrowser.mjs')
            },
            @{
                Name           = 'Python Common Package'
                Implementation = @('py/**/*.py')
                Tests          = @('tests/Test-PluginCommonPy.py')
            },
            @{
                Name           = 'Shared Test Runner, Browser Harness, SLoC & Gates'
                Implementation = @('test/*')
                Tests          = @('tests/Run-PluginCommonChecks.ps1', 'tests/Test-PluginCommonQueue.ps1', 'tests/Test-PluginCommonRunner*.ps1', 'tests/Test-PluginCommonSloc.ps1')
            },
            @{
                Name           = 'Lint Configs & Reusable CI/Release Workflows'
                Implementation = @('lint/*.mjs', 'lint/*.psd1', '.github/workflows/*.yml')
                Tests          = @()
            }
        )
        'Antigravity-CachedRAMBuild' = @(
            @{
                Name           = 'CLI Wrappers, Junctions, Caching & RAMDisk Tools'
                Implementation = @('tools/*.ps1', 'tools/*.py', 'tools/lib/*.ps1')
                Tests          = @('tests/Test-BuildDirGitGuard.ps1', 'tests/Test-BuildEnvConfig.ps1', 'tests/Test-BuildEnvLifecycle.ps1', 'tests/Test-BuildEnvTempAndCcache.ps1', 'tests/Test-BuildLocksAndLiveness.ps1', 'tests/Test-CachedBuildAndTestCli.ps1', 'tests/Test-EncodingAndBuildMutex.ps1', 'tests/Test-ProjectKeyingAndConfig.ps1')
            },
            @{
                Name           = 'High-IL AIM Provisioner & Release Builder'
                Implementation = @('provisioner/**/*.ps1', 'scripts/Build-ProvisionerRelease.ps1')
                Tests          = @('tests/Test-BuildProvisionerRelease.ps1', 'tests/Test-Provisioner*.ps1', 'tests/lib/TestProvisionerFixtures.ps1')
            },
            @{
                Name           = 'Sidecar Manager Backend, PS Worker & IPC'
                Implementation = @('sidecars/manager/*.mjs', 'sidecars/manager/actions/*.mjs', 'sidecars/manager/ps/*.ps1')
                Tests          = @('tests/Test-SidecarActions*.mjs', 'tests/Test-SidecarBootAndAclDrift.mjs', 'tests/Test-SidecarInstaller.mjs', 'tests/Test-SidecarMigrationAndTrust.mjs', 'tests/Test-SidecarSecurity.mjs', 'tests/Test-SidecarStateAndLocks.mjs', 'tests/lib/sidecarFixture.mjs')
            },
            @{
                Name           = 'Sidecar Web UI & Screenshots'
                Implementation = @('sidecars/manager/app.js', 'sidecars/manager/index.html', 'sidecars/manager/styles.css', 'sidecars/manager/ui/*.js')
                Tests          = @('tests/Test-SidecarUi.mjs', 'tests/Test-BrowserUi.mjs', 'scripts/screenshots/capture-screenshots.mjs')
            },
            @{
                Name           = 'Plugin Registration, AgentTooling, Synergy & Runner'
                Implementation = @('Register-Plugin.ps1', 'eslint.config.mjs', '.github/workflows/*.yml')
                Tests          = @('tests/Run-ProgrammaticChecks.ps1', 'tests/Test-Registration.ps1', 'tests/Test-EncodingAndSyntax.ps1', 'tests/Test-AgentTooling*.ps1', 'tests/Test-CrossPlugin*.ps1', 'tests/lib/TestAssertions.ps1', 'tests/lib/TestConcurrency.ps1', 'tests/lib/TestGitFixtures.ps1', 'tests/lib/TestResolvers.ps1', 'tests/lib/TestRunspace.ps1', 'tests/lib/TestSynergyHelpers.ps1')
            }
        )
        'Antigravity-ElevatedExecution' = @(
            @{
                Name           = 'Client CLI, Elevation Runner & Packaging'
                Implementation = @('tools/Invoke-Elevated.ps1', 'Install-ElevationRunner.ps1', 'runner/*')
                Tests          = @('tests/Test-Cli*.ps1', 'tests/Test-Decoder.ps1', 'tests/Test-InstallerAndPackaging.ps1', 'tests/Test-Packaging.ps1', 'tests/Test-RunnerManifest.ps1', 'tests/lib/CliTestHelpers.ps1')
            },
            @{
                Name           = 'Sidecar Broker Backend, Pre-Flight & IPC'
                Implementation = @('sidecars/broker/*.mjs', 'sidecars/broker/*.ps1')
                Tests          = @('tests/Test-BrokerAuditAndCache.mjs', 'tests/Test-BrokerBootCache.mjs', 'tests/Test-BrokerExeFastPath.mjs', 'tests/Test-BrokerIpc*.mjs', 'tests/Test-Preflight*.ps1', 'tests/lib/brokerTestHarness.mjs')
            },
            @{
                Name           = 'WinForms Helper & UAC Modals (C#)'
                Implementation = @('sidecars/broker/helper/*.cs')
                Tests          = @('tests/Test-BrokerModals*.ps1', 'tests/lib/ModalTestHelpers.ps1')
            },
            @{
                Name           = 'Sidecar Web UI & Screenshots'
                Implementation = @('sidecars/broker/app.js', 'sidecars/broker/index.html', 'sidecars/broker/styles.css', 'sidecars/broker/ui/*.js')
                Tests          = @('tests/Test-BrokerUi.mjs', 'tests/Test-BrowserUi.mjs', 'scripts/screenshots/capture-screenshots.mjs', 'scripts/screenshots/Capture-ModalScreenshots.ps1')
            },
            @{
                Name           = 'Registration, Lint, CI & Shared Test Infrastructure'
                Implementation = @('Register-Plugin.ps1', 'eslint.config.mjs', '.github/workflows/*.yml')
                Tests          = @('tests/Run-ProgrammaticChecks.ps1', 'tests/Test-EncodingAndSyntax.ps1', 'tests/TestKit.psm1', 'tests/lib/SecurityTestHelpers.psm1')
            }
        )
        'Antigravity-ESPRemoteSerial' = @(
            @{
                Name           = 'Python Serial Broker, CLI & RFC2217 Flasher'
                Implementation = @('tools/*.py', 'tools/_serial_monitor/*.py')
                Tests          = @('tests/test_serial_monitor.py')
            },
            @{
                Name           = 'Node.js Sidecar Monitor & Stream Manager'
                Implementation = @('sidecars/monitor/*.mjs')
                Tests          = @('tests/Test-SidecarApi.mjs', 'tests/Test-StreamManager.mjs', 'tests/lib/brokerFixture.mjs')
            },
            @{
                Name           = 'Sidecar Web UI & Screenshots'
                Implementation = @('sidecars/monitor/app.js', 'sidecars/monitor/index.html', 'sidecars/monitor/styles.css', 'sidecars/monitor/ui/*.js')
                Tests          = @('tests/Test-UiApp.mjs', 'tests/Test-BrowserUi.mjs', 'tests/lib/app_harness.mjs', 'scripts/screenshots/capture-screenshots.mjs')
            },
            @{
                Name           = 'Registration, Lint, CI & Test Orchestration'
                Implementation = @('Register-Plugin.ps1', 'eslint.config.mjs', '.github/workflows/*.yml')
                Tests          = @('tests/Run-ProgrammaticChecks.ps1', 'tests/Test-Registration.ps1', 'tests/Test-EncodingAndSyntax.ps1')
            }
        )
        'Antigravity-ZWAppsScanner' = @(
            @{
                Name           = 'Node.js Subnet Scanner, State Store & Sidecar API'
                Implementation = @('sidecars/scanner/*.mjs')
                Tests          = @('tests/Test-ScannerUnit.mjs', 'tests/Test-SidecarApi.mjs')
            },
            @{
                Name           = 'Sidecar Web UI & Screenshots'
                Implementation = @('sidecars/scanner/app.js', 'sidecars/scanner/index.html', 'sidecars/scanner/styles.css', 'sidecars/scanner/ui/*.js')
                Tests          = @('tests/Test-BrowserUi.mjs', 'scripts/screenshots/capture-screenshots.mjs')
            },
            @{
                Name           = 'Registration, Lint, CI & Test Orchestration'
                Implementation = @('Register-Plugin.ps1', 'eslint.config.mjs', '.github/workflows/*.yml')
                Tests          = @('tests/Run-ProgrammaticChecks.ps1', 'tests/Test-Registration.ps1', 'tests/Test-EncodingAndSyntax.ps1')
            }
        )
    }
}

function ConvertTo-GlobRegex {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Pattern
    )

    $norm = ($Pattern.Trim() -replace '\\', '/').TrimStart('/')
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append('^')
    $i = 0
    while ($i -lt $norm.Length) {
        if ($i + 2 -lt $norm.Length -and $norm[$i] -eq '*' -and $norm[$i + 1] -eq '*' -and $norm[$i + 2] -eq '/') {
            [void]$sb.Append('(?:[^/]+/)*')
            $i += 3
            continue
        }
        if ($i + 1 -lt $norm.Length -and $norm[$i] -eq '*' -and $norm[$i + 1] -eq '*') {
            [void]$sb.Append('.*')
            $i += 2
            continue
        }
        $ch = $norm[$i]
        if ($ch -eq '*') {
            [void]$sb.Append('[^/]*')
        }
        elseif ($ch -eq '?') {
            [void]$sb.Append('[^/]')
        }
        else {
            [void]$sb.Append([regex]::Escape([string]$ch))
        }
        $i++
    }
    [void]$sb.Append('$')
    return New-Object System.Text.RegularExpressions.Regex ($sb.ToString(), [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
}

function Resolve-FeatureMap {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$TargetRepoName,
        [Parameter(Mandatory = $false)][string]$CustomMapPath = ''
    )

    $rawFeatures = $null
    if (-not [string]::IsNullOrWhiteSpace($CustomMapPath)) {
        if (-not [System.IO.File]::Exists($CustomMapPath)) {
            throw "FeatureMapPath not found: '$CustomMapPath'"
        }
        $parsed = (Read-Utf8TextNoBomAware -Path $CustomMapPath) | ConvertFrom-Json
        if ($null -eq $parsed) {
            throw "FeatureMapPath '$CustomMapPath' parsed to null."
        }
        if ($parsed -is [System.Array]) {
            $rawFeatures = @($parsed)
        }
        elseif ($parsed.PSObject.Properties['features']) {
            $rawFeatures = @($parsed.features)
        }
        else {
            throw "FeatureMapPath '$CustomMapPath' must be a JSON array or an object with a 'features' array."
        }
    }
    else {
        $builtins = Get-BuiltinFeatureMaps
        if (-not $builtins.ContainsKey($TargetRepoName)) {
            throw "No built-in feature map exists for repository '$TargetRepoName'. Pass -FeatureMapPath explicitly."
        }
        $rawFeatures = @($builtins[$TargetRepoName])
    }

    $compiled = New-Object System.Collections.Generic.List[object]
    foreach ($entry in $rawFeatures) {
        if ($null -eq $entry) { continue }
        $name = ''
        $implRaw = @()
        $testsRaw = @()

        if ($entry -is [System.Collections.IDictionary]) {
            $name = [string]$entry['Name']
            $implRaw = @($entry['Implementation'])
            $testsRaw = @($entry['Tests'])
        }
        else {
            if ($entry.PSObject.Properties['name']) { $name = [string]$entry.name }
            elseif ($entry.PSObject.Properties['Name']) { $name = [string]$entry.Name }

            foreach ($ik in @('implementation', 'Implementation', 'impl', 'implementationPatterns')) {
                if ($entry.PSObject.Properties[$ik] -and $null -ne $entry.$ik) {
                    $implRaw = @($entry.$ik)
                    break
                }
            }
            foreach ($tk in @('tests', 'Tests', 'testPatterns')) {
                if ($entry.PSObject.Properties[$tk] -and $null -ne $entry.$tk) {
                    $testsRaw = @($entry.$tk)
                    break
                }
            }
        }

        if ([string]::IsNullOrWhiteSpace($name)) {
            throw 'Feature map entry is missing a non-empty Name.'
        }

        $implRegexes = @($implRaw | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) } | ForEach-Object { ConvertTo-GlobRegex -Pattern ([string]$_) })
        $testsRegexes = @($testsRaw | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) } | ForEach-Object { ConvertTo-GlobRegex -Pattern ([string]$_) })

        $compiled.Add([pscustomobject]@{
            Name           = $name
            ImplRegexes    = $implRegexes
            TestsRegexes   = $testsRegexes
            ImplFiles      = 0
            ImplSlocWith   = 0
            ImplSlocNoComm = 0
            TestsFiles     = 0
            TestsSlocWith  = 0
            TestsSlocNoCom = 0
        })
    }

    if ($compiled.Count -eq 0) {
        throw "Feature map for '$TargetRepoName' contains zero features."
    }

    return @($compiled.ToArray())
}

function Get-RepoTrackedAndUntrackedFiles {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$RootPath,
        [Parameter(Mandatory = $true)][string]$TargetRepoName,
        [Parameter(Mandatory = $false)][string]$ExcludedRelOutput = ''
    )

    $excludeShared = ($TargetRepoName -cne 'Antigravity-PluginCommon')
    $excludedRootDirs = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($d in @('.git', 'dist', 'node_modules', '__pycache__', '.pytest_cache', '.ruff_cache')) {
        [void]$excludedRootDirs.Add($d)
    }

    $isExcludedRel = {
        param([string]$RelPath)
        $norm = ($RelPath -replace '\\', '/').TrimStart('/')
        if ([string]::IsNullOrWhiteSpace($norm)) { return $true }
        $segments = $norm.Split('/')
        foreach ($seg in $segments) {
            if ($excludedRootDirs.Contains($seg)) { return $true }
        }
        if ($excludeShared -and ($segments[0] -ieq 'shared')) {
            return $true
        }
        if ($norm -ieq 'SLoC.md') {
            return $true
        }
        if (-not [string]::IsNullOrWhiteSpace($ExcludedRelOutput) -and ($norm -ieq $ExcludedRelOutput)) {
            return $true
        }
        return $false
    }

    $discovered = New-Object System.Collections.Generic.List[string]
    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    $gitMarker = Join-Path $RootPath '.git'

    if (Test-Path -LiteralPath $gitMarker) {
        $gitCmd = Get-Command 'git.exe' -ErrorAction SilentlyContinue
        if ($null -eq $gitCmd) {
            $gitCmd = Get-Command 'git' -ErrorAction SilentlyContinue
        }
        if ($null -eq $gitCmd) {
            throw "Git checkout detected at '$RootPath', but git executable was not found."
        }

        $lsArgs = if (Test-Path -LiteralPath 'Function:\Join-NativeCommandArgs') {
            Join-NativeCommandArgs -Arguments @('-C', $RootPath, '-c', 'core.quotePath=false', 'ls-files', '--cached', '--others', '--exclude-standard')
        }
        else {
            "-C `"$RootPath`" -c core.quotePath=false ls-files --cached --others --exclude-standard"
        }

        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $gitCmd.Source
        $psi.Arguments = $lsArgs
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.StandardOutputEncoding = $script:SlocUtf8NoBom
        $psi.StandardErrorEncoding = $script:SlocUtf8NoBom

        $proc = New-Object System.Diagnostics.Process
        $proc.StartInfo = $psi
        $stdOut = ''
        $stdErr = ''
        try {
            if (-not $proc.Start()) {
                throw "Failed starting git ls-files for '$RootPath'."
            }
            $outTask = $proc.StandardOutput.ReadToEndAsync()
            $errTask = $proc.StandardError.ReadToEndAsync()
            $proc.WaitForExit()
            $stdOut = $outTask.Result
            $stdErr = $errTask.Result
            if ($proc.ExitCode -ne 0) {
                throw "git ls-files failed (exit $($proc.ExitCode)): $stdErr"
            }
        }
        finally {
            try { $proc.Dispose() } catch {}
        }

        foreach ($rawLine in ($stdOut -split "`r?`n")) {
            $rel = ($rawLine.Trim() -replace '\\', '/').TrimStart('/')
            if ([string]::IsNullOrWhiteSpace($rel)) { continue }
            if (& $isExcludedRel $rel) { continue }
            $fullPath = Join-Path $RootPath ($rel -replace '/', '\')
            if ([System.IO.File]::Exists($fullPath)) {
                if ($seen.Add($rel)) {
                    $discovered.Add($rel)
                }
            }
        }
    }
    else {
        $dirStack = New-Object 'System.Collections.Generic.Stack[System.IO.DirectoryInfo]'
        $dirStack.Push((New-Object System.IO.DirectoryInfo($RootPath)))
        while ($dirStack.Count -gt 0) {
            $dir = $dirStack.Pop()
            foreach ($subDir in $dir.GetDirectories()) {
                if (($subDir.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                    continue
                }
                if ($excludedRootDirs.Contains($subDir.Name)) {
                    continue
                }
                $relDir = ($subDir.FullName.Substring($RootPath.Length).TrimStart('\', '/') -replace '\\', '/')
                if ($excludeShared -and ($relDir -ieq 'shared' -or $relDir.StartsWith('shared/', [System.StringComparison]::OrdinalIgnoreCase))) {
                    continue
                }
                $dirStack.Push($subDir)
            }
            foreach ($f in $dir.GetFiles()) {
                $rel = ($f.FullName.Substring($RootPath.Length).TrimStart('\', '/') -replace '\\', '/')
                if (& $isExcludedRel $rel) { continue }
                if ($seen.Add($rel)) {
                    $discovered.Add($rel)
                }
            }
        }
    }

    $sorted = [string[]]@($discovered.ToArray())
    [System.Array]::Sort($sorted, [System.StringComparer]::OrdinalIgnoreCase)
    return $sorted
}

function Get-PhysicalLines {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Text
    )

    if ($Text.Length -eq 0) {
        return ,@()
    }
    $norm = $Text.Replace("`r`n", "`n").Replace("`r", "`n")
    if ($norm.EndsWith("`n")) {
        $norm = $norm.Substring(0, $norm.Length - 1)
    }
    return ,@($norm.Split("`n"))
}

function Measure-NonBlankLines {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Text
    )

    $count = 0
    foreach ($line in (Get-PhysicalLines -Text $Text)) {
        if ($line.Trim().Length -gt 0) {
            $count++
        }
    }
    return $count
}

function Remove-PowerShellComments {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Text
    )

    if ($Text.Length -eq 0) {
        return ''
    }
    $tokens = $null
    $errors = $null
    [void][System.Management.Automation.Language.Parser]::ParseInput($Text, [ref]$tokens, [ref]$errors)
    if ($null -eq $tokens -or $tokens.Count -eq 0) {
        return $Text
    }
    $chars = $Text.ToCharArray()
    foreach ($tok in $tokens) {
        if ($tok.Kind -eq [System.Management.Automation.Language.TokenKind]::Comment) {
            $start = [Math]::Max(0, [int]$tok.Extent.StartOffset)
            $end = [Math]::Min($chars.Length, [int]$tok.Extent.EndOffset)
            for ($idx = $start; $idx -lt $end; $idx++) {
                if ($chars[$idx] -ne "`r" -and $chars[$idx] -ne "`n") {
                    $chars[$idx] = ' '
                }
            }
        }
    }
    return (New-Object string (,$chars))
}

function Remove-JavaScriptComments {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Text
    )

    if ($Text.Length -eq 0) {
        return ''
    }

    $regexKeywords = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::Ordinal)
    foreach ($kw in @('return', 'case', 'throw', 'else', 'do', 'in', 'of', 'typeof', 'void', 'delete', 'await', 'yield', 'new', 'instanceof', 'export', 'default')) {
        [void]$regexKeywords.Add($kw)
    }
    $regexPunct = New-Object 'System.Collections.Generic.HashSet[char]'
    foreach ($pc in [char[]]@('=', '(', '[', ',', ';', ':', '!', '&', '|', '?', '{', '}', '~', '^', '+', '-', '*', '%', '<', '>')) {
        [void]$regexPunct.Add($pc)
    }

    $chars = $Text.ToCharArray()
    $len = $chars.Length
    $i = 0
    $inTemplate = $false
    $interpStack = New-Object 'System.Collections.Generic.Stack[int]'
    $expectRegex = $true
    $prevWasDot = $false

    while ($i -lt $len) {
        $ch = $chars[$i]

        if ($inTemplate) {
            if ($ch -eq '\') {
                $i += 2
                continue
            }
            if ($ch -eq '`') {
                $inTemplate = $false
                $expectRegex = $false
                $prevWasDot = $false
                $i++
                continue
            }
            if ($ch -eq '$' -and ($i + 1) -lt $len -and $chars[$i + 1] -eq '{') {
                $interpStack.Push(1)
                $inTemplate = $false
                $expectRegex = $true
                $prevWasDot = $false
                $i += 2
                continue
            }
            $i++
            continue
        }

        if ($ch -eq ' ' -or $ch -eq "`t" -or $ch -eq "`r" -or $ch -eq "`n" -or $ch -eq "`v" -or $ch -eq "`f") {
            $i++
            continue
        }

        if ($ch -eq '/') {
            if (($i + 1) -lt $len -and $chars[$i + 1] -eq '/') {
                $chars[$i] = ' '
                $chars[$i + 1] = ' '
                $i += 2
                while ($i -lt $len -and $chars[$i] -ne "`r" -and $chars[$i] -ne "`n") {
                    $chars[$i] = ' '
                    $i++
                }
                continue
            }
            if (($i + 1) -lt $len -and $chars[$i + 1] -eq '*') {
                $chars[$i] = ' '
                $chars[$i + 1] = ' '
                $i += 2
                while ($i -lt $len) {
                    if ($chars[$i] -eq '*' -and ($i + 1) -lt $len -and $chars[$i + 1] -eq '/') {
                        $chars[$i] = ' '
                        $chars[$i + 1] = ' '
                        $i += 2
                        break
                    }
                    if ($chars[$i] -ne "`r" -and $chars[$i] -ne "`n") {
                        $chars[$i] = ' '
                    }
                    $i++
                }
                continue
            }

            if ($expectRegex) {
                $i++
                $inCharClass = $false
                while ($i -lt $len) {
                    $rc = $chars[$i]
                    if ($rc -eq "`r" -or $rc -eq "`n") {
                        break
                    }
                    if ($rc -eq '\') {
                        if (($i + 1) -lt $len -and $chars[$i + 1] -ne "`r" -and $chars[$i + 1] -ne "`n") {
                            $i += 2
                        }
                        else {
                            $i++
                        }
                        continue
                    }
                    if ($rc -eq '[') {
                        $inCharClass = $true
                    }
                    elseif ($rc -eq ']' -and $inCharClass) {
                        $inCharClass = $false
                    }
                    elseif ($rc -eq '/' -and (-not $inCharClass)) {
                        $i++
                        while ($i -lt $len -and (($chars[$i] -ge 'a' -and $chars[$i] -le 'z') -or ($chars[$i] -ge 'A' -and $chars[$i] -le 'Z'))) {
                            $i++
                        }
                        break
                    }
                    $i++
                }
                $expectRegex = $false
                $prevWasDot = $false
                continue
            }

            if (($i + 1) -lt $len -and $chars[$i + 1] -eq '=') {
                $i += 2
            }
            else {
                $i++
            }
            $expectRegex = $true
            $prevWasDot = $false
            continue
        }

        if ($ch -eq "'" -or $ch -eq '"') {
            $quote = $ch
            $i++
            while ($i -lt $len) {
                $sc = $chars[$i]
                if ($sc -eq "`r" -or $sc -eq "`n") {
                    break
                }
                if ($sc -eq '\') {
                    $i += 2
                    continue
                }
                $i++
                if ($sc -eq $quote) {
                    break
                }
            }
            $expectRegex = $false
            $prevWasDot = $false
            continue
        }

        if ($ch -eq '`') {
            $inTemplate = $true
            $prevWasDot = $false
            $i++
            continue
        }

        if ($ch -eq '{') {
            if ($interpStack.Count -gt 0) {
                $interpStack.Push($interpStack.Pop() + 1)
            }
            $expectRegex = $true
            $prevWasDot = $false
            $i++
            continue
        }

        if ($ch -eq '}') {
            if ($interpStack.Count -gt 0) {
                $depth = $interpStack.Pop() - 1
                if ($depth -eq 0) {
                    $inTemplate = $true
                    $prevWasDot = $false
                    $i++
                    continue
                }
                $interpStack.Push($depth)
            }
            $expectRegex = $true
            $prevWasDot = $false
            $i++
            continue
        }

        if ($ch -eq '.' ) {
            if (($i + 2) -lt $len -and $chars[$i + 1] -eq '.' -and $chars[$i + 2] -eq '.') {
                $i += 3
                $expectRegex = $true
                $prevWasDot = $false
                continue
            }
            if (($i + 1) -lt $len -and $chars[$i + 1] -ge '0' -and $chars[$i + 1] -le '9') {
                $i++
                while ($i -lt $len -and ([char]::IsLetterOrDigit($chars[$i]) -or $chars[$i] -eq '_')) {
                    $i++
                }
                $expectRegex = $false
                $prevWasDot = $false
                continue
            }
            $expectRegex = $false
            $prevWasDot = $true
            $i++
            continue
        }

        if ($ch -ge '0' -and $ch -le '9') {
            $i++
            while ($i -lt $len) {
                $nc = $chars[$i]
                if ([char]::IsLetterOrDigit($nc) -or $nc -eq '_' -or $nc -eq '.') {
                    $i++
                    continue
                }
                if (($nc -eq '+' -or $nc -eq '-') -and $i -gt 0 -and ($chars[$i - 1] -eq 'e' -or $chars[$i - 1] -eq 'E')) {
                    $i++
                    continue
                }
                break
            }
            $expectRegex = $false
            $prevWasDot = $false
            continue
        }

        if ([char]::IsLetter($ch) -or $ch -eq '_' -or $ch -eq '$') {
            $startId = $i
            $i++
            while ($i -lt $len -and ([char]::IsLetterOrDigit($chars[$i]) -or $chars[$i] -eq '_' -or $chars[$i] -eq '$')) {
                $i++
            }
            $ident = New-Object string ($chars, $startId, ($i - $startId))
            if ((-not $prevWasDot) -and $regexKeywords.Contains($ident)) {
                $expectRegex = $true
            }
            else {
                $expectRegex = $false
            }
            $prevWasDot = $false
            continue
        }

        if ($ch -eq '+' -and ($i + 1) -lt $len -and $chars[$i + 1] -eq '+') {
            $i += 2
            $prevWasDot = $false
            continue
        }
        if ($ch -eq '-' -and ($i + 1) -lt $len -and $chars[$i + 1] -eq '-') {
            $i += 2
            $prevWasDot = $false
            continue
        }
        if ($ch -eq '=' -and ($i + 1) -lt $len -and $chars[$i + 1] -eq '>') {
            $i += 2
            $expectRegex = $true
            $prevWasDot = $false
            continue
        }
        if ($ch -eq '?' -and ($i + 1) -lt $len -and $chars[$i + 1] -eq '.') {
            $i += 2
            $expectRegex = $false
            $prevWasDot = $true
            continue
        }

        if ($regexPunct.Contains($ch)) {
            $expectRegex = $true
        }
        else {
            $expectRegex = $false
        }
        $prevWasDot = $false
        $i++
    }

    return (New-Object string (,$chars))
}

function Remove-CSharpComments {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Text
    )

    if ($Text.Length -eq 0) {
        return ''
    }

    $chars = $Text.ToCharArray()
    $len = $chars.Length
    $i = 0
    $interpStack = New-Object 'System.Collections.Generic.Stack[object]'

    $scanCSharpString = {
        param([int]$StartIdx, [bool]$IsVerbatim, [bool]$IsInterpolated)
        $idx = $StartIdx
        while ($idx -lt $len) {
            $sc = $chars[$idx]
            if ($IsVerbatim) {
                if ($sc -eq '"') {
                    if (($idx + 1) -lt $len -and $chars[$idx + 1] -eq '"') {
                        $idx += 2
                        continue
                    }
                    return @{ Next = ($idx + 1); EnteredInterp = $false }
                }
            }
            else {
                if ($sc -eq '\') {
                    $idx += 2
                    continue
                }
                if ($sc -eq '"') {
                    return @{ Next = ($idx + 1); EnteredInterp = $false }
                }
                if ($sc -eq "`r" -or $sc -eq "`n") {
                    return @{ Next = $idx; EnteredInterp = $false }
                }
            }

            if ($IsInterpolated -and $sc -eq '{') {
                if (($idx + 1) -lt $len -and $chars[$idx + 1] -eq '{') {
                    $idx += 2
                    continue
                }
                return @{ Next = ($idx + 1); EnteredInterp = $true }
            }
            if ($IsInterpolated -and $sc -eq '}' -and ($idx + 1) -lt $len -and $chars[$idx + 1] -eq '}') {
                $idx += 2
                continue
            }
            $idx++
        }
        return @{ Next = $len; EnteredInterp = $false }
    }

    while ($i -lt $len) {
        $ch = $chars[$i]

        if ($ch -eq '/' -and ($i + 1) -lt $len) {
            if ($chars[$i + 1] -eq '/') {
                $chars[$i] = ' '
                $chars[$i + 1] = ' '
                $i += 2
                while ($i -lt $len -and $chars[$i] -ne "`r" -and $chars[$i] -ne "`n") {
                    $chars[$i] = ' '
                    $i++
                }
                continue
            }
            if ($chars[$i + 1] -eq '*') {
                $chars[$i] = ' '
                $chars[$i + 1] = ' '
                $i += 2
                while ($i -lt $len) {
                    if ($chars[$i] -eq '*' -and ($i + 1) -lt $len -and $chars[$i + 1] -eq '/') {
                        $chars[$i] = ' '
                        $chars[$i + 1] = ' '
                        $i += 2
                        break
                    }
                    if ($chars[$i] -ne "`r" -and $chars[$i] -ne "`n") {
                        $chars[$i] = ' '
                    }
                    $i++
                }
                continue
            }
        }

        if ($ch -eq '{' -and $interpStack.Count -gt 0) {
            $top = $interpStack.Peek()
            $top.Depth++
            $i++
            continue
        }

        if ($ch -eq '}' -and $interpStack.Count -gt 0) {
            $top = $interpStack.Peek()
            $top.Depth--
            $i++
            if ($top.Depth -eq 0) {
                $popped = $interpStack.Pop()
                $res = & $scanCSharpString $i ([bool]$popped.Verbatim) $true
                $i = $res.Next
                if ($res.EnteredInterp) {
                    $interpStack.Push([pscustomobject]@{ Verbatim = $popped.Verbatim; Depth = 1 })
                }
            }
            continue
        }

        if ($ch -eq "'" ) {
            $i++
            while ($i -lt $len) {
                $cc = $chars[$i]
                if ($cc -eq "`r" -or $cc -eq "`n") { break }
                if ($cc -eq '\') { $i += 2; continue }
                $i++
                if ($cc -eq "'") { break }
            }
            continue
        }

        if ($ch -eq '$' -and ($i + 1) -lt $len -and $chars[$i + 1] -eq '@' -and ($i + 2) -lt $len -and $chars[$i + 2] -eq '"') {
            $res = & $scanCSharpString ($i + 3) $true $true
            $i = $res.Next
            if ($res.EnteredInterp) {
                $interpStack.Push([pscustomobject]@{ Verbatim = $true; Depth = 1 })
            }
            continue
        }
        if ($ch -eq '@' -and ($i + 1) -lt $len -and $chars[$i + 1] -eq '$' -and ($i + 2) -lt $len -and $chars[$i + 2] -eq '"') {
            $res = & $scanCSharpString ($i + 3) $true $true
            $i = $res.Next
            if ($res.EnteredInterp) {
                $interpStack.Push([pscustomobject]@{ Verbatim = $true; Depth = 1 })
            }
            continue
        }
        if ($ch -eq '@' -and ($i + 1) -lt $len -and $chars[$i + 1] -eq '"') {
            $res = & $scanCSharpString ($i + 2) $true $false
            $i = $res.Next
            continue
        }
        if ($ch -eq '$' -and ($i + 1) -lt $len -and $chars[$i + 1] -eq '"') {
            $res = & $scanCSharpString ($i + 2) $false $true
            $i = $res.Next
            if ($res.EnteredInterp) {
                $interpStack.Push([pscustomobject]@{ Verbatim = $false; Depth = 1 })
            }
            continue
        }
        if ($ch -eq '"') {
            $res = & $scanCSharpString ($i + 1) $false $false
            $i = $res.Next
            continue
        }

        $i++
    }

    return (New-Object string (,$chars))
}

function Remove-PythonCommentsFallback {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Text
    )

    if ($Text.Length -eq 0) {
        return ''
    }

    $chars = $Text.ToCharArray()
    $len = $chars.Length
    $i = 0

    while ($i -lt $len) {
        $ch = $chars[$i]

        if ($ch -eq '#') {
            $chars[$i] = ' '
            $i++
            while ($i -lt $len -and $chars[$i] -ne "`r" -and $chars[$i] -ne "`n") {
                $chars[$i] = ' '
                $i++
            }
            continue
        }

        if ($ch -eq "'" -or $ch -eq '"') {
            $q = $ch
            $isTriple = (($i + 2) -lt $len -and $chars[$i + 1] -eq $q -and $chars[$i + 2] -eq $q)
            if ($isTriple) {
                $i += 3
                while ($i -lt $len) {
                    if ($chars[$i] -eq '\') {
                        $i += 2
                        continue
                    }
                    if ($chars[$i] -eq $q -and ($i + 2) -lt $len -and $chars[$i + 1] -eq $q -and $chars[$i + 2] -eq $q) {
                        $i += 3
                        break
                    }
                    $i++
                }
            }
            else {
                $i++
                while ($i -lt $len) {
                    if ($chars[$i] -eq "`r" -or $chars[$i] -eq "`n") {
                        break
                    }
                    if ($chars[$i] -eq '\') {
                        $i += 2
                        continue
                    }
                    $sc = $chars[$i]
                    $i++
                    if ($sc -eq $q) {
                        break
                    }
                }
            }
            continue
        }

        $i++
    }

    return (New-Object string (,$chars))
}

function Invoke-PythonBatchCommentStrip {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$PythonExe,
        [Parameter(Mandatory = $true)][string[]]$FullPaths
    )

    $results = @{}
    if ($FullPaths.Count -eq 0) {
        return $results
    }

    $pyScript = @'
import io, json, sys, tokenize

paths = json.loads(sys.stdin.read())
out = {}
for p in paths:
    try:
        with open(p, "rb") as f:
            raw = f.read()
        if raw.startswith(b"\xef\xbb\xbf"):
            raw = raw[3:]
        text = raw.decode("utf-8")
        norm = text.replace("\r\n", "\n").replace("\r", "\n")
        lines = norm.splitlines(True)
        spans = []
        for tok in tokenize.generate_tokens(io.StringIO(norm).readline):
            if tok.type == tokenize.COMMENT:
                spans.append((tok.start[0], tok.start[1], tok.end[0], tok.end[1]))
        for srow, scol, erow, ecol in spans:
            if srow == erow and 1 <= srow <= len(lines):
                line = lines[srow - 1]
                lines[srow - 1] = line[:scol] + (" " * (ecol - scol)) + line[ecol:]
        out[p] = {"ok": True, "stripped": "".join(lines)}
    except Exception:
        out[p] = {"ok": False}
sys.stdout.write(json.dumps(out))
'@

    $payloadJson = ConvertTo-Json -InputObject @($FullPaths) -Compress
    $pyB64 = [System.Convert]::ToBase64String($script:SlocUtf8NoBom.GetBytes($pyScript))
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $PythonExe
    $psi.Arguments = "-B -c `"import base64; exec(base64.b64decode('$pyB64').decode('utf-8'))`""
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = $script:SlocUtf8NoBom
    $psi.StandardErrorEncoding = $script:SlocUtf8NoBom

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    try {
        if (-not $proc.Start()) {
            return $results
        }
        $stdinBytes = $script:SlocUtf8NoBom.GetBytes($payloadJson)
        if ($stdinBytes.Length -gt 0) {
            $proc.StandardInput.BaseStream.Write($stdinBytes, 0, $stdinBytes.Length)
            $proc.StandardInput.BaseStream.Flush()
        }
        $proc.StandardInput.Close()
        $outTask = $proc.StandardOutput.ReadToEndAsync()
        $errTask = $proc.StandardError.ReadToEndAsync()
        $proc.WaitForExit()
        $stdOut = $outTask.Result
        [void]$errTask.Result
        if ($proc.ExitCode -ne 0 -or [string]::IsNullOrWhiteSpace($stdOut)) {
            return $results
        }
        $parsed = $stdOut | ConvertFrom-Json
        if ($null -ne $parsed) {
            foreach ($prop in $parsed.PSObject.Properties) {
                $results[$prop.Name] = $prop.Value
            }
        }
    }
    catch {
        return @{}
    }
    finally {
        try { $proc.Dispose() } catch {}
    }

    return $results
}

function Remove-CssComments {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Text
    )

    if ($Text.Length -eq 0) {
        return ''
    }

    $chars = $Text.ToCharArray()
    $len = $chars.Length
    $i = 0

    while ($i -lt $len) {
        $ch = $chars[$i]
        if ($ch -eq "'" -or $ch -eq '"') {
            $q = $ch
            $i++
            while ($i -lt $len) {
                if ($chars[$i] -eq '\') {
                    $i += 2
                    continue
                }
                $sc = $chars[$i]
                $i++
                if ($sc -eq $q) {
                    break
                }
            }
            continue
        }

        if ($ch -eq '/' -and ($i + 1) -lt $len -and $chars[$i + 1] -eq '*') {
            $chars[$i] = ' '
            $chars[$i + 1] = ' '
            $i += 2
            while ($i -lt $len) {
                if ($chars[$i] -eq '*' -and ($i + 1) -lt $len -and $chars[$i + 1] -eq '/') {
                    $chars[$i] = ' '
                    $chars[$i + 1] = ' '
                    $i += 2
                    break
                }
                if ($chars[$i] -ne "`r" -and $chars[$i] -ne "`n") {
                    $chars[$i] = ' '
                }
                $i++
            }
            continue
        }

        $i++
    }

    return (New-Object string (,$chars))
}

function Remove-HtmlComments {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Text
    )

    if ($Text.Length -eq 0) {
        return ''
    }

    $chars = $Text.ToCharArray()
    $len = $chars.Length
    $i = 0
    $inTag = $false

    while ($i -lt $len) {
        $ch = $chars[$i]

        if ($inTag) {
            if ($ch -eq "'" -or $ch -eq '"') {
                $q = $ch
                $i++
                while ($i -lt $len) {
                    $sc = $chars[$i]
                    $i++
                    if ($sc -eq $q) {
                        break
                    }
                }
                continue
            }
            if ($ch -eq '>') {
                $inTag = $false
            }
            $i++
            continue
        }

        if ($ch -eq '<' -and ($i + 3) -lt $len -and $chars[$i + 1] -eq '!' -and $chars[$i + 2] -eq '-' -and $chars[$i + 3] -eq '-') {
            $chars[$i] = ' '
            $chars[$i + 1] = ' '
            $chars[$i + 2] = ' '
            $chars[$i + 3] = ' '
            $i += 4
            while ($i -lt $len) {
                if ($chars[$i] -eq '-' -and ($i + 2) -lt $len -and $chars[$i + 1] -eq '-' -and $chars[$i + 2] -eq '>') {
                    $chars[$i] = ' '
                    $chars[$i + 1] = ' '
                    $chars[$i + 2] = ' '
                    $i += 3
                    break
                }
                if ($chars[$i] -ne "`r" -and $chars[$i] -ne "`n") {
                    $chars[$i] = ' '
                }
                $i++
            }
            continue
        }

        if ($ch -eq '<' -and ($i + 1) -lt $len) {
            $nextCh = $chars[$i + 1]
            if ([char]::IsLetter($nextCh) -or $nextCh -eq '/' -or $nextCh -eq '!' -or $nextCh -eq '?') {
                $inTag = $true
            }
        }

        $i++
    }

    return (New-Object string (,$chars))
}

function Remove-YamlComments {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Text
    )

    if ($Text.Length -eq 0) {
        return ''
    }

    $norm = $Text.Replace("`r`n", "`n").Replace("`r", "`n")
    $hasTrailingNl = $norm.EndsWith("`n")
    $lines = Get-PhysicalLines -Text $norm
    $outLines = New-Object 'System.Collections.Generic.List[string]'

    $inBlockScalar = $false
    $blockHeaderIndent = -1
    $inSingleQuote = $false
    $inDoubleQuote = $false

    foreach ($line in $lines) {
        if ($inBlockScalar) {
            if ($line.Trim().Length -eq 0) {
                $outLines.Add($line)
                continue
            }
            $indent = 0
            while ($indent -lt $line.Length -and $line[$indent] -eq ' ') {
                $indent++
            }
            if ($indent -le $blockHeaderIndent) {
                $inBlockScalar = $false
            }
            else {
                $outLines.Add($line)
                continue
            }
        }

        $chars = $line.ToCharArray()
        $len = $chars.Length
        $commentStart = -1
        $i = 0
        while ($i -lt $len) {
            $ch = $chars[$i]
            if ($inSingleQuote) {
                if ($ch -eq "'") {
                    if (($i + 1) -lt $len -and $chars[$i + 1] -eq "'") {
                        $i += 2
                        continue
                    }
                    $inSingleQuote = $false
                }
                $i++
                continue
            }
            if ($inDoubleQuote) {
                if ($ch -eq '\') {
                    $i += 2
                    continue
                }
                if ($ch -eq '"') {
                    $inDoubleQuote = $false
                }
                $i++
                continue
            }

            if ($ch -eq "'") {
                $inSingleQuote = $true
                $i++
                continue
            }
            if ($ch -eq '"') {
                $inDoubleQuote = $true
                $i++
                continue
            }
            if ($ch -eq '#') {
                if ($i -eq 0 -or $chars[$i - 1] -eq ' ' -or $chars[$i - 1] -eq "`t") {
                    $commentStart = $i
                    break
                }
            }
            $i++
        }

        $cleanLine = if ($commentStart -ge 0) {
            for ($k = $commentStart; $k -lt $len; $k++) {
                $chars[$k] = ' '
            }
            (New-Object string (,$chars))
        }
        else {
            $line
        }

        if (-not $inSingleQuote -and -not $inDoubleQuote) {
            $nonCommentPrefix = if ($commentStart -ge 0) { $line.Substring(0, $commentStart) } else { $line }
            $trimmedRight = $nonCommentPrefix.TrimEnd(' ', "`t")
            if ($trimmedRight -match '(?:^|:\s+|-\s+)([|>](?:[+-][1-9]?|[1-9][+-]?)?)$') {
                $hIndent = 0
                while ($hIndent -lt $line.Length -and $line[$hIndent] -eq ' ') {
                    $hIndent++
                }
                $inBlockScalar = $true
                $blockHeaderIndent = $hIndent
            }
        }

        $outLines.Add($cleanLine)
    }

    $joined = $outLines.ToArray() -join "`n"
    if ($hasTrailingNl) {
        $joined += "`n"
    }
    return $joined
}

function Write-Utf8NoBomFile {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Content
    )

    if (Test-Path -LiteralPath 'Function:\Write-FileAtomicUtf8') {
        Write-FileAtomicUtf8 -Path $Path -Content $Content -EnsureParentDir
        return
    }

    $fullPath = [System.IO.Path]::GetFullPath($Path)
    $parentDir = [System.IO.Path]::GetDirectoryName($fullPath)
    if (-not [string]::IsNullOrWhiteSpace($parentDir) -and (-not [System.IO.Directory]::Exists($parentDir))) {
        [void][System.IO.Directory]::CreateDirectory($parentDir)
    }
    [System.IO.File]::WriteAllText($fullPath, $Content, $script:SlocUtf8NoBom)
}

$resolvedRootRaw = (Resolve-Path -LiteralPath $RepoRoot).Path.TrimEnd('\', '/')
$resolvedRoot = if ($resolvedRootRaw -match '^[A-Za-z]:$') { "$resolvedRootRaw\" } else { $resolvedRootRaw }
$resolvedRepoName = Resolve-SlocRepoName -RootPath $resolvedRoot -ExplicitRepoName $RepoName
$resolvedOutputPath = if ([string]::IsNullOrWhiteSpace($OutputPath)) {
    Join-Path $resolvedRoot 'SLoC.md'
}
else {
    [System.IO.Path]::GetFullPath($OutputPath)
}

$excludedRelOutput = ''
$rootWithSlash = $resolvedRootRaw + '\'
if ($resolvedOutputPath.StartsWith($rootWithSlash, [System.StringComparison]::OrdinalIgnoreCase)) {
    $excludedRelOutput = ($resolvedOutputPath.Substring($rootWithSlash.Length) -replace '\\', '/').TrimStart('/')
}

$features = Resolve-FeatureMap -TargetRepoName $resolvedRepoName -CustomMapPath $FeatureMapPath
$allRelFiles = Get-RepoTrackedAndUntrackedFiles -RootPath $resolvedRoot -TargetRepoName $resolvedRepoName -ExcludedRelOutput $excludedRelOutput

$codeExtSet = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
foreach ($ext in @('.ps1', '.psm1', '.psd1', '.js', '.mjs', '.py', '.cs', '.html', '.css', '.yml', '.yaml')) {
    [void]$codeExtSet.Add($ext)
}

$codeEntries = New-Object System.Collections.Generic.List[object]
$docEntries = New-Object System.Collections.Generic.List[object]
$pyFullPaths = New-Object System.Collections.Generic.List[string]

foreach ($rel in $allRelFiles) {
    $ext = [System.IO.Path]::GetExtension($rel).ToLowerInvariant()
    $fullPath = Join-Path $resolvedRoot ($rel -replace '/', '\')
    if ($ext -eq '.md') {
        $docEntries.Add([pscustomobject]@{
            RelativePath = $rel
            FullPath     = $fullPath
        })
        continue
    }
    if ($codeExtSet.Contains($ext)) {
        $isTest = ($rel -match '(?i)^tests/') -or
            ($rel -ieq 'scripts/screenshots/capture-screenshots.mjs') -or
            ($rel -ieq 'scripts/screenshots/Capture-ModalScreenshots.ps1')
        $category = if ($isTest) { 'Tests' } else { 'Implementation' }
        $codeEntries.Add([pscustomobject]@{
            RelativePath = $rel
            FullPath     = $fullPath
            Extension    = $ext
            Category     = $category
        })
        if ($ext -eq '.py') {
            $pyFullPaths.Add($fullPath)
        }
    }
}

$pyStrippedMap = @{}
if ($pyFullPaths.Count -gt 0 -and (Test-Path -LiteralPath 'Function:\Resolve-PythonToolCommand')) {
    $pyExe = Resolve-PythonToolCommand -Optional
    if (-not [string]::IsNullOrWhiteSpace($pyExe)) {
        $pyStrippedMap = Invoke-PythonBatchCommentStrip -PythonExe $pyExe -FullPaths @($pyFullPaths.ToArray())
    }
}

$fileMetrics = New-Object System.Collections.Generic.List[object]

$implFilesCount = 0
$implSlocWith = 0
$implSlocWithout = 0
$testsFilesCount = 0
$testsSlocWith = 0
$testsSlocWithout = 0

foreach ($ce in $codeEntries) {
    $matchedFeatures = New-Object System.Collections.Generic.List[object]
    foreach ($feat in $features) {
        $patterns = if ($ce.Category -eq 'Tests') { $feat.TestsRegexes } else { $feat.ImplRegexes }
        $isMatch = $false
        foreach ($rx in $patterns) {
            if ($rx.IsMatch($ce.RelativePath)) {
                $isMatch = $true
                break
            }
        }
        if ($isMatch) {
            $matchedFeatures.Add($feat)
        }
    }

    if ($matchedFeatures.Count -eq 0) {
        throw "Unmapped $($ce.Category) file '$($ce.RelativePath)' for repository '$resolvedRepoName'."
    }
    if ($matchedFeatures.Count -gt 1) {
        $names = @($matchedFeatures | ForEach-Object { $_.Name }) -join ', '
        throw "Overlapping feature mapping for $($ce.Category) file '$($ce.RelativePath)' ($names) in repository '$resolvedRepoName'."
    }

    $targetFeature = $matchedFeatures[0]
    $rawText = Read-Utf8TextNoBomAware -Path $ce.FullPath
    $slocWith = Measure-NonBlankLines -Text $rawText

    $strippedText = switch ($ce.Extension) {
        { $_ -in @('.ps1', '.psm1', '.psd1') } { Remove-PowerShellComments -Text $rawText }
        { $_ -in @('.js', '.mjs') } { Remove-JavaScriptComments -Text $rawText }
        '.cs' { Remove-CSharpComments -Text $rawText }
        '.py' {
            if ($pyStrippedMap.ContainsKey($ce.FullPath) -and $null -ne $pyStrippedMap[$ce.FullPath] -and [bool]$pyStrippedMap[$ce.FullPath].ok) {
                [string]$pyStrippedMap[$ce.FullPath].stripped
            }
            else {
                Remove-PythonCommentsFallback -Text $rawText
            }
        }
        '.css' { Remove-CssComments -Text $rawText }
        '.html' { Remove-HtmlComments -Text $rawText }
        { $_ -in @('.yml', '.yaml') } { Remove-YamlComments -Text $rawText }
        default { $rawText }
    }

    $slocWithout = Measure-NonBlankLines -Text $strippedText

    if ($ce.Category -eq 'Tests') {
        $testsFilesCount++
        $testsSlocWith += $slocWith
        $testsSlocWithout += $slocWithout
        $targetFeature.TestsFiles++
        $targetFeature.TestsSlocWith += $slocWith
        $targetFeature.TestsSlocNoCom += $slocWithout
    }
    else {
        $implFilesCount++
        $implSlocWith += $slocWith
        $implSlocWithout += $slocWithout
        $targetFeature.ImplFiles++
        $targetFeature.ImplSlocWith += $slocWith
        $targetFeature.ImplSlocNoComm += $slocWithout
    }

    $fileMetrics.Add([pscustomobject]@{
        RelativePath        = $ce.RelativePath
        Category            = $ce.Category
        Feature             = $targetFeature.Name
        Language            = $ce.Extension.TrimStart('.')
        SlocWithComments    = $slocWith
        SlocWithoutComments = $slocWithout
        Lines               = (Get-PhysicalLines -Text $rawText).Count
        Words               = 0
    })
}

$docsFilesCount = 0
$docsLines = 0
$docsWords = 0

foreach ($de in $docEntries) {
    $rawDoc = Read-Utf8TextNoBomAware -Path $de.FullPath
    $lineCount = (Get-PhysicalLines -Text $rawDoc).Count
    $wordCount = [regex]::Matches($rawDoc, '\b[\p{L}\p{N}_]+\b').Count

    $docsFilesCount++
    $docsLines += $lineCount
    $docsWords += $wordCount

    $fileMetrics.Add([pscustomobject]@{
        RelativePath        = $de.RelativePath
        Category            = 'Documentation'
        Feature             = ''
        Language            = 'md'
        SlocWithComments    = 0
        SlocWithoutComments = 0
        Lines               = $lineCount
        Words               = $wordCount
    })
}

$mdLines = New-Object 'System.Collections.Generic.List[string]'
$mdLines.Add("# Codebase SLoC Summary ($resolvedRepoName)")
$mdLines.Add('')
$mdLines.Add('Measured directly from repository source, test, and documentation files via shared/test/Update-RepoSlocDoc.ps1 (or test/Update-RepoSlocDoc.ps1 in PluginCommon).')
$mdLines.Add('')
$mdLines.Add('## Measurement Scope')
$mdLines.Add('')
$mdLines.Add('- Included code languages: PowerShell (ps1, psm1, psd1), JavaScript/ESM (js, mjs), Python (py), C# (cs), HTML (html), CSS (css), and YAML (yml, yaml).')
$mdLines.Add('- Excluded paths and non-code assets: .git, dist, node_modules, Python caches, shared submodule in consumer repositories, SLoC.md itself, and non-code config/data/binary assets (json, toml, svg, png, LICENSE, .gitignore, .gitmodules).')
$mdLines.Add('- Comment stripping: PowerShell uses the PowerShell AST Parser tokenizer, Python uses stdlib tokenize.generate_tokens with a state-machine fallback, and JavaScript/ESM, C#, CSS, HTML, and YAML use deterministic character-level state machines (preserving string literals, template interpolations, regex literals, and YAML block scalars).')
$mdLines.Add('- Documentation metrics: physical lines and full-text word tokens across included Markdown files (excluding SLoC.md).')
$mdLines.Add('')
$mdLines.Add('## Overview')
$mdLines.Add('')
$mdLines.Add('| Category | Files | SLoC (with comments) | SLoC (without comments) | Lines | Words |')
$mdLines.Add('| :--- | ---: | ---: | ---: | ---: | ---: |')
$mdLines.Add("| Implementation | $implFilesCount | $implSlocWith | $implSlocWithout | — | — |")
$mdLines.Add("| Tests | $testsFilesCount | $testsSlocWith | $testsSlocWithout | — | — |")
$mdLines.Add("| Documentation | $docsFilesCount | — | — | $docsLines | $docsWords |")
$mdLines.Add('')
$mdLines.Add('## Per-Feature Breakdown')
$mdLines.Add('')
$mdLines.Add('| Feature / Module | Implementation Files | Implementation SLoC (with comments) | Tests Files | Tests SLoC (with comments) |')
$mdLines.Add('| :--- | ---: | ---: | ---: | ---: |')

$featureResults = New-Object 'System.Collections.Generic.List[object]'
foreach ($feat in $features) {
    $mdLines.Add("| $($feat.Name) | $($feat.ImplFiles) | $($feat.ImplSlocWith) | $($feat.TestsFiles) | $($feat.TestsSlocWith) |")
    $featureResults.Add([pscustomobject]@{
        Name                           = $feat.Name
        ImplementationFiles            = $feat.ImplFiles
        ImplementationSlocWithComments = $feat.ImplSlocWith
        ImplementationSlocNoComments   = $feat.ImplSlocNoComm
        TestsFiles                     = $feat.TestsFiles
        TestsSlocWithComments          = $feat.TestsSlocWith
        TestsSlocNoComments            = $feat.TestsSlocNoCom
    })
}

$markdownContent = ($mdLines.ToArray() -join "`n") + "`n"
$expectedBytes = $script:SlocUtf8NoBom.GetBytes($markdownContent)

$hasDrift = $true
if ([System.IO.File]::Exists($resolvedOutputPath)) {
    $existingBytes = [System.IO.File]::ReadAllBytes($resolvedOutputPath)
    if ($existingBytes.Length -eq $expectedBytes.Length) {
        $same = $true
        for ($bi = 0; $bi -lt $existingBytes.Length; $bi++) {
            if ($existingBytes[$bi] -ne $expectedBytes[$bi]) {
                $same = $false
                break
            }
        }
        $hasDrift = -not $same
    }
}

$resultObj = [pscustomobject]@{
    RepoName   = $resolvedRepoName
    RepoRoot   = $resolvedRoot
    OutputPath = $resolvedOutputPath
    Changed    = [bool]$hasDrift
    Overview   = [pscustomobject]@{
        Implementation = [pscustomobject]@{
            Files               = $implFilesCount
            SlocWithComments    = $implSlocWith
            SlocWithoutComments = $implSlocWithout
        }
        Tests = [pscustomobject]@{
            Files               = $testsFilesCount
            SlocWithComments    = $testsSlocWith
            SlocWithoutComments = $testsSlocWithout
        }
        Documentation = [pscustomobject]@{
            Files = $docsFilesCount
            Lines = $docsLines
            Words = $docsWords
        }
    }
    Features   = @($featureResults.ToArray())
    Markdown   = $markdownContent
    Files      = @($fileMetrics.ToArray())
}

if ($Check) {
    if ($hasDrift) {
        Write-Host ("SLoC check failed: '{0}' differs from freshly computed metrics." -f $resolvedOutputPath) -ForegroundColor Red
        if ($PassThru) {
            Write-Output $resultObj
        }
        exit 1
    }
    Write-Host ("SLoC check passed: '{0}' is up to date." -f $resolvedOutputPath) -ForegroundColor Green
    if ($PassThru) {
        return $resultObj
    }
    return
}

if ($hasDrift) {
    Write-Utf8NoBomFile -Path $resolvedOutputPath -Content $markdownContent
}

if ($PassThru) {
    return $resultObj
}
