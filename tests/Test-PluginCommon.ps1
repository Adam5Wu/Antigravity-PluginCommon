#Requires -Version 5.1
<#
.SYNOPSIS
    Unit tests for ps/SafeDelete.ps1, ps/Mirror-PluginFiles.ps1, ps/Build-PluginRelease.ps1,
    and test/*.ps1 / test/checkSyntax.mjs helpers.
#>
[CmdletBinding(PositionalBinding = $false)]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repoRoot = Split-Path -Parent $PSScriptRoot
. (Join-Path $repoRoot 'ps\PsPrimitives.ps1')
. (Join-Path $repoRoot 'ps\SafeDelete.ps1')
. (Join-Path $repoRoot 'ps\FileAtomic.ps1')
. (Join-Path $repoRoot 'ps\ProcessLiveness.ps1')
. (Join-Path $repoRoot 'ps\Mirror-PluginFiles.ps1')
. (Join-Path $repoRoot 'test\TestCliResolvers.ps1')
. (Join-Path $repoRoot 'test\TestOrder.ps1')
. (Join-Path $repoRoot 'test\TestAssertions.ps1')
. (Join-Path $repoRoot 'test\TestPerfBudget.ps1')
. (Join-Path $repoRoot 'test\TestRunnerCore.ps1')

$buildScript = Join-Path $repoRoot 'ps\Build-PluginRelease.ps1'

Add-Type -AssemblyName System.IO.Compression.FileSystem

Initialize-TestSuiteState

$tempRoot = Join-Path ([System.IO.Path]::GetTempPath()) ('pc_ps_test_' + [Guid]::NewGuid().ToString('N'))
[void][System.IO.Directory]::CreateDirectory($tempRoot)

try {
    Register-TestCase 'SafeDelete: Remove-DirectoryReparseSafe unlinks junction without touching target' {
        $targetDir = Join-Path $tempRoot 'junc_target'
        [void][System.IO.Directory]::CreateDirectory($targetDir)
        $sentinel = Join-Path $targetDir 'keep_me.txt'
        [System.IO.File]::WriteAllText($sentinel, 'safe')

        $parentDir = Join-Path $tempRoot 'delete_parent'
        [void][System.IO.Directory]::CreateDirectory($parentDir)
        $roFile = Join-Path $parentDir 'readonly.txt'
        [System.IO.File]::WriteAllText($roFile, 'ro')
        [System.IO.File]::SetAttributes($roFile, [System.IO.FileAttributes]::ReadOnly)

        $junctionPath = Join-Path $parentDir 'link_to_target'
        New-Item -ItemType Junction -Path $junctionPath -Target $targetDir | Out-Null

        Remove-DirectoryReparseSafe -Path $parentDir
        Assert-True (-not (Test-Path -LiteralPath $parentDir)) 'Parent directory should be deleted'
        Assert-True ([System.IO.File]::Exists($sentinel)) 'Junction target sentinel file must remain intact'
        Assert-Equal ([System.IO.File]::ReadAllText($sentinel)) 'safe' 'Sentinel content intact'
    }

    Register-TestCase 'SafeDelete: Clear-DirectoryContentsReparseSafe preserves root and excludes' {
        $targetDir = Join-Path $tempRoot 'clear_junc_target'
        [void][System.IO.Directory]::CreateDirectory($targetDir)
        $sentinel = Join-Path $targetDir 'sentinel.txt'
        [System.IO.File]::WriteAllText($sentinel, 'untouched')

        $rootDir = Join-Path $tempRoot 'clear_root'
        [void][System.IO.Directory]::CreateDirectory($rootDir)
        [void][System.IO.Directory]::CreateDirectory((Join-Path $rootDir 'keep_dir'))
        [System.IO.File]::WriteAllText((Join-Path $rootDir 'keep_dir\a.txt'), 'a')
        [System.IO.File]::WriteAllText((Join-Path $rootDir 'drop.txt'), 'drop')
        New-Item -ItemType Junction -Path (Join-Path $rootDir 'drop_junc') -Target $targetDir | Out-Null

        Clear-DirectoryContentsReparseSafe -Path $rootDir -ExcludeNames @('keep_dir')
        Assert-True ([System.IO.Directory]::Exists($rootDir)) 'Root dir must remain'
        Assert-True ([System.IO.File]::Exists((Join-Path $rootDir 'keep_dir\a.txt'))) 'Excluded entry must remain'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $rootDir 'drop.txt'))) 'Unexcluded file must be removed'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $rootDir 'drop_junc'))) 'Junction must be unlinked'
        Assert-True ([System.IO.File]::Exists($sentinel)) 'Target sentinel must remain intact'
    }

    Register-TestCase 'SafeDelete: refuses drive roots and reparse root clear' {
        $threwRoot = $false
        try { Remove-DirectoryReparseSafe -Path 'C:\' } catch { $threwRoot = $true }
        Assert-True $threwRoot 'Must refuse C:\'

        $targetDir = Join-Path $tempRoot 'refuse_junc_target'
        [void][System.IO.Directory]::CreateDirectory($targetDir)
        $junc = Join-Path $tempRoot 'refuse_junc'
        New-Item -ItemType Junction -Path $junc -Target $targetDir | Out-Null
        $threwReparse = $false
        try { Clear-DirectoryContentsReparseSafe -Path $junc } catch { $threwReparse = $true }
        Assert-True $threwReparse 'Must refuse clearing contents of a reparse point'
        Remove-DirectoryReparseSafe -Path $junc
    }

    Register-TestCase 'Mirror-PluginFiles: Sync-PluginMirror excludes and prunes __pycache__ and *.pyc' {
        $src = Join-Path $tempRoot 'mirror_src'
        $dst = Join-Path $tempRoot 'mirror_dst'
        [void][System.IO.Directory]::CreateDirectory((Join-Path $src '__pycache__'))
        [System.IO.File]::WriteAllText((Join-Path $src 'mod.py'), 'print(1)')
        [System.IO.File]::WriteAllText((Join-Path $src '__pycache__\mod.cpython-313.pyc'), 'pyc')
        [System.IO.File]::WriteAllText((Join-Path $src 'stray.pyc'), 'pyc')

        [void][System.IO.Directory]::CreateDirectory((Join-Path $dst '__pycache__'))
        [System.IO.File]::WriteAllText((Join-Path $dst '__pycache__\stale.pyc'), 'stale')
        [System.IO.File]::WriteAllText((Join-Path $dst 'stale.pyc'), 'stale')
        [System.IO.File]::WriteAllText((Join-Path $dst 'old_file.py'), 'old')
        [System.IO.File]::WriteAllText((Join-Path $dst 'runtime.json'), '{"port":1}')
        [System.IO.File]::WriteAllText((Join-Path $dst 'sidecar.log'), 'log')

        $res = Sync-PluginMirror -SourceDir $src -DestDir $dst -Prune
        Assert-Equal $res.CopiedCount 1 'Only mod.py should be copied'
        Assert-True ([System.IO.File]::Exists((Join-Path $dst 'mod.py'))) 'mod.py copied'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $dst '__pycache__'))) 'Stale __pycache__ must be pruned'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $dst 'stale.pyc'))) 'Stale *.pyc must be pruned'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $dst 'old_file.py'))) 'Stale .py must be pruned'
        Assert-True ([System.IO.File]::Exists((Join-Path $dst 'runtime.json'))) 'runtime.json preserved'
        Assert-True ([System.IO.File]::Exists((Join-Path $dst 'sidecar.log'))) '*.log preserved'
    }

    Register-TestCase 'Mirror-PluginFiles: Sync-PluginBundleFiles + Test-PluginRegisteredLayout + Assert-SafePluginRoot' {
        $src = Join-Path $tempRoot 'bundle_src'
        $dst = Join-Path $tempRoot 'bundle_dst'
        foreach ($d in @('assets', 'docs', 'shared\js', 'sidecars\demo')) {
            [void][System.IO.Directory]::CreateDirectory((Join-Path $src $d))
        }
        [System.IO.File]::WriteAllText((Join-Path $src 'plugin.json'), '{"id":"demo-plugin","version":"1.0.0"}')
        [System.IO.File]::WriteAllText((Join-Path $src 'LICENSE'), 'MIT')
        [System.IO.File]::WriteAllText((Join-Path $src 'assets\logo.svg'), '<svg/>')
        [System.IO.File]::WriteAllText((Join-Path $src 'assets\screenshot.png'), 'png')
        [System.IO.File]::WriteAllText((Join-Path $src 'docs\ARCHITECTURE.md'), '# Arch')
        [System.IO.File]::WriteAllText((Join-Path $src 'sidecars\demo\main.mjs'), 'export {}')
        [System.IO.File]::WriteAllText((Join-Path $src 'shared\js\dataDir.mjs'), 'export {}')

        # Non-empty dir without plugin.json should be refused unless -AllowForce
        [void][System.IO.Directory]::CreateDirectory($dst)
        [System.IO.File]::WriteAllText((Join-Path $dst 'unrelated.txt'), 'keep')
        $threwUnsafe = $false
        try { Assert-SafePluginRoot -PluginRoot $dst -ExpectedPluginId 'demo-plugin' } catch { $threwUnsafe = $true }
        Assert-True $threwUnsafe 'Assert-SafePluginRoot must reject unrelated non-empty dir'

        Assert-SafePluginRoot -PluginRoot $dst -ExpectedPluginId 'demo-plugin' -AllowForce
        $sync = Sync-PluginBundleFiles `
            -SourceRoot $src `
            -DestRoot $dst `
            -BundleFiles @('plugin.json', 'LICENSE', 'assets\logo.svg', 'assets\screenshot.png', 'sidecars\demo\main.mjs') `
            -CopyMap @{ 'sidecars\demo\shared\js\dataDir.mjs' = 'shared\js\dataDir.mjs' } `
            -MirrorDirs @('docs') `
            -PruneDirs @('assets', 'docs', 'sidecars\demo') `
            -PreserveDestRelPaths @('sidecars\demo\sidecar.json')
        Assert-True ($sync.CopiedCount -ge 6) 'Expected copied files'
        Assert-True ([System.IO.File]::Exists((Join-Path $dst 'assets\screenshot.png'))) 'Bundled PNG screenshot must be copied'
        $valid = Test-PluginRegisteredLayout `
            -PluginRoot $dst `
            -RequiredRelPaths @('plugin.json', 'LICENSE', 'assets\logo.svg', 'assets\screenshot.png', 'docs\ARCHITECTURE.md', 'sidecars\demo\main.mjs', 'sidecars\demo\shared\js\dataDir.mjs') `
            -ThrowOnFailure
        Assert-True $valid 'Layout validation passed'
    }

    Register-TestCase 'Mirror-PluginFiles: Write-RegisteredSidecarManifest writes atomic UTF-8 no-BOM with trailing LF and uniform env' {
        $srcManifest = Join-Path $tempRoot 'src_sidecar.json'
        $dstManifest = Join-Path $tempRoot 'dst\sidecar.json'
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        $srcObj = [ordered]@{
            command        = 'node'
            args           = @('old.mjs')
            restart_policy = 'always'
            env            = [ordered]@{
                KEEP_ME              = 'yes'
                SAMPLE_PLUGIN_SCRIPT = 'stale'
                SAMPLE_TEST_STALE    = 'drop'
            }
            display_name   = 'Demo'
            has_web_ui     = $true
        }
        [System.IO.File]::WriteAllText($srcManifest, ($srcObj | ConvertTo-Json -Depth 6), $utf8NoBom)

        Write-RegisteredSidecarManifest `
            -SourcePath $srcManifest `
            -DestPath $dstManifest `
            -CommandArgs @('main.mjs') `
            -SetEnv @{ CUSTOM_KEY = 'val' } `
            -RemoveEnvKeys @('SAMPLE_PLUGIN_SCRIPT') `
            -RemoveEnvPrefixes @('SAMPLE_TEST_') `
            -SyncTimestampEnvVar 'DEMO_SYNCED_AT'

        $rawBytes = [System.IO.File]::ReadAllBytes($dstManifest)
        Assert-True (-not ($rawBytes.Length -ge 3 -and $rawBytes[0] -eq 0xEF -and $rawBytes[1] -eq 0xBB -and $rawBytes[2] -eq 0xBF)) 'sidecar.json must have no BOM'
        $rawText = $utf8NoBom.GetString($rawBytes)
        Assert-True $rawText.EndsWith("`n") 'sidecar.json preserves trailing newline'
        $parsed = $rawText | ConvertFrom-Json
        Assert-Equal $parsed.args[0] 'main.mjs' 'args updated'
        Assert-Equal $parsed.display_name 'Demo' 'extra metadata preserved'
        Assert-Equal $parsed.env.KEEP_ME 'yes' 'unrelated env preserved'
        Assert-Equal $parsed.env.CUSTOM_KEY 'val' 'SetEnv applied'
        Assert-True ($null -eq $parsed.env.PSObject.Properties['SAMPLE_PLUGIN_SCRIPT']) 'RemoveEnvKeys applied'
        Assert-True ($null -eq $parsed.env.PSObject.Properties['SAMPLE_TEST_STALE']) 'RemoveEnvPrefixes applied'
        Assert-True (-not [string]::IsNullOrWhiteSpace($parsed.env.DEMO_SYNCED_AT)) 'SyncTimestampEnvVar populated'
    }

    Register-TestCase 'Build-PluginRelease: deterministic zip, default exclusions, SharedInclude opt-in, extra assets & unified SHA256SUMS.txt' {
        $mockRepo = Join-Path $tempRoot 'mock_plugin_repo'
        foreach ($d in @('assets', 'docs', 'sidecars\demo', 'tests', 'shared\.git', 'shared\test', 'shared\tests', 'shared\ps', 'shared\js', 'shared\ui', 'shared\py\antigravity_common', 'scripts')) {
            [void][System.IO.Directory]::CreateDirectory((Join-Path $mockRepo $d))
        }
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        $utf8Bom = New-Object System.Text.UTF8Encoding($true)

        [System.IO.File]::WriteAllText((Join-Path $mockRepo 'plugin.json'), '{"id":"demo-plugin","version":"1.2.3"}', $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $mockRepo 'sidecars\demo\package.json'), '{"name":"demo","version":"1.2.3"}', $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $mockRepo 'DEVELOPMENT.md'), "# Dev Guide`n", $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $mockRepo 'TODO.md'), '# Internal TODO', $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $mockRepo 'SLoC.md'), "# Codebase SLoC Summary`n", $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $mockRepo 'sloc.config.json'), '{"repoName":"Antigravity-Demo","features":[]}', $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $mockRepo 'Register-Plugin.ps1'), "Write-Host 'hi'`r`n", $utf8Bom)
        [System.IO.File]::WriteAllText((Join-Path $mockRepo 'assets\logo.svg'), '<svg/>', $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $mockRepo 'assets\panel-dark.png'), 'png', $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $mockRepo 'docs\ARCHITECTURE.md'), '# Arch', $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $mockRepo 'sidecars\demo\main.mjs'), 'console.log(1);', $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $mockRepo 'tests\Test-Demo.ps1'), 'Write-Host 1', $utf8Bom)
        [System.IO.File]::WriteAllText((Join-Path $mockRepo 'shared\.git\HEAD'), 'ref: refs/heads/dev', $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $mockRepo 'shared\test\orderGuard.mjs'), 'export function resolveTestOrder() {}', $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $mockRepo 'shared\test\test_order.py'), 'def resolve_test_order(): pass', $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $mockRepo 'shared\tests\x.ps1'), 'x', $utf8Bom)
        [System.IO.File]::WriteAllText((Join-Path $mockRepo 'shared\ps\SafeDelete.ps1'), '# safe', $utf8Bom)
        [System.IO.File]::WriteAllText((Join-Path $mockRepo 'shared\ps\FileAtomic.ps1'), '# atomic', $utf8Bom)
        [System.IO.File]::WriteAllText((Join-Path $mockRepo 'shared\ps\ProcessLiveness.ps1'), '# liveness', $utf8Bom)
        [System.IO.File]::WriteAllText((Join-Path $mockRepo 'shared\ps\Mirror-PluginFiles.ps1'), '# mirror', $utf8Bom)
        [System.IO.File]::WriteAllText((Join-Path $mockRepo 'shared\ps\PsPrimitives.ps1'), '# primitives', $utf8Bom)
        [System.IO.File]::WriteAllText((Join-Path $mockRepo 'shared\ps\TestRamScratch.ps1'), '# scratch', $utf8Bom)
        [System.IO.File]::WriteAllText((Join-Path $mockRepo 'shared\js\dataDir.mjs'), 'export const x = 1;', $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $mockRepo 'shared\js\classicUiBundle.mjs'), 'export function buildClassicUiBundle() {}', $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $mockRepo 'shared\ui\twoClickArm.js'), 'export class TwoClickArmController {}', $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $mockRepo 'shared\ui\themeTokens.css'), ":root { --agy-bg: #f7f7f8; }`n", $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $mockRepo 'shared\py\antigravity_common\__init__.py'), '', $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $mockRepo 'shared\py\antigravity_common\data_dir.py'), 'def f(): pass', $utf8NoBom)

        $extraScript = Join-Path $mockRepo 'scripts\Extra.ps1'
        [System.IO.File]::WriteAllText($extraScript, "param([string]`$OutputDir)`n[System.IO.File]::WriteAllText((Join-Path `$OutputDir 'extra-asset.json'), '{""ok"":true}', (New-Object System.Text.UTF8Encoding(`$false)))`n", $utf8Bom)

        $out1 = Join-Path $tempRoot 'dist1'
        $out2 = Join-Path $tempRoot 'dist2'
        $outScratch = Join-Path $tempRoot 'dist_scratch'
        $outPy = Join-Path $tempRoot 'dist_py'

        $r1 = & $buildScript -RepoRoot $mockRepo -TagName 'v1.2.3' -OutputDir $out1 -ExtraAssetsScript 'scripts\Extra.ps1'
        Start-Sleep -Milliseconds 1100
        $r2 = & $buildScript -RepoRoot $mockRepo -TagName 'v1.2.3' -OutputDir $out2 -ExtraAssetsScript 'scripts\Extra.ps1'

        Assert-Equal $r1.Assets.Count 2 'Should report both zip and extra asset'
        Assert-Equal $r2.Assets.Count 2 'Second run should report both zip and extra asset'
        $b1 = [System.IO.File]::ReadAllBytes((Join-Path $out1 'demo-plugin-v1.2.3.zip'))
        $b2 = [System.IO.File]::ReadAllBytes((Join-Path $out2 'demo-plugin-v1.2.3.zip'))
        Assert-Equal ([BitConverter]::ToString($b1)) ([BitConverter]::ToString($b2)) 'Zip bytes must be deterministic across runs'

        $zip = [System.IO.Compression.ZipFile]::OpenRead((Join-Path $out1 'demo-plugin-v1.2.3.zip'))
        try {
            $names = [string[]]@($zip.Entries | ForEach-Object { $_.FullName })
            $sortedNames = [string[]]@($names.Clone())
            [System.Array]::Sort($sortedNames, [System.StringComparer]::Ordinal)
            Assert-Equal ($names -join '|') ($sortedNames -join '|') 'Zip entries must be ordinal-sorted'
            Assert-True ($names -contains 'shared/ps/SafeDelete.ps1') 'shared SafeDelete.ps1 included'
            Assert-True ($names -contains 'shared/ps/FileAtomic.ps1') 'shared FileAtomic.ps1 included unconditionally'
            Assert-True ($names -contains 'shared/ps/ProcessLiveness.ps1') 'shared ProcessLiveness.ps1 included unconditionally'
            Assert-True ($names -contains 'shared/ps/Mirror-PluginFiles.ps1') 'shared runtime PS included'
            Assert-True ($names -contains 'shared/ps/PsPrimitives.ps1') 'shared PsPrimitives.ps1 included unconditionally'
            Assert-True ($names -contains 'shared/js/dataDir.mjs') 'shared runtime JS included'
            Assert-True ($names -contains 'shared/js/classicUiBundle.mjs') 'shared classicUiBundle.mjs runtime JS included'
            Assert-True ($names -contains 'shared/ui/twoClickArm.js') 'shared runtime UI included'
            Assert-True ($names -contains 'shared/ui/themeTokens.css') 'shared/ui/themeTokens.css bundled unconditionally'
            Assert-True (-not ($names -contains 'DEVELOPMENT.md')) 'DEVELOPMENT.md excluded by default'
            Assert-True (-not ($names -contains 'TODO.md')) 'TODO.md excluded by default'
            Assert-True (-not ($names -contains 'SLoC.md')) 'SLoC.md excluded by default'
            Assert-True (-not ($names -contains 'sloc.config.json')) 'sloc.config.json excluded by default'
            Assert-True (-not ($names -contains 'shared/ps/TestRamScratch.ps1')) 'shared/ps/TestRamScratch.ps1 excluded by default'
            Assert-True (-not ($names -contains 'shared/py/antigravity_common/data_dir.py')) 'shared/py/*.py excluded by default'
            Assert-True ($names -contains 'assets/panel-dark.png') 'assets/*.png screenshots bundled in release zip'
            Assert-True (-not ($names -contains 'tests/Test-Demo.ps1')) 'tests/ excluded'
            Assert-True (-not ($names -contains 'shared/.git/HEAD')) 'shared/.git excluded'
            Assert-True (-not ($names -contains 'shared/tests/x.ps1')) 'shared/tests excluded'
            Assert-True (-not ($names -contains 'shared/test/orderGuard.mjs')) 'shared/test/orderGuard.mjs excluded'
            Assert-True (-not ($names -contains 'shared/test/test_order.py')) 'shared/test/test_order.py excluded'

            $psEntry = $zip.Entries | Where-Object { $_.FullName -eq 'Register-Plugin.ps1' } | Select-Object -First 1
            $ms = New-Object System.IO.MemoryStream
            $s = $psEntry.Open(); $s.CopyTo($ms); $s.Dispose()
            $psBytes = $ms.ToArray(); $ms.Dispose()
            Assert-True ($psBytes[0] -eq 0xEF -and $psBytes[1] -eq 0xBB -and $psBytes[2] -eq 0xBF) 'PS1 entry preserves UTF-8 BOM'
        }
        finally {
            $zip.Dispose()
        }

        # Opt-in SharedInclude for TestRamScratch.ps1 only
        $null = & $buildScript -RepoRoot $mockRepo -TagName 'v1.2.3' -OutputDir $outScratch -SharedInclude @('ps/TestRamScratch.ps1')
        $zipScratch = [System.IO.Compression.ZipFile]::OpenRead((Join-Path $outScratch 'demo-plugin-v1.2.3.zip'))
        try {
            $sNames = [string[]]@($zipScratch.Entries | ForEach-Object { $_.FullName })
            Assert-True ($sNames -contains 'shared/ps/TestRamScratch.ps1') 'SharedInclude opts in TestRamScratch.ps1'
            Assert-True (-not ($sNames -contains 'shared/py/antigravity_common/data_dir.py')) 'py/*.py remains excluded'
        }
        finally {
            $zipScratch.Dispose()
        }

        # Opt-in SharedInclude for py/*.py only
        $null = & $buildScript -RepoRoot $mockRepo -TagName 'v1.2.3' -OutputDir $outPy -SharedInclude @('py/*.py')
        $zipPy = [System.IO.Compression.ZipFile]::OpenRead((Join-Path $outPy 'demo-plugin-v1.2.3.zip'))
        try {
            $pNames = [string[]]@($zipPy.Entries | ForEach-Object { $_.FullName })
            Assert-True ($pNames -contains 'shared/py/antigravity_common/data_dir.py') 'SharedInclude opts in py/*.py'
            Assert-True (-not ($pNames -contains 'shared/ps/TestRamScratch.ps1')) 'TestRamScratch.ps1 remains excluded'
        }
        finally {
            $zipPy.Dispose()
        }

        $sumsBytes = [System.IO.File]::ReadAllBytes((Join-Path $out1 'SHA256SUMS.txt'))
        Assert-True (-not ($sumsBytes.Length -ge 3 -and $sumsBytes[0] -eq 0xEF -and $sumsBytes[1] -eq 0xBB -and $sumsBytes[2] -eq 0xBF)) 'SHA256SUMS.txt has no BOM'
        $sumsText = $utf8NoBom.GetString($sumsBytes)
        Assert-True (-not $sumsText.Contains("`r")) 'SHA256SUMS.txt uses LF endings'
        $lines = @($sumsText.TrimEnd("`n") -split "`n")
        Assert-Equal $lines.Count 2 'Unified SHA256SUMS.txt covers both assets'
        Assert-True ($lines[0] -match '^[0-9a-f]{64}  demo-plugin-v1\.2\.3\.zip$') 'First sorted digest line'
        Assert-True ($lines[1] -match '^[0-9a-f]{64}  extra-asset\.json$') 'Second sorted digest line'

        $threwMismatch = $false
        try { & $buildScript -RepoRoot $mockRepo -TagName 'v9.9.9' -OutputDir $out1 } catch { $threwMismatch = $true }
        Assert-True $threwMismatch 'Version mismatch must throw'
    }

    Register-TestCase 'TestCliResolvers & TestPerfBudget: AGY_NODE_PATH, SIDECAR_SDK_LOADER, Python & Write-PerfBudgetSummary' {
        $fakeExe = Join-Path $tempRoot 'fake-agy-node.cmd'
        [System.IO.File]::WriteAllText($fakeExe, '@echo off')
        $fakeEslintCmd = Join-Path $tempRoot 'fake-eslint.cmd'
        [System.IO.File]::WriteAllText($fakeEslintCmd, '@echo off')
        $savedAgy = $env:AGY_NODE_PATH
        $savedSdk = $env:SIDECAR_SDK_LOADER
        $savedPy = $env:AGY_PYTHON_PATH
        $savedExtraPy = $env:SAMPLE_EXTRA_PYTHON
        $savedPath = [System.Environment]::GetEnvironmentVariable('PATH', 'Process')
        $savedRunnerTemp = [System.Environment]::GetEnvironmentVariable('RUNNER_TEMP', 'Process')
        try {
            $env:AGY_NODE_PATH = $fakeExe
            Assert-Equal (Resolve-AgyNodeCommand) $fakeExe 'AGY_NODE_PATH override'

            $fakeLoader = Join-Path $tempRoot 'register_loader.js'
            [System.IO.File]::WriteAllText($fakeLoader, '// loader')
            $env:SIDECAR_SDK_LOADER = $fakeLoader
            $uri = Resolve-SidecarSdkLoaderUri
            Assert-True ($uri.StartsWith('file:///')) 'Loader URI starts with file:///'

            $fakePy = Join-Path $tempRoot 'python.exe'
            $fakeExtraEnvPy = Join-Path $tempRoot 'extra-env-python.exe'
            $fakeExtraCandPy = Join-Path $tempRoot 'extra-cand-python.exe'
            $missingPy = Join-Path $tempRoot 'missing-agy-python.exe'
            [System.IO.File]::WriteAllText($fakePy, 'exe')
            [System.IO.File]::WriteAllText($fakeExtraEnvPy, 'exe')
            [System.IO.File]::WriteAllText($fakeExtraCandPy, 'exe')

            $env:AGY_PYTHON_PATH = $fakePy
            $env:SAMPLE_EXTRA_PYTHON = $fakeExtraEnvPy
            Assert-Equal (Resolve-PythonToolCommand) $fakePy 'AGY_PYTHON_PATH override'
            $pyCands = @(Get-PythonToolCandidates -ExtraEnvVars @('SAMPLE_EXTRA_PYTHON') -ExtraCandidates @($fakeExtraCandPy))
            Assert-True ($pyCands.Count -ge 3) 'Get-PythonToolCandidates returns AGY_PYTHON_PATH, ExtraEnvVars, and ExtraCandidates'
            Assert-Equal $pyCands[0] $fakePy 'Priority 1: AGY_PYTHON_PATH'
            Assert-Equal $pyCands[1] $fakeExtraEnvPy 'Priority 2: -ExtraEnvVars'
            Assert-Equal $pyCands[2] $fakeExtraCandPy 'Priority 3: -ExtraCandidates'
            Assert-Equal (Resolve-PythonToolCommand -ExtraEnvVars @('SAMPLE_EXTRA_PYTHON') -ExtraCandidates @($fakeExtraCandPy)) $fakePy 'Resolve-PythonToolCommand honors AGY_PYTHON_PATH priority'

            # Invalid/non-existent AGY_PYTHON_PATH falls through cleanly to -ExtraEnvVars and -ExtraCandidates
            $env:AGY_PYTHON_PATH = $missingPy
            Assert-Equal (Resolve-PythonToolCommand -ExtraEnvVars @('SAMPLE_EXTRA_PYTHON') -ExtraCandidates @($fakeExtraCandPy)) $fakeExtraEnvPy 'Invalid AGY_PYTHON_PATH falls through to -ExtraEnvVars'
            Remove-Item Env:\SAMPLE_EXTRA_PYTHON -ErrorAction SilentlyContinue
            Assert-Equal (Resolve-PythonToolCommand -ExtraEnvVars @('SAMPLE_EXTRA_PYTHON') -ExtraCandidates @($fakeExtraCandPy)) $fakeExtraCandPy 'Invalid AGY_PYTHON_PATH falls through to -ExtraCandidates when ExtraEnvVars unset'

            # Resolve-EslintCommand explicit, missing -Optional, and missing throw
            Assert-Equal (Resolve-EslintCommand -EslintPath $fakeEslintCmd) $fakeEslintCmd 'Resolve-EslintCommand explicit EslintPath'
            $env:PATH = $tempRoot
            Remove-Item Env:\RUNNER_TEMP -ErrorAction SilentlyContinue
            Assert-True ($null -eq (Resolve-EslintCommand -Optional)) 'Resolve-EslintCommand -Optional returns null when absent'
            Assert-Throws { [void](Resolve-EslintCommand) } 'eslint' 'Resolve-EslintCommand throws when missing'

            # Resolve-PythonToolCommand -RequireModule with real Python (if available)
            Remove-Item Env:\AGY_PYTHON_PATH -ErrorAction SilentlyContinue
            $env:PATH = $savedPath
            $realPy = Resolve-PythonToolCommand -Optional
            if (-not [string]::IsNullOrWhiteSpace($realPy)) {
                $withJson = Resolve-PythonToolCommand -RequireModule 'json' -Optional
                Assert-True (-not [string]::IsNullOrWhiteSpace($withJson)) 'Resolve-PythonToolCommand -RequireModule json resolves real Python'
                $missingMod = Resolve-PythonToolCommand -RequireModule '__nonexistent_agy_mod_xyz__' -Optional
                Assert-True ($null -eq $missingMod) 'Resolve-PythonToolCommand -RequireModule nonexistent returns null with -Optional'
                Assert-Throws { [void](Resolve-PythonToolCommand -RequireModule '__nonexistent_agy_mod_xyz__') } 'Python' 'Resolve-PythonToolCommand -RequireModule throws without -Optional'
            }
        }
        finally {
            [System.Environment]::SetEnvironmentVariable('PATH', $savedPath, 'Process')
            [System.Environment]::SetEnvironmentVariable('RUNNER_TEMP', $savedRunnerTemp, 'Process')
            if ($null -eq $savedAgy) { Remove-Item Env:\AGY_NODE_PATH -ErrorAction SilentlyContinue } else { $env:AGY_NODE_PATH = $savedAgy }
            if ($null -eq $savedSdk) { Remove-Item Env:\SIDECAR_SDK_LOADER -ErrorAction SilentlyContinue } else { $env:SIDECAR_SDK_LOADER = $savedSdk }
            if ($null -eq $savedPy) { Remove-Item Env:\AGY_PYTHON_PATH -ErrorAction SilentlyContinue } else { $env:AGY_PYTHON_PATH = $savedPy }
            if ($null -eq $savedExtraPy) { Remove-Item Env:\SAMPLE_EXTRA_PYTHON -ErrorAction SilentlyContinue } else { $env:SAMPLE_EXTRA_PYTHON = $savedExtraPy }
        }

        $reportPath = Join-Path $tempRoot 'perf-report.json'
        $sampleResults = @(
            [pscustomobject]@{ Name = 'FastSuite'; Status = 'PASS'; ElapsedSeconds = 0.5; Details = 'ok' },
            [pscustomobject]@{ Name = 'ContendedSuite'; Status = 'PASS'; ElapsedSeconds = 42.0; Details = 'contended' },
            [pscustomobject]@{ Name = 'SlowSuite'; Status = 'PASS'; ElapsedSeconds = 65.2; Details = 'slow' }
        )
        $summary = Write-PerfBudgetSummary -Results $sampleResults -JsonReport $reportPath -OrderMode 'shuffle' -OrderSeed 987654 -WarningAction SilentlyContinue
        Assert-True $summary.BudgetBreached 'Budget breach detected above 60s'
        Assert-Equal $summary.SlowSuites.Count 1 'Only SlowSuite (>60s) flagged; 42s parallel suite stays within budget'
        Assert-Equal $summary.OrderMode 'shuffle' 'Summary exposes OrderMode'
        Assert-Equal $summary.OrderSeed 987654 'Summary exposes OrderSeed'
        Assert-True ([System.IO.File]::Exists($reportPath)) 'JSON report written'
        $parsedReport = ([System.IO.File]::ReadAllText($reportPath)) | ConvertFrom-Json
        Assert-Equal $parsedReport.suites[0].Name 'SlowSuite' 'Slowest-first sort in JSON report'
        Assert-Equal $parsedReport.orderMode 'shuffle' 'JSON report includes camelCase orderMode'
        Assert-Equal ([int]$parsedReport.orderSeed) 987654 'JSON report includes camelCase orderSeed'

        # Parallel utilization > 85% exempts 180s total wall-time budget
        $exemptReportPath = Join-Path $tempRoot 'perf-exempt.json'
        $exemptSuites = 1..15 | ForEach-Object {
            [pscustomobject]@{ Name = "S_$_"; Status = 'PASS'; ElapsedSeconds = 48.0; Details = 'ok' }
        }
        $exemptSummary = Write-PerfBudgetSummary -Results $exemptSuites -TotalElapsedSeconds 200.0 -ParallelWorkers 4 -JsonReport $exemptReportPath -QuietPass
        Assert-True (-not $exemptSummary.BudgetBreached) 'Parallel utilization > 85% (720/(200*4)=0.90) exempts >180s total time'
        Assert-Equal $exemptSummary.CumulativeElapsedSeconds 720.0 'Cumulative seconds recorded'
        Assert-Equal $exemptSummary.ParallelWorkers 4 'ParallelWorkers recorded'
        Assert-Equal $exemptSummary.ParallelUtilization 0.9 'Parallel utilization 0.90 computed'
        $parsedExempt = ([System.IO.File]::ReadAllText($exemptReportPath)) | ConvertFrom-Json
        Assert-True (-not [bool]$parsedExempt.budgetBreached) 'JSON report records budgetBreached=false when exempt'
        Assert-Equal ([double]$parsedExempt.cumulativeElapsedSeconds) 720.0 'JSON report includes cumulativeElapsedSeconds'
        Assert-Equal ([int]$parsedExempt.parallelWorkers) 4 'JSON report includes parallelWorkers'
        Assert-Equal ([double]$parsedExempt.parallelUtilization) 0.9 'JSON report includes parallelUtilization'

        $nonExemptSuites = 1..10 | ForEach-Object {
            [pscustomobject]@{ Name = "S_$_"; Status = 'PASS'; ElapsedSeconds = 50.0; Details = 'ok' }
        }
        $nonExemptSummary = Write-PerfBudgetSummary -Results $nonExemptSuites -TotalElapsedSeconds 200.0 -ParallelWorkers 4 -QuietPass -WarningAction SilentlyContinue
        Assert-True $nonExemptSummary.BudgetBreached 'Parallel utilization <= 85% (500/(200*4)=0.625) does not exempt >180s total time'
        Assert-Equal $nonExemptSummary.ParallelUtilization 0.625 'Parallel utilization 0.625 computed'

        # Exact 0.85 boundary must NOT exempt (strict > 0.85 required)
        $exactBoundarySuites = 1..17 | ForEach-Object {
            [pscustomobject]@{ Name = "B_$_"; Status = 'PASS'; ElapsedSeconds = 40.0; Details = 'ok' }
        }
        $exactBoundarySummary = Write-PerfBudgetSummary -Results $exactBoundarySuites -TotalElapsedSeconds 200.0 -ParallelWorkers 4 -QuietPass -WarningAction SilentlyContinue
        Assert-Equal $exactBoundarySummary.ParallelUtilization 0.85 'Exact 0.85 parallel utilization computed'
        Assert-True $exactBoundarySummary.BudgetBreached 'Exact 0.85 boundary does NOT exempt >180s total time'

        # ParallelWorkers = 1 with >180s must NOT exempt
        $singleWorkerSuites = 1..4 | ForEach-Object {
            [pscustomobject]@{ Name = "W1_$_"; Status = 'PASS'; ElapsedSeconds = 46.25; Details = 'ok' }
        }
        $singleWorkerSummary = Write-PerfBudgetSummary -Results $singleWorkerSuites -TotalElapsedSeconds 185.0 -ParallelWorkers 1 -QuietPass -WarningAction SilentlyContinue
        Assert-True ($null -eq $singleWorkerSummary.ParallelUtilization) 'ParallelWorkers=1 reports null ParallelUtilization'
        Assert-True $singleWorkerSummary.BudgetBreached 'ParallelWorkers=1 >180s breaches budget'

        # Unconditional JsonPayload 14-field verification with and without -JsonReport
        $expectedJsonKeys = @(
            'totalElapsedSeconds', 'cumulativeElapsedSeconds', 'parallelWorkers',
            'parallelUtilization', 'minParallelUtilization', 'totalBudgetSeconds',
            'suiteBudgetSeconds', 'budgetBreached', 'totalPassed', 'totalFailed',
            'totalSkipped', 'orderMode', 'orderSeed', 'suites'
        )
        foreach ($jpSummary in @($summary, $nonExemptSummary)) {
            Assert-True ($null -ne $jpSummary.JsonPayload) 'Write-PerfBudgetSummary always returns JsonPayload even without -JsonReport'
            $actualKeys = @($jpSummary.JsonPayload.Keys)
            Assert-Equal $actualKeys.Count $expectedJsonKeys.Count 'JsonPayload has exact 14 keys'
            foreach ($ek in $expectedJsonKeys) {
                Assert-True ($jpSummary.JsonPayload.Contains($ek)) "JsonPayload contains key '$ek'"
            }
        }
    }

    Register-TestCase 'TestOrder: Resolve-TestOrderConfig, Get-OrderedTestItems & Invoke-OrderedTestCases' {
        $savedOrder = [System.Environment]::GetEnvironmentVariable('AGY_TEST_ORDER', 'Process')
        $savedSeed = [System.Environment]::GetEnvironmentVariable('AGY_TEST_SEED', 'Process')
        try {
            $env:AGY_TEST_ORDER = 'reverse'
            $env:AGY_TEST_SEED = '555'

            # Non-explicit respects inherited env
            $inherited = Resolve-TestOrderConfig -Order 'shuffle' -OrderExplicit:$false -OrderSeed $null -SeedExplicit:$false -Quiet
            Assert-Equal $inherited.Mode 'reverse' 'Inherited AGY_TEST_ORDER respected when non-explicit'
            Assert-Equal $inherited.Seed 555 'Inherited AGY_TEST_SEED respected when non-explicit'

            # Explicit overrides env
            $explicit = Resolve-TestOrderConfig -Order 'canonical' -OrderExplicit:$true -OrderSeed 777 -SeedExplicit:$true -Quiet
            Assert-Equal $explicit.Mode 'canonical' 'Explicit -Order overrides env'
            Assert-Equal $explicit.Seed 777 'Explicit -OrderSeed overrides env'
            Assert-Equal $env:AGY_TEST_ORDER 'canonical' 'Env updated to explicit mode'
            Assert-Equal $env:AGY_TEST_SEED '777' 'Env updated to explicit seed'

            # Auto-generated seed in [1..2147483647]
            Remove-Item Env:\AGY_TEST_ORDER -ErrorAction SilentlyContinue
            Remove-Item Env:\AGY_TEST_SEED -ErrorAction SilentlyContinue
            $autoCfg = Resolve-TestOrderConfig -Quiet
            Assert-Equal $autoCfg.Mode 'shuffle' 'Default mode is shuffle'
            Assert-True ($autoCfg.Seed -ge 1 -and $autoCfg.Seed -le [int]::MaxValue) 'Auto seed in positive Int32 range'

            # Invalid OrderSeed rejected
            $threwSeed = $false
            try { [void](Resolve-TestOrderConfig -Order 'shuffle' -OrderExplicit:$true -OrderSeed 0 -SeedExplicit:$true -Quiet) } catch { $threwSeed = $true }
            Assert-True $threwSeed 'Zero OrderSeed must throw'

            # Get-OrderedTestItems determinism & modes
            $items = @('i0', 'i1', 'i2', 'i3', 'i4', 'i5', 'i6', 'i7', 'i8', 'i9', 'i10', 'i11')
            $canon = Get-OrderedTestItems -Items $items -Mode 'canonical' -Seed 42 -Salt 's'
            Assert-Equal ($canon -join ',') ($items -join ',') 'canonical preserves order'
            $rev = Get-OrderedTestItems -Items $items -Mode 'reverse' -Seed 42 -Salt 's'
            Assert-Equal ($rev -join ',') ('i11,i10,i9,i8,i7,i6,i5,i4,i3,i2,i1,i0') 'reverse reverses order'
            $shufA = Get-OrderedTestItems -Items $items -Mode 'shuffle' -Seed 1234 -Salt 'saltA'
            $shufB = Get-OrderedTestItems -Items $items -Mode 'shuffle' -Seed 1234 -Salt 'saltA'
            $shufDiffSeed = Get-OrderedTestItems -Items $items -Mode 'shuffle' -Seed 4321 -Salt 'saltA'
            $shufDiffSalt = Get-OrderedTestItems -Items $items -Mode 'shuffle' -Seed 1234 -Salt 'saltB'
            Assert-Equal ($shufA -join ',') ($shufB -join ',') 'Shuffle deterministic for same seed + salt'
            Assert-True (($shufA -join ',') -ne ($shufDiffSeed -join ',')) 'Different seeds yield different order'
            Assert-True (($shufA -join ',') -ne ($shufDiffSalt -join ',')) 'Different salts yield different order'

            # Invoke-OrderedTestCases executes in expected order
            $seen = New-Object System.Collections.Generic.List[string]
            $caseSpecs = @(
                @{ Name = 'c1'; Body = { $seen.Add('c1') } },
                @{ Name = 'c2'; Body = { $seen.Add('c2') } },
                @{ Name = 'c3'; Body = { $seen.Add('c3') } }
            )
            Invoke-OrderedTestCases -Cases $caseSpecs -Mode 'reverse' -Seed 1 -Salt 'inv'
            Assert-Equal ($seen -join ',') 'c3,c2,c1' 'Invoke-OrderedTestCases executes in reverse order'

            # Standalone Get-OrderedTestItems persists AGY_TEST_SEED and emits [ORDER]
            Remove-Item Env:\AGY_TEST_ORDER -ErrorAction SilentlyContinue
            Remove-Item Env:\AGY_TEST_SEED -ErrorAction SilentlyContinue
            $standaloneOut = @(& {
                $null = Get-OrderedTestItems -Items @('x1', 'x2', 'x3') -Salt 'standalone'
            } 6>&1 | ForEach-Object { $_.ToString() })
            Assert-True (-not [string]::IsNullOrWhiteSpace($env:AGY_TEST_SEED)) 'Standalone Get-OrderedTestItems persists AGY_TEST_SEED'
            Assert-True (($standaloneOut -join "`n") -match '\[ORDER\] Mode=shuffle Seed=\d+') 'Standalone Get-OrderedTestItems emits [ORDER]'
        }
        finally {
            if ($null -eq $savedOrder) { Remove-Item Env:\AGY_TEST_ORDER -ErrorAction SilentlyContinue } else { $env:AGY_TEST_ORDER = $savedOrder }
            if ($null -eq $savedSeed) { Remove-Item Env:\AGY_TEST_SEED -ErrorAction SilentlyContinue } else { $env:AGY_TEST_SEED = $savedSeed }
        }
    }

    Register-TestCase 'TestCliResolvers: Resolve-NodeLaunchSpec handles .cmd wrappers and direct executables' {
        $fakeCmd = Join-Path $tempRoot 'fake-node-wrapper.cmd'
        $fakeExe = Join-Path $tempRoot 'node-target.exe'
        [System.IO.File]::WriteAllText($fakeExe, 'exe')
        [System.IO.File]::WriteAllText($fakeCmd, "@echo off`r`nset FOO_FLAG=bar`r`n`"$fakeExe`" %*`r`n")
        $spec = Resolve-NodeLaunchSpec -NodePath $fakeCmd
        Assert-Equal $spec.FilePath $fakeExe 'Extracts underlying exe from .cmd wrapper'
        Assert-True (-not $spec.UseCmd) 'Direct exe launch avoids cmd.exe'
        Assert-Equal $spec.Env['FOO_FLAG'] 'bar' 'Captures set env var from .cmd wrapper'

        $directSpec = Resolve-NodeLaunchSpec -NodePath $fakeExe
        Assert-Equal $directSpec.FilePath $fakeExe 'Direct exe passes through'
    }

    Register-TestCase 'checkSyntax.mjs: checks every JS/MJS file concurrently and reports errors' {
        $nodeExe = Resolve-AgyNodeCommand -AllowSystemNodeFallback
        $checkSyntaxPath = Join-Path $repoRoot 'test\checkSyntax.mjs'
        $synDir = Join-Path $tempRoot 'syntax_probe'
        [void][System.IO.Directory]::CreateDirectory($synDir)
        $goodJs = Join-Path $synDir '01_good.mjs'
        $badJs = Join-Path $synDir '02_bad.mjs'
        [System.IO.File]::WriteAllText($goodJs, "export const ok = 1;`n")
        [System.IO.File]::WriteAllText($badJs, "export const broken = ;`n")

        $passRes = Invoke-AgyCapturedProcess -FilePath $nodeExe -Arguments @($checkSyntaxPath, $goodJs)
        Assert-Equal $passRes.ExitCode 0 'Valid JS passes checkSyntax.mjs'

        $failRes = Invoke-AgyCapturedProcess -FilePath $nodeExe -Arguments @($checkSyntaxPath, $goodJs, $badJs, '--json')
        Assert-True ($failRes.ExitCode -ne 0) 'Second broken file fails checkSyntax.mjs'
        $errItems = @($failRes.Stdout | ConvertFrom-Json)
        Assert-Equal $errItems.Count 1 'Reports exact broken file'
        Assert-True ($errItems[0].file -like '*02_bad.mjs') 'Broken filename matches'
    }

    Register-TestCase 'Invoke-RepoEncodingAndDocsCheck.ps1: enforces BOM, manifest parity, and DOCS_STYLE.md hygiene' {
        $gateScript = Join-Path $repoRoot 'test\Invoke-RepoEncodingAndDocsCheck.ps1'
        $utf8Bom = New-Object System.Text.UTF8Encoding($true)
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)

        $miniRepo = Join-Path $tempRoot 'mini_plugin_docs'
        foreach ($d in @('docs', 'sidecars\demo', 'shared')) {
            [void][System.IO.Directory]::CreateDirectory((Join-Path $miniRepo $d))
        }
        [System.IO.File]::WriteAllText((Join-Path $miniRepo 'plugin.json'), '{"id":"mini","version":"1.0.0"}', $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $miniRepo 'sidecars\demo\package.json'), '{"name":"demo","type":"module","version":"1.0.0"}', $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $miniRepo 'sidecars\demo\sidecar.json'), '{"command":"node","args":["main.mjs"],"restart_policy":"always","env":{},"ui_config":{"views":[{"entrypoint":"SIDECAR_UI_ENTRYPOINT_AUX_PANE"}]}}', $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $miniRepo 'docs\ARCH.md'), "# Architecture`nSee [README](../README.md) or [Panel](sidecar://sample-plugin/panel/).`n", $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $miniRepo 'shared\TESTING_STANDARDS.md'), "# Testing Standards`n", $utf8NoBom)
        $goodReadme = @(
            '# Mini',
            '## Overview', 'Clean overview text.',
            '## Quick Start / Install', 'Install steps from release zip. See `DEVELOPMENT.md` for source builds.',
            '## Usage', 'Usage text.',
            '## Configuration / Env Vars', 'Env vars.',
            '## Troubleshooting', 'Troubleshooting.',
            '## Uninstall', 'Uninstall.',
            '## License', 'MIT.'
        ) -join "`n"
        $goodDevMd = @(
            '# Development',
            '## Setup & Dev Registration', 'Clone recursively and register with `-LinkSource`.',
            '## Testing', 'Follow [shared/TESTING_STANDARDS.md](shared/TESTING_STANDARDS.md) and see [architecture](docs/ARCH.md).',
            '## Screenshots & Docs Hygiene', 'Keep docs concise.'
        ) -join "`n"
        [System.IO.File]::WriteAllText((Join-Path $miniRepo 'README.md'), "$goodReadme`n", $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $miniRepo 'DEVELOPMENT.md'), "$goodDevMd`n", $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $miniRepo 'run.ps1'), "Write-Host 'ok'`r`n", $utf8Bom)

        $invokeIsolatedPsScript = {
            param([string]$ScriptPath, [hashtable]$Params)
            $ps = [System.Management.Automation.PowerShell]::Create()
            try {
                $null = $ps.AddScript({
                    param($PathToRun, $NamedParams)
                    $global:LASTEXITCODE = 0
                    & $PathToRun @NamedParams
                }).AddArgument($ScriptPath).AddArgument($Params)
                $out = @($ps.Invoke() | ForEach-Object { $_.ToString() })
                $errs = @($ps.Streams.Error | ForEach-Object { $_.Exception.Message })
                $info = @($ps.Streams.Information | ForEach-Object { $_.ToString() })
                $exitVar = $ps.Runspace.SessionStateProxy.GetVariable('LASTEXITCODE')
                $ec = if ($null -ne $exitVar) { [int]$exitVar } else { 0 }
                if ($errs.Count -gt 0 -and $ec -eq 0) { $ec = 1 }
                return [pscustomobject]@{
                    ExitCode = $ec
                    Output   = (($out + $info + $errs) -join "`n")
                }
            }
            finally {
                $ps.Dispose()
            }
        }

        $okRes = & $invokeIsolatedPsScript $gateScript @{
            RepoRoot        = $miniRepo
            SkipNodeCheck   = $true
            SkipPythonCheck = $true
            Quiet           = $true
        }
        Assert-Equal $okRes.ExitCode 0 ("Clean mini repo should pass encoding/docs gate: $($okRes.Output)")

        # Consumer README.md must not contain ## Testing
        [System.IO.File]::WriteAllText((Join-Path $miniRepo 'README.md'), "$goodReadme`n## Testing`nMoved.`n", $utf8NoBom)
        $badTestingInReadme = & $invokeIsolatedPsScript $gateScript @{
            RepoRoot        = $miniRepo
            SkipNodeCheck   = $true
            SkipPythonCheck = $true
        }
        Assert-True ($badTestingInReadme.ExitCode -ne 0) 'Consumer README.md containing ## Testing must fail'
        Assert-True ($badTestingInReadme.Output -match "README\.md must not contain '## Testing'") 'Expected forbidden ## Testing message'
        [System.IO.File]::WriteAllText((Join-Path $miniRepo 'README.md'), "$goodReadme`n", $utf8NoBom)

        # Missing DEVELOPMENT.md must fail
        [System.IO.File]::Delete((Join-Path $miniRepo 'DEVELOPMENT.md'))
        $missingDev = & $invokeIsolatedPsScript $gateScript @{
            RepoRoot        = $miniRepo
            SkipNodeCheck   = $true
            SkipPythonCheck = $true
        }
        Assert-True ($missingDev.ExitCode -ne 0) 'Missing DEVELOPMENT.md must fail'
        Assert-True ($missingDev.Output -match 'Missing DEVELOPMENT\.md') 'Expected Missing DEVELOPMENT.md message'

        # DEVELOPMENT.md missing required section and shared/TESTING_STANDARDS.md relative link must fail
        [System.IO.File]::WriteAllText((Join-Path $miniRepo 'DEVELOPMENT.md'), "# Dev`n## Setup & Dev Registration`nOk.`n## Testing`nNo link.`n", $utf8NoBom)
        $badDev = & $invokeIsolatedPsScript $gateScript @{
            RepoRoot        = $miniRepo
            SkipNodeCheck   = $true
            SkipPythonCheck = $true
        }
        Assert-True ($badDev.ExitCode -ne 0) 'Incomplete DEVELOPMENT.md must fail'
        Assert-True ($badDev.Output -match "DEVELOPMENT\.md missing required section '## Screenshots & Docs Hygiene'") 'Missing DEVELOPMENT.md section detected'
        Assert-True ($badDev.Output -match "relative Markdown link to 'shared/TESTING_STANDARDS\.md'") 'Missing TESTING_STANDARDS.md link detected'
        [System.IO.File]::WriteAllText((Join-Path $miniRepo 'DEVELOPMENT.md'), "$goodDevMd`n", $utf8NoBom)

        # Broken relative link + stale timing + machine path + extra forbidden token
        $badMd = Join-Path $miniRepo 'docs\BAD.md'
        [System.IO.File]::WriteAllText($badMd, "# Bad`nSee [missing](docs/nope.md) and C:\Users\someone\repo and SecretToken. Typically finishes in ~60 s.`n", $utf8NoBom)
        $badRes = & $invokeIsolatedPsScript $gateScript @{
            RepoRoot                = $miniRepo
            SkipNodeCheck           = $true
            SkipPythonCheck         = $true
            ExtraForbiddenDocTokens = @('SecretToken')
        }
        Assert-True ($badRes.ExitCode -ne 0) 'Defective docs must fail Invoke-RepoEncodingAndDocsCheck'
        Assert-True ($badRes.Output -match 'broken relative link') 'Broken relative link detected'
        Assert-True ($badRes.Output -match 'hardcoded machine user path') 'Machine user path detected'
        Assert-True ($badRes.Output -match 'forbidden token') 'ExtraForbiddenDocTokens detected'
        Assert-True ($badRes.Output -match 'stale runtime timing claim') 'Stale timing claim detected'
        [System.IO.File]::Delete($badMd)

        # -CheckRelativeLinksOnly: root containment, sidecar://, missing, rooted, malformed, non-markdown ignored
        $bundleLinksRoot = Join-Path $tempRoot 'bundle_rel_links'
        [void][System.IO.Directory]::CreateDirectory((Join-Path $bundleLinksRoot 'docs'))
        $outsideFile = Join-Path $tempRoot 'outside.md'
        [System.IO.File]::WriteAllText($outsideFile, "# External sibling`n", $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $bundleLinksRoot 'docs\ARCH.md'), "# Arch`n", $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $bundleLinksRoot 'path with spaces.md'), "# Spaces`n", $utf8NoBom)
        # Non-markdown violations (no-BOM .ps1, corrupt .json) + missing README skeleton + machine path must be ignored in -CheckRelativeLinksOnly
        [System.IO.File]::WriteAllText((Join-Path $bundleLinksRoot 'nobom.ps1'), "Write-Host 'hi'`r`n", $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $bundleLinksRoot 'broken.json'), '{not-json', $utf8NoBom)
        [System.IO.File]::WriteAllText(
            (Join-Path $bundleLinksRoot 'README.md'),
            "# Bundle`nSee [arch](docs/ARCH.md), [ok](<path with spaces.md>), [panel](sidecar://sample-plugin/panel/), and [sc](<sidecar://sample-plugin/panel/>).`nPath C:\Users\someone\repo ignored.`n",
            $utf8NoBom
        )

        $relOkRes = & $invokeIsolatedPsScript $gateScript @{
            RepoRoot               = $bundleLinksRoot
            CheckRelativeLinksOnly = $true
            Quiet                  = $true
        }
        Assert-Equal $relOkRes.ExitCode 0 ("-CheckRelativeLinksOnly should pass valid links, angle-bracket links, sidecar://, and non-md violations: $($relOkRes.Output)")

        foreach ($linkFailCase in @(
            @{ Name = 'missing link'; RelPath = 'docs\CASE.md'; Md = "# Missing`nSee [missing](docs/nope.md).`n"; Pattern = 'broken relative link' },
            @{ Name = 'root escape'; RelPath = 'docs\CASE.md'; Md = "# Escape`nSee [outside](../../outside.md).`n"; Pattern = 'escapes bundle root' },
            @{ Name = 'rooted path'; RelPath = 'docs\CASE.md'; Md = "# Rooted`nSee [etc](/etc/passwd).`n"; Pattern = 'escapes bundle root' },
            @{ Name = 'malformed link'; RelPath = 'docs\CASE.md'; Md = "# BadUri`nSee [bad](docs/bad<file>.md).`n"; Pattern = 'invalid relative link' },
            @{ Name = 'angle missing with spaces'; RelPath = 'docs\CASE.md'; Md = "# AngleMissing`nSee [m](<missing with spaces.md>).`n"; Pattern = 'broken relative link' },
            @{ Name = 'angle root escape'; RelPath = 'CASE_ROOT.md'; Md = "# AngleEscape`nSee [e](<../outside.md>).`n"; Pattern = 'escapes bundle root' },
            @{ Name = 'angle nope'; RelPath = 'docs\CASE.md'; Md = "# AngleNope`nSee [n](<nope.md>).`n"; Pattern = 'broken relative link' }
        )) {
            $caseMd = Join-Path $bundleLinksRoot $linkFailCase.RelPath
            [System.IO.File]::WriteAllText($caseMd, $linkFailCase.Md, $utf8NoBom)
            $caseRes = & $invokeIsolatedPsScript $gateScript @{
                RepoRoot               = $bundleLinksRoot
                CheckRelativeLinksOnly = $true
                Quiet                  = $true
            }
            Assert-True ($caseRes.ExitCode -ne 0) "-CheckRelativeLinksOnly must fail for $($linkFailCase.Name)"
            Assert-True ($caseRes.Output -match $linkFailCase.Pattern) "Expected pattern '$($linkFailCase.Pattern)' for $($linkFailCase.Name), got: $($caseRes.Output)"
            [System.IO.File]::Delete($caseMd)
        }
    }

    Register-TestCase 'Invoke-RepoEncodingAndDocsCheck.ps1: table exemption, anchored H2, HTML img/srcset, and ReleaseReady gating' {
        $gateScript = Join-Path $repoRoot 'test\Invoke-RepoEncodingAndDocsCheck.ps1'
        $utf8Bom = New-Object System.Text.UTF8Encoding($true)
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)

        $invokeGate = {
            param([hashtable]$Params)
            $ps = [System.Management.Automation.PowerShell]::Create()
            try {
                $null = $ps.AddScript({
                    param($PathToRun, $NamedParams)
                    $global:LASTEXITCODE = 0
                    & $PathToRun @NamedParams
                }).AddArgument($gateScript).AddArgument($Params)
                $out = @($ps.Invoke() | ForEach-Object { $_.ToString() })
                $errs = @($ps.Streams.Error | ForEach-Object { $_.Exception.Message })
                $info = @($ps.Streams.Information | ForEach-Object { $_.ToString() })
                $exitVar = $ps.Runspace.SessionStateProxy.GetVariable('LASTEXITCODE')
                $ec = if ($null -ne $exitVar) { [int]$exitVar } else { 0 }
                if ($errs.Count -gt 0 -and $ec -eq 0) { $ec = 1 }
                return [pscustomobject]@{
                    ExitCode = $ec
                    Output   = (($out + $info + $errs) -join "`n")
                }
            }
            finally {
                $ps.Dispose()
            }
        }

        $docHardeningRepo = Join-Path $tempRoot 'docs_hardening_repo'
        foreach ($d in @('assets', 'docs', 'shared', '.github\workflows')) {
            [void][System.IO.Directory]::CreateDirectory((Join-Path $docHardeningRepo $d))
        }
        [System.IO.File]::WriteAllText((Join-Path $docHardeningRepo 'plugin.json'), '{"id":"hardening-demo","version":"1.2.3"}', $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $docHardeningRepo 'shared\TESTING_STANDARDS.md'), "# Testing`n", $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $docHardeningRepo 'assets\ok.png'), 'png', $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $docHardeningRepo 'run.ps1'), "Write-Output 'ok'`r`n", $utf8Bom)

        $baseReadme = @(
            '# Hardening Demo',
            '',
            '<picture>',
            '  <source srcset="assets/ok.png 1x, assets/ok.png 2x">',
            '  <img src="assets/ok.png" alt="Demo">',
            '</picture>',
            '',
            '## Overview', 'Clean overview text.',
            '## Quick Start / Install', 'Install steps.',
            '## Usage', 'Usage text.',
            '## Configuration / Env Vars', 'Env vars.',
            '## Troubleshooting', 'Troubleshooting.',
            '## Uninstall', 'Uninstall.',
            '## License', 'MIT.'
        ) -join "`n"
        $baseDev = @(
            '# Development',
            '## Setup & Dev Registration', 'Register locally.',
            '## Testing', 'See [shared/TESTING_STANDARDS.md](shared/TESTING_STANDARDS.md).',
            '## Screenshots & Docs Hygiene', 'Keep docs clean.'
        ) -join "`n"
        [System.IO.File]::WriteAllText((Join-Path $docHardeningRepo 'README.md'), "$baseReadme`n", $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $docHardeningRepo 'DEVELOPMENT.md'), "$baseDev`n", $utf8NoBom)

        # 1. Markdown table rows with dense backticks pass while >15.0/100 prose still fails
        $tableDoc = @(
            '# Table Reference',
            '',
            '| Symbol | Purpose |',
            '| :--- | :--- |',
            '| `alpha` `beta` `gamma` `delta` `epsilon` | `zeta` `eta` `theta` `iota` `kappa` |',
            '| `lambda` `mu` `nu` `xi` `omicron` | `pi` `rho` `sigma` `tau` `upsilon` |',
            '',
            ('Normal prose words without excessive inline code spans repeated to exceed forty words easily ' * 4)
        ) -join "`n"
        [System.IO.File]::WriteAllText((Join-Path $docHardeningRepo 'docs\TABLE.md'), "$tableDoc`n", $utf8NoBom)
        $tableOk = & $invokeGate @{ RepoRoot = $docHardeningRepo; SkipNodeCheck = $true; SkipPythonCheck = $true; Quiet = $true }
        Assert-Equal $tableOk.ExitCode 0 ("Table backticks should be exempt from 15/100 density: $($tableOk.Output)")

        $denseProse = "# Dense`n" + (('`tok` alpha beta gamma ') * 12) + "`n"
        [System.IO.File]::WriteAllText((Join-Path $docHardeningRepo 'docs\TABLE.md'), $denseProse, $utf8NoBom)
        $proseFail = & $invokeGate @{ RepoRoot = $docHardeningRepo; SkipNodeCheck = $true; SkipPythonCheck = $true }
        Assert-True ($proseFail.ExitCode -ne 0) 'Dense inline code spans in prose must still fail'
        Assert-True ($proseFail.Output -match 'inline code span density') 'Expected density failure message'
        [System.IO.File]::Delete((Join-Path $docHardeningRepo 'docs\TABLE.md'))

        # 2. Anchored README H2 checks: ### Overview or inline "## Overview" does not satisfy ## Overview
        $badH2Readme = $baseReadme -replace '(?m)^## Overview$', "### Overview`nMentioned `"## Overview`" inline."
        [System.IO.File]::WriteAllText((Join-Path $docHardeningRepo 'README.md'), "$badH2Readme`n", $utf8NoBom)
        $badH2Res = & $invokeGate @{ RepoRoot = $docHardeningRepo; SkipNodeCheck = $true; SkipPythonCheck = $true }
        Assert-True ($badH2Res.ExitCode -ne 0) '### Overview / inline "## Overview" must not satisfy ## Overview'
        Assert-True ($badH2Res.Output -match "README\.md missing required section '## Overview'") 'Expected missing ## Overview'

        # 3. HTML <img> / <source> src and srcset validation in both repo mode and -CheckRelativeLinksOnly
        $badImgReadme = $baseReadme.Replace('src="assets/ok.png"', 'src="assets/missing-img.png"').Replace('assets/ok.png 2x', 'assets/missing-srcset.png 2x')
        [System.IO.File]::WriteAllText((Join-Path $docHardeningRepo 'README.md'), "$badImgReadme`n", $utf8NoBom)
        $imgRepoFail = & $invokeGate @{ RepoRoot = $docHardeningRepo; SkipNodeCheck = $true; SkipPythonCheck = $true }
        Assert-True ($imgRepoFail.ExitCode -ne 0) 'Missing HTML img src / source srcset must fail in repo mode'
        Assert-True ($imgRepoFail.Output -match 'missing-img\.png') 'Expected missing-img.png error in repo mode'
        Assert-True ($imgRepoFail.Output -match 'missing-srcset\.png') 'Expected missing-srcset.png error in repo mode'

        $imgRelFail = & $invokeGate @{ RepoRoot = $docHardeningRepo; CheckRelativeLinksOnly = $true }
        Assert-True ($imgRelFail.ExitCode -ne 0) 'Missing HTML img src / source srcset must fail in -CheckRelativeLinksOnly'
        Assert-True ($imgRelFail.Output -match 'missing-img\.png') 'Expected missing-img.png error in -CheckRelativeLinksOnly'
        Assert-True ($imgRelFail.Output -match 'missing-srcset\.png') 'Expected missing-srcset.png error in -CheckRelativeLinksOnly'
        [System.IO.File]::WriteAllText((Join-Path $docHardeningRepo 'README.md'), "$baseReadme`n", $utf8NoBom)

        # 4. -ReleaseReady checks: Unreleased, version mismatch, empty release body, @dev workflow pin, and valid release-ready state
        $wfPath = Join-Path $docHardeningRepo '.github\workflows\ci.yml'
        [System.IO.File]::WriteAllText($wfPath, "jobs:`n  ci:`n    uses: Adam5Wu/Antigravity-PluginCommon/.github/workflows/plugin-ci.yml@dev`n", $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $docHardeningRepo 'CHANGELOG.md'), "# Changelog`n`n## [Unreleased]`n`n### Added`n- Item.`n", $utf8NoBom)
        $rrFail1 = & $invokeGate @{ RepoRoot = $docHardeningRepo; SkipNodeCheck = $true; SkipPythonCheck = $true; ReleaseReady = $true }
        Assert-True ($rrFail1.ExitCode -ne 0) '-ReleaseReady must reject ## [Unreleased] and @dev workflow pin'
        Assert-True ($rrFail1.Output -match 'Unreleased') 'Expected Unreleased error'
        Assert-True ($rrFail1.Output -match '@dev') 'Expected @dev workflow pin error'

        # 5. Synthetic temp dir without .git does NOT auto-trigger release-readiness even when GITHUB_BASE_REF=main
        $savedBaseRef = [System.Environment]::GetEnvironmentVariable('GITHUB_BASE_REF', 'Process')
        try {
            $env:GITHUB_BASE_REF = 'main'
            $noGitOk = & $invokeGate @{ RepoRoot = $docHardeningRepo; SkipNodeCheck = $true; SkipPythonCheck = $true; Quiet = $true }
            Assert-Equal $noGitOk.ExitCode 0 ("Synthetic dir without .git must not auto-trigger release checks: $($noGitOk.Output)")
        }
        finally {
            if ($null -eq $savedBaseRef) { Remove-Item Env:\GITHUB_BASE_REF -ErrorAction SilentlyContinue } else { $env:GITHUB_BASE_REF = $savedBaseRef }
        }

        [System.IO.File]::WriteAllText((Join-Path $docHardeningRepo 'CHANGELOG.md'), "# Changelog`n`n## [9.9.9] - 2027-01-02`n", $utf8NoBom)
        $rrFail2 = & $invokeGate @{ RepoRoot = $docHardeningRepo; SkipNodeCheck = $true; SkipPythonCheck = $true; ReleaseReady = $true }
        Assert-True ($rrFail2.ExitCode -ne 0) '-ReleaseReady must reject empty release body and version mismatch'
        Assert-True ($rrFail2.Output -match 'non-empty body') 'Expected empty body error'
        Assert-True ($rrFail2.Output -match 'does not match plugin\.json version') 'Expected version mismatch error'

        [System.IO.File]::WriteAllText($wfPath, "jobs:`n  ci:`n    uses: Adam5Wu/Antigravity-PluginCommon/.github/workflows/plugin-ci.yml@v1.0.0`n", $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $docHardeningRepo 'CHANGELOG.md'), "# Changelog`n`n## [1.2.3] - 2027-01-02`n`n### Added`n- Release ready.`n", $utf8NoBom)
        $rrPass = & $invokeGate @{ RepoRoot = $docHardeningRepo; SkipNodeCheck = $true; SkipPythonCheck = $true; ReleaseReady = $true; Quiet = $true }
        Assert-Equal $rrPass.ExitCode 0 ("Valid release-ready repo must pass: $($rrPass.Output)")

        # 6. Detached-HEAD .git repo with GITHUB_BASE_REF and GITHUB_REF cleared must pass without InvokeMethodOnNull
        if ($null -ne (Get-Command 'git' -ErrorAction SilentlyContinue)) {
            $detachedRepo = Join-Path $tempRoot 'detached_git_docs_repo'
            foreach ($d in @('assets', 'shared')) {
                [void][System.IO.Directory]::CreateDirectory((Join-Path $detachedRepo $d))
            }
            [System.IO.File]::WriteAllText((Join-Path $detachedRepo 'plugin.json'), '{"id":"detached-demo","version":"1.2.3"}', $utf8NoBom)
            [System.IO.File]::WriteAllText((Join-Path $detachedRepo 'shared\TESTING_STANDARDS.md'), "# Testing`n", $utf8NoBom)
            [System.IO.File]::WriteAllText((Join-Path $detachedRepo 'assets\ok.png'), 'png', $utf8NoBom)
            [System.IO.File]::WriteAllText((Join-Path $detachedRepo 'README.md'), "$baseReadme`n", $utf8NoBom)
            [System.IO.File]::WriteAllText((Join-Path $detachedRepo 'DEVELOPMENT.md'), "$baseDev`n", $utf8NoBom)
            [System.IO.File]::WriteAllText((Join-Path $detachedRepo 'CHANGELOG.md'), "# Changelog`n`n## [Unreleased]`n`n### Added`n- Draft.`n", $utf8NoBom)

            foreach ($gitArgs in @(
                @('-C', $detachedRepo, 'init', '-q'),
                @('-C', $detachedRepo, 'config', 'user.email', 'test@example.com'),
                @('-C', $detachedRepo, 'config', 'user.name', 'Test User'),
                @('-C', $detachedRepo, 'add', '-A'),
                @('-C', $detachedRepo, '-c', 'commit.gpgsign=false', 'commit', '-q', '-m', 'init'),
                @('-C', $detachedRepo, 'checkout', '-q', '--detach', 'HEAD')
            )) {
                $gRes = Invoke-AgyCapturedProcess -FilePath 'git' -Arguments $gitArgs -TimeoutMs 15000
                Assert-Equal $gRes.ExitCode 0 ("git $($gitArgs -join ' ') failed: $($gRes.Stderr)")
            }

            $savedBaseRef2 = [System.Environment]::GetEnvironmentVariable('GITHUB_BASE_REF', 'Process')
            $savedRef2 = [System.Environment]::GetEnvironmentVariable('GITHUB_REF', 'Process')
            try {
                Remove-Item Env:\GITHUB_BASE_REF -ErrorAction SilentlyContinue
                Remove-Item Env:\GITHUB_REF -ErrorAction SilentlyContinue
                $detRes = & $invokeGate @{ RepoRoot = $detachedRepo; SkipNodeCheck = $true; SkipPythonCheck = $true; Quiet = $true }
                Assert-Equal $detRes.ExitCode 0 ("Detached-HEAD repo with unset CI refs must pass without InvokeMethodOnNull: $($detRes.Output)")
            }
            finally {
                if ($null -eq $savedBaseRef2) { Remove-Item Env:\GITHUB_BASE_REF -ErrorAction SilentlyContinue } else { $env:GITHUB_BASE_REF = $savedBaseRef2 }
                if ($null -eq $savedRef2) { Remove-Item Env:\GITHUB_REF -ErrorAction SilentlyContinue } else { $env:GITHUB_REF = $savedRef2 }
            }
        }
    }

    Register-TestCase 'Get-ChangelogReleaseNotes.ps1: extracts release section, strips ---, rejects Unreleased/BOM/missing/empty' {
        $notesScript = Join-Path $repoRoot 'test\Get-ChangelogReleaseNotes.ps1'
        $utf8Bom = New-Object System.Text.UTF8Encoding($true)
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        $clDir = Join-Path $tempRoot 'changelog_notes_probe'
        [void][System.IO.Directory]::CreateDirectory($clDir)
        $clPath = Join-Path $clDir 'CHANGELOG.md'
        $outNotesPath = Join-Path $clDir 'nested\out\release-notes.md'

        $validCl = @(
            '# Changelog',
            '',
            '## [1.2.3] - 2027-01-02',
            '',
            '### Added',
            '- Shipped release notes.',
            '',
            '---',
            '',
            '## [1.2.2] - 2027-01-01',
            '',
            '### Fixed',
            '- Older fix.'
        ) -join "`n"
        [System.IO.File]::WriteAllText($clPath, "$validCl`n", $utf8NoBom)

        & $notesScript -ChangelogPath $clPath -Version '1.2.3' -OutputPath $outNotesPath
        Assert-True ([System.IO.File]::Exists($outNotesPath)) 'Release notes output file created with parent dirs'
        $outBytes = [System.IO.File]::ReadAllBytes($outNotesPath)
        Assert-True (-not ($outBytes.Length -ge 3 -and $outBytes[0] -eq 0xEF -and $outBytes[1] -eq 0xBB -and $outBytes[2] -eq 0xBF)) 'Output notes written without UTF-8 BOM'
        $outText = $utf8NoBom.GetString($outBytes)
        Assert-True ($outText -match '### Added') 'Extracted notes include heading'
        Assert-True ($outText -match 'Shipped release notes\.') 'Extracted notes include body'
        Assert-True ($outText -notmatch '---') 'Trailing --- separator stripped'
        Assert-True ($outText -notmatch 'Older fix') 'Subsequent release section excluded'

        # Reject [Unreleased]
        [System.IO.File]::WriteAllText($clPath, "# Changelog`n`n## [Unreleased]`n`n## [1.2.3] - 2027-01-02`n- Item.`n", $utf8NoBom)
        Assert-Throws { & $notesScript -ChangelogPath $clPath -Version '1.2.3' -OutputPath $outNotesPath } 'Unreleased' 'Rejects CHANGELOG containing ## [Unreleased]'

        # Reject missing version
        [System.IO.File]::WriteAllText($clPath, "# Changelog`n`n## [1.2.2] - 2027-01-01`n- Older.`n", $utf8NoBom)
        Assert-Throws { & $notesScript -ChangelogPath $clPath -Version '1.2.3' -OutputPath $outNotesPath } 'does not contain' 'Rejects missing version heading'

        # Reject empty section
        [System.IO.File]::WriteAllText($clPath, "# Changelog`n`n## [1.2.3] - 2027-01-02`n`n---`n`n## [1.2.2] - 2027-01-01`n- Older.`n", $utf8NoBom)
        Assert-Throws { & $notesScript -ChangelogPath $clPath -Version '1.2.3' -OutputPath $outNotesPath } 'no release notes body' 'Rejects empty release section'

        # Reject UTF-8 BOM on CHANGELOG.md
        [System.IO.File]::WriteAllText($clPath, "# Changelog`n`n## [1.2.3] - 2027-01-02`n- Item.`n", $utf8Bom)
        Assert-Throws { & $notesScript -ChangelogPath $clPath -Version '1.2.3' -OutputPath $outNotesPath } 'UTF-8 BOM' 'Rejects CHANGELOG.md with UTF-8 BOM'
    }

    Register-TestCase 'Invoke-PluginLint.ps1 & TestRunnerCore.ps1: lint driver and PASS/FAIL/SKIP suite matrix' {
        $lintScript = Join-Path $repoRoot 'test\Invoke-PluginLint.ps1'
        $lintProbe = Join-Path $tempRoot 'lint_probe'
        [void][System.IO.Directory]::CreateDirectory($lintProbe)
        $utf8Bom = New-Object System.Text.UTF8Encoding($true)
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        [System.IO.File]::WriteAllText((Join-Path $lintProbe 'clean.ps1'), "Write-Output 'ok'`r`n", $utf8Bom)
        [System.IO.File]::WriteAllText((Join-Path $lintProbe 'clean.mjs'), "export const ok = 1;`n", $utf8NoBom)

        $psLint = [System.Management.Automation.PowerShell]::Create()
        try {
            $null = $psLint.AddScript({
                param($PathToRun, $NamedParams)
                $global:LASTEXITCODE = 0
                & $PathToRun @NamedParams
            }).AddArgument($lintScript).AddArgument(@{
                RepoRoot          = $lintProbe
                PsaSettingsPath   = (Join-Path $repoRoot 'lint\PSScriptAnalyzerSettings.psd1')
                EslintConfig      = (Join-Path $repoRoot 'lint\eslint.config.mjs')
                AllowMissingTools = $true
            })
            $null = $psLint.Invoke()
            $lintErrs = @($psLint.Streams.Error | ForEach-Object { $_.Exception.Message })
            $lintEcVar = $psLint.Runspace.SessionStateProxy.GetVariable('LASTEXITCODE')
            $lintEc = if ($null -ne $lintEcVar) { [int]$lintEcVar } else { 0 }
            if ($lintErrs.Count -gt 0 -and $lintEc -eq 0) { $lintEc = 1 }
            Assert-Equal $lintEc 0 ("Clean lint probe should pass: $($lintErrs -join ' ')")
        }
        finally {
            $psLint.Dispose()
        }

        # Single-element multi-char target arrays must NOT unroll into per-character args on splat
        $splatProbe = Join-Path $tempRoot 'lint_splat_probe'
        $mockBin = Join-Path $splatProbe 'bin'
        $toolsSub = Join-Path $splatProbe 'tools'
        $sidecarsSub = Join-Path $splatProbe 'sidecars'
        $psSub = Join-Path $splatProbe 'ps_probe'
        foreach ($d in @($mockBin, $toolsSub, $sidecarsSub, $psSub)) {
            [void][System.IO.Directory]::CreateDirectory($d)
        }
        [System.IO.File]::WriteAllText((Join-Path $psSub 'ok.ps1'), "Write-Output 'ok'`r`n", $utf8Bom)
        [System.IO.File]::WriteAllText((Join-Path $toolsSub 'mod.py'), "VALUE = 1`n", $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $sidecarsSub 'app.mjs'), "export const v = 1;`n", $utf8NoBom)

        $eslintLog = Join-Path $splatProbe 'eslint_args.txt'
        $ruffLog = Join-Path $splatProbe 'ruff_args.txt'
        $mockEslint = Join-Path $mockBin 'eslint.cmd'
        $mockRuff = Join-Path $mockBin 'ruff.cmd'
        [System.IO.File]::WriteAllText($mockEslint, "@echo off`r`n>""$eslintLog"" (for %%A in (%*) do echo [%%~A])`r`nexit /b 0`r`n", $utf8NoBom)
        [System.IO.File]::WriteAllText($mockRuff, "@echo off`r`n>""$ruffLog"" (for %%A in (%*) do echo [%%~A])`r`nexit /b 0`r`n", $utf8NoBom)

        $savedPath = [System.Environment]::GetEnvironmentVariable('PATH', 'Process')
        $savedRuff = [System.Environment]::GetEnvironmentVariable('RUFF_PATH', 'Process')
        $psSplat = [System.Management.Automation.PowerShell]::Create()
        $psMulti = [System.Management.Automation.PowerShell]::Create()
        try {
            $env:PATH = "$mockBin;$savedPath"
            $env:RUFF_PATH = $mockRuff

            $null = $psSplat.AddScript({
                param($PathToRun, $NamedParams)
                $global:LASTEXITCODE = 0
                & $PathToRun @NamedParams
            }).AddArgument($lintScript).AddArgument(@{
                RepoRoot          = $splatProbe
                PsaSettingsPath   = (Join-Path $repoRoot 'lint\PSScriptAnalyzerSettings.psd1')
                EslintConfig      = (Join-Path $repoRoot 'lint\eslint.config.mjs')
                RuffConfigPath    = (Join-Path $repoRoot 'lint\ruff.toml')
                PsPaths           = @('ps_probe')
                EslintTargets     = @('sidecars')
                HasPython         = $true
                PythonPaths       = @('tools')
                AllowMissingTools = $true
            })
            $null = $psSplat.Invoke()
            $splatErrs = @($psSplat.Streams.Error | ForEach-Object { $_.Exception.Message })
            $splatEcVar = $psSplat.Runspace.SessionStateProxy.GetVariable('LASTEXITCODE')
            $splatEc = if ($null -ne $splatEcVar) { [int]$splatEcVar } else { 0 }
            if ($splatErrs.Count -gt 0 -and $splatEc -eq 0) { $splatEc = 1 }
            Assert-Equal $splatEc 0 ("Single-element lint target probe should pass: $($splatErrs -join ' ')")

            Assert-True ([System.IO.File]::Exists($eslintLog)) 'Mock eslint executed (single)'
            Assert-True ([System.IO.File]::Exists($ruffLog)) 'Mock ruff executed (single)'
            $eslintTokens = @([System.IO.File]::ReadAllLines($eslintLog) | ForEach-Object { $_.Trim() })
            $ruffTokens = @([System.IO.File]::ReadAllLines($ruffLog) | ForEach-Object { $_.Trim() })
            Assert-True ($eslintTokens -contains '[sidecars]') ("ESLint must receive 'sidecars' as single token, got: $($eslintTokens -join ', ')")
            Assert-True (-not ($eslintTokens -contains '[s]')) 'ESLint must not split single-element target into chars'
            Assert-True ($ruffTokens -contains '[tools]') ("Ruff must receive 'tools' as single token, got: $($ruffTokens -join ', ')")
            Assert-True (-not ($ruffTokens -contains '[t]')) 'Ruff must not split single-element target into chars'

            [System.IO.File]::Delete($eslintLog)
            [System.IO.File]::Delete($ruffLog)

            # Multi-element comma-separated strings must expand into separate tokens (never joined into 'py test tests')
            $null = $psMulti.AddScript({
                param($PathToRun, $NamedParams)
                $global:LASTEXITCODE = 0
                & $PathToRun @NamedParams
            }).AddArgument($lintScript).AddArgument(@{
                RepoRoot          = $splatProbe
                PsaSettingsPath   = (Join-Path $repoRoot 'lint\PSScriptAnalyzerSettings.psd1')
                EslintConfig      = (Join-Path $repoRoot 'lint\eslint.config.mjs')
                RuffConfigPath    = (Join-Path $repoRoot 'lint\ruff.toml')
                PsPaths           = @('ps_probe')
                EslintTargets     = 'js,ui,test,tests'
                HasPython         = $true
                PythonPaths       = 'py,test,tests'
                AllowMissingTools = $true
            })
            $null = $psMulti.Invoke()
            $multiErrs = @($psMulti.Streams.Error | ForEach-Object { $_.Exception.Message })
            $multiEcVar = $psMulti.Runspace.SessionStateProxy.GetVariable('LASTEXITCODE')
            $multiEc = if ($null -ne $multiEcVar) { [int]$multiEcVar } else { 0 }
            if ($multiErrs.Count -gt 0 -and $multiEc -eq 0) { $multiEc = 1 }
            Assert-Equal $multiEc 0 ("Multi-element lint target probe should pass: $($multiErrs -join ' ')")

            Assert-True ([System.IO.File]::Exists($eslintLog)) 'Mock eslint executed (multi)'
            Assert-True ([System.IO.File]::Exists($ruffLog)) 'Mock ruff executed (multi)'
            $eslintMulti = @([System.IO.File]::ReadAllLines($eslintLog) | ForEach-Object { $_.Trim() })
            $ruffMulti = @([System.IO.File]::ReadAllLines($ruffLog) | ForEach-Object { $_.Trim() })
            foreach ($expectedE in @('[js]', '[ui]', '[test]', '[tests]')) {
                Assert-True ($eslintMulti -contains $expectedE) ("ESLint multi-target missing ${expectedE}: $($eslintMulti -join ', ')")
            }
            Assert-True (-not ($eslintMulti -contains '[js ui test tests]')) 'ESLint multi-target must not collapse into single joined arg'
            foreach ($expectedR in @('[py]', '[test]', '[tests]')) {
                Assert-True ($ruffMulti -contains $expectedR) ("Ruff multi-target missing ${expectedR}: $($ruffMulti -join ', ')")
            }
            Assert-True (-not ($ruffMulti -contains '[py test tests]')) 'Ruff multi-target must not collapse into single joined arg'
        }
        finally {
            $psSplat.Dispose()
            $psMulti.Dispose()
            [System.Environment]::SetEnvironmentVariable('PATH', $savedPath, 'Process')
            [System.Environment]::SetEnvironmentVariable('RUFF_PATH', $savedRuff, 'Process')
        }

        # Matrix runner PASS / SKIP / FAIL propagation
        $matDir = Join-Path $tempRoot 'matrix_probe'
        [void][System.IO.Directory]::CreateDirectory($matDir)

        $matOut = Invoke-AgyTestSuiteMatrix `
            -Suites @(
                [pscustomobject]@{ Name = 'S_Pass'; Kind = 'custom'; FilePath = 'cmd.exe'; Arguments = @('/d', '/c', 'echo [PASS] ok & exit 0'); Weight = 30; CiSafe = $true },
                [pscustomobject]@{ Name = 'S_Skip'; Kind = 'custom'; FilePath = 'cmd.exe'; Arguments = @('/d', '/c', 'echo [SKIP] skipped locally & exit 0'); Weight = 20; CiSafe = $true },
                [pscustomobject]@{ Name = 'S_Fail'; Kind = 'custom'; FilePath = 'cmd.exe'; Arguments = @('/d', '/c', 'echo [FAIL] boom & exit 1'); Weight = 10; CiSafe = $true }
            ) `
            -ProjectName 'MatrixProbe' `
            -RepoRoot $matDir `
            -NoRamTemp `
            -SkipRamScratch `
            -Order 'canonical' `
            -OrderExplicit `
            -OrderSeed 1 `
            -SeedExplicit `
            -QuietPass

        Assert-Equal $matOut.Summary.TotalPassed 1 'Matrix reports 1 PASS'
        Assert-Equal $matOut.Summary.TotalSkipped 1 'Matrix reports 1 SKIP'
        Assert-Equal $matOut.Summary.TotalFailed 1 'Matrix reports 1 FAIL'

        # Resolve-SelectedTestSuites -CiOnly & ForwardCiOnly
        $ciProbeA = Join-Path $matDir 'CiProbeA.ps1'
        $ciProbeB = Join-Path $matDir 'CiProbeB.ps1'
        $ciProbeLocal = Join-Path $matDir 'CiProbeLocal.ps1'
        [System.IO.File]::WriteAllText($ciProbeA, "exit 0`r`n", $utf8Bom)
        [System.IO.File]::WriteAllText($ciProbeB, "exit 0`r`n", $utf8Bom)
        [System.IO.File]::WriteAllText($ciProbeLocal, "exit 0`r`n", $utf8Bom)
        $ciSuites = @(
            [pscustomobject]@{ Name = 'CiForward'; Kind = 'ps1'; Path = $ciProbeA; CiSafe = $true; ForwardCiOnly = $true },
            [pscustomobject]@{ Name = 'CiPlain'; Kind = 'ps1'; Path = $ciProbeB; CiSafe = $true; ForwardCiOnly = $false },
            [pscustomobject]@{ Name = 'LocalOnly'; Kind = 'ps1'; Path = $ciProbeLocal; CiSafe = $false }
        )
        $selectedCi = Resolve-SelectedTestSuites -Suites $ciSuites -CiOnly
        Assert-Equal $selectedCi.Count 2 'Resolve-SelectedTestSuites -CiOnly filters out CiSafe=$false'
        Assert-True (@($selectedCi | ForEach-Object { $_.Name }) -notcontains 'LocalOnly') 'LocalOnly excluded under -CiOnly'
        $specFwd = Resolve-DefaultSuiteLaunchSpec -Suite $ciSuites[0] -RepoRoot $matDir -CiOnly $true
        $specNoFwd = Resolve-DefaultSuiteLaunchSpec -Suite $ciSuites[1] -RepoRoot $matDir -CiOnly $true
        Assert-True ($specFwd.Ps1Arguments -contains '-CiOnly') 'ForwardCiOnly=$true forwards -CiOnly when -CiOnly is active'
        Assert-True (-not ($specNoFwd.Ps1Arguments -contains '-CiOnly')) 'ForwardCiOnly=$false does not forward -CiOnly'

        # Deliberate PSScriptAnalyzer violation probe (guarded when PSScriptAnalyzer is installed)
        if ($null -ne (Get-Module -ListAvailable -Name 'PSScriptAnalyzer' -ErrorAction SilentlyContinue | Select-Object -First 1)) {
            $psaViolationDir = Join-Path $tempRoot 'psa_violation_probe'
            [void][System.IO.Directory]::CreateDirectory($psaViolationDir)
            [System.IO.File]::WriteAllText((Join-Path $psaViolationDir 'bad_alias.ps1'), "gci .`r`n", $utf8Bom)
            $psPsa = [System.Management.Automation.PowerShell]::Create()
            try {
                $null = $psPsa.AddScript({
                    param($PathToRun, $NamedParams)
                    $global:LASTEXITCODE = 0
                    & $PathToRun @NamedParams
                }).AddArgument($lintScript).AddArgument(@{
                    RepoRoot          = $psaViolationDir
                    PsaSettingsPath   = (Join-Path $repoRoot 'lint\PSScriptAnalyzerSettings.psd1')
                    PsPaths           = @('.')
                    AllowMissingTools = $true
                })
                $psaThrewMsg = ''
                $psaEc = 0
                try {
                    $null = $psPsa.Invoke()
                    $psaEcVar = $psPsa.Runspace.SessionStateProxy.GetVariable('LASTEXITCODE')
                    $psaEc = if ($null -ne $psaEcVar) { [int]$psaEcVar } else { 0 }
                }
                catch {
                    $psaThrewMsg = $_.Exception.Message
                    if ($null -ne $_.Exception.InnerException -and -not [string]::IsNullOrWhiteSpace($_.Exception.InnerException.Message)) {
                        $psaThrewMsg = "$psaThrewMsg | $($_.Exception.InnerException.Message)"
                    }
                }
                Assert-True (($psaEc -ne 0) -or $psPsa.HadErrors -or (-not [string]::IsNullOrEmpty($psaThrewMsg))) 'PSScriptAnalyzer deliberate cmdlet alias violation fails Invoke-PluginLint.ps1'
                if (-not [string]::IsNullOrEmpty($psaThrewMsg)) {
                    Assert-True ($psaThrewMsg -match 'PSScriptAnalyzer reported') "Expected 'PSScriptAnalyzer reported' error message, got: $psaThrewMsg"
                }
            }
            finally {
                $psPsa.Dispose()
            }
        }
    }

    Register-TestCase 'SafeDelete: long (>260-char) trees/roots, device-namespace, dot/slash & UNC share-root guards' {
        # 1. Deep (>260-char) nested directory tree deletion
        $longTreeRoot = Join-Path $tempRoot 'long_tree'
        $cur = $longTreeRoot
        for ($i = 1; $i -le 6; $i++) {
            $cur = Join-Path $cur ('segment_' + $i + '_' + ('x' * 40))
        }
        Assert-True ($cur.Length -gt 280) "Nested path exceeds 260 chars ($($cur.Length))"
        [void][System.IO.Directory]::CreateDirectory("\\?\$cur")
        $deepFile = "\\?\$cur\deep_file.txt"
        [System.IO.File]::WriteAllText($deepFile, 'deep')
        Remove-DirectoryReparseSafe -Path $longTreeRoot
        Assert-True (-not [System.IO.Directory]::Exists("\\?\$longTreeRoot")) 'Deep >260-char tree deleted cleanly'

        # 2. Direct unprefixed >= 260-char root deletion
        $directParent = Join-Path $tempRoot ('direct_root_' + ('a' * 120))
        $needLen = [Math]::Max(40, 265 - $directParent.Length)
        $directLongRoot = Join-Path $directParent ('b' * $needLen)
        Assert-True ($directLongRoot.Length -ge 260) "Direct root >= 260 chars ($($directLongRoot.Length))"
        [void][System.IO.Directory]::CreateDirectory("\\?\$directLongRoot")
        [System.IO.File]::WriteAllText("\\?\$directLongRoot\leaf.txt", 'leaf')
        Remove-DirectoryReparseSafe -Path $directLongRoot
        Assert-True (-not [System.IO.Directory]::Exists("\\?\$directLongRoot")) 'Direct unprefixed >=260-char root deleted'
        Remove-DirectoryReparseSafe -Path $directParent

        # 3. Duplicate internal backslashes collapse on valid \\?\ path
        $dupSub = Join-Path $tempRoot 'dup_slash_dir\child'
        [void][System.IO.Directory]::CreateDirectory($dupSub)
        [System.IO.File]::WriteAllText((Join-Path $dupSub 'ok.txt'), '1')
        $extDup = "\\?\$($tempRoot)\dup_slash_dir\\child"
        Remove-DirectoryReparseSafe -Path $extDup
        Assert-True (-not [System.IO.Directory]::Exists($dupSub)) 'Duplicate backslashes collapsed on \\?\ path'

        # 4. Reject \\.\ device namespace, ./.. on \\?\ paths, long .. traversal, and \\?\UNC\ share roots
        $longTraversal = 'C:\' + ('d' * 250) + '\..\escape'
        $longDevice = '\\.\C:\' + ('e' * 255)
        foreach ($badPath in @(
            '\\.\C:\temp',
            '\\.\PhysicalDrive0',
            $longDevice,
            '\\?\C:\foo\..\bar',
            '\\?\C:\foo\.\bar',
            '\\?\C:\foo\\..\bar',
            '\\?\UNC\server\share\foo\..\bar',
            '\\?\UNC\server\share\.\bar',
            $longTraversal,
            '\\?\C:\',
            '\\?\UNC\server\share',
            '\\?\UNC\server\share\',
            '\\server\share'
        )) {
            $threwBad = $false
            try { Remove-DirectoryReparseSafe -Path $badPath } catch { $threwBad = $true }
            Assert-True $threwBad "SafeDelete must reject '$badPath'"
        }
    }

    Register-TestCase 'FileAtomic: Write-FileAtomicUtf8 empty string, UTF-8 no-BOM, -EnsureParentDir, retry & cleanup' {
        $faDir = Join-Path $tempRoot 'file_atomic'
        [void][System.IO.Directory]::CreateDirectory($faDir)

        # 1. Empty string + -EnsureParentDir + no BOM
        $emptyTarget = Join-Path $faDir 'nested\sub\empty.txt'
        Write-FileAtomicUtf8 -Path $emptyTarget -Content '' -EnsureParentDir
        Assert-True ([System.IO.File]::Exists($emptyTarget)) 'Empty string file created with -EnsureParentDir'
        Assert-Equal ([System.IO.File]::ReadAllBytes($emptyTarget)).Length 0 'Empty string writes 0 bytes'

        # 2. Non-ASCII UTF-8 without BOM
        $utfTarget = Join-Path $faDir 'utf8.txt'
        $sampleText = "hello-$([char]0x00E9)-$([char]0x4E2D)"
        Write-FileAtomicUtf8 -Path $utfTarget -Content $sampleText
        $utfBytes = [System.IO.File]::ReadAllBytes($utfTarget)
        Assert-True (-not ($utfBytes.Length -ge 3 -and $utfBytes[0] -eq 0xEF -and $utfBytes[1] -eq 0xBB -and $utfBytes[2] -eq 0xBF)) 'Write-FileAtomicUtf8 writes no BOM'
        Assert-Equal ([System.Text.Encoding]::UTF8.GetString($utfBytes)) $sampleText 'UTF-8 content round-trips'

        # 3. Retry loop recovers from transient file lock contention
        $lockTarget = Join-Path $faDir 'contended.txt'
        [System.IO.File]::WriteAllText($lockTarget, 'before', (New-Object System.Text.UTF8Encoding($false)))
        $lockReady = New-Object System.Threading.ManualResetEventSlim($false)
        $psLocker = [System.Management.Automation.PowerShell]::Create()
        try {
            $null = $psLocker.AddScript({
                param($TargetPath, $ReadyEvent)
                $fs = [System.IO.File]::Open($TargetPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
                try {
                    $ReadyEvent.Set()
                    Start-Sleep -Milliseconds 120
                }
                finally {
                    $fs.Dispose()
                }
            }).AddArgument($lockTarget).AddArgument($lockReady)
            $asyncLock = $psLocker.BeginInvoke()
            $null = $lockReady.Wait(5000)
            Write-FileAtomicUtf8 -Path $lockTarget -Content 'after-retry'
            $null = $psLocker.EndInvoke($asyncLock)
        }
        finally {
            $lockReady.Dispose()
            $psLocker.Dispose()
        }
        Assert-Equal ([System.IO.File]::ReadAllText($lockTarget)) 'after-retry' 'Retry loop succeeded after lock release'

        # 4. Cleanup temp file on failure (target is an existing directory)
        $dirAsTarget = Join-Path $faDir 'blocking_dir'
        [void][System.IO.Directory]::CreateDirectory($dirAsTarget)
        $threwDir = $false
        try { Write-FileAtomicUtf8 -Path $dirAsTarget -Content 'fail' } catch { $threwDir = $true }
        Assert-True $threwDir 'Writing over directory must throw'
        Assert-Equal (@(Get-ChildItem -LiteralPath $faDir -Filter '*.tmp.*')).Count 0 'Failed atomic write cleans up temp files'
    }

    Register-TestCase 'ProcessLiveness: Get-AgyProcessLiveness handling' {
        # 1. Live process ($PID)
        $self = Get-AgyProcessLiveness -ProcessId ([int]$PID)
        Assert-True $self.Exists 'Current process exists'
        Assert-True $self.Alive 'Current process is alive'
        Assert-True (-not $self.Unverified) 'Current process is verified'
        Assert-Equal $self.Win32Error 0 'Current process Win32Error is 0'
        Assert-True ($self.StartFileTimeUtc -match '^\d+$') 'Current process has numeric StartFileTimeUtc'

        # 2. Invalid & exited process -> dead
        $badPid = Get-AgyProcessLiveness -ProcessId 0
        Assert-True (-not $badPid.Exists) 'PID 0 does not exist'
        Assert-True (-not $badPid.Alive) 'PID 0 is not alive'
        Assert-Equal $badPid.Win32Error 87 'PID 0 returns ERROR_INVALID_PARAMETER (87)'

        $proc = [System.Diagnostics.Process]::Start('cmd.exe', '/d /c exit 0')
        $deadPid = $proc.Id
        $proc.WaitForExit()
        $proc.Dispose()
        $dead = Get-AgyProcessLiveness -ProcessId $deadPid
        Assert-True (-not $dead.Exists) 'Exited process does not exist'
        Assert-True (-not $dead.Alive) 'Exited process is not alive'

        # 3. Protected System PID (4) fails closed with ERROR_ACCESS_DENIED (5) when non-elevated
        $sysInfo = Get-AgyProcessLiveness -ProcessId 4
        Assert-True $sysInfo.Alive 'System PID 4 fails closed as Alive'
        if ($sysInfo.Win32Error -eq 5) {
            Assert-True $sysInfo.Unverified 'Access denied (5) marks Unverified'
            Assert-True ($null -eq $sysInfo.StartFileTimeUtc) 'Access denied (5) returns null StartFileTimeUtc'
        }
    }

    Register-TestCase 'Mirror-PluginFiles: Sync-PluginBundleFiles prunes unpopulated OptionalFiles post-CopyMap/MirrorDirs without double-counting' {
        $src = Join-Path $tempRoot 'opt_prune_src'
        $dst = Join-Path $tempRoot 'opt_prune_dst'
        foreach ($d in @('docs', 'sub')) {
            [void][System.IO.Directory]::CreateDirectory((Join-Path $src $d))
            [void][System.IO.Directory]::CreateDirectory((Join-Path $dst $d))
        }
        [void][System.IO.Directory]::CreateDirectory((Join-Path $dst 'stale_opt_dir'))
        [System.IO.File]::WriteAllText((Join-Path $dst 'stale_opt_dir\old.txt'), 'old')

        [System.IO.File]::WriteAllText((Join-Path $src 'README.md'), 'new readme')
        [System.IO.File]::WriteAllText((Join-Path $src 'docs\ARCH.md'), 'arch')
        [System.IO.File]::WriteAllText((Join-Path $src 'sub\source_mapped.txt'), 'mapped')

        [System.IO.File]::WriteAllText((Join-Path $dst 'README.md'), 'old readme')
        [System.IO.File]::WriteAllText((Join-Path $dst 'CHANGELOG.md'), 'stale changelog')
        [System.IO.File]::WriteAllText((Join-Path $dst 'docs\ARCH.md'), 'old arch')
        [System.IO.File]::WriteAllText((Join-Path $dst 'docs\EXTRA.md'), 'stale extra')
        [System.IO.File]::WriteAllText((Join-Path $dst 'mapped.txt'), 'old mapped')

        $syncRes = Sync-PluginBundleFiles `
            -SourceRoot $src `
            -DestRoot $dst `
            -BundleFiles @('README.md') `
            -OptionalFiles @('README.md', 'CHANGELOG.md', 'CHANGELOG.md', 'docs\ARCH.md', 'docs\EXTRA.md', 'mapped.txt', 'stale_opt_dir', 'never_existed.txt') `
            -CopyMap @{ 'mapped.txt' = 'sub\source_mapped.txt' } `
            -MirrorDirs @('docs') `
            -PruneDirs @('docs')

        Assert-True ([System.IO.File]::Exists((Join-Path $dst 'README.md'))) 'Populated optional BundleFile preserved'
        Assert-True ([System.IO.File]::Exists((Join-Path $dst 'mapped.txt'))) 'CopyMap file preserved despite being in OptionalFiles'
        Assert-Equal ([System.IO.File]::ReadAllText((Join-Path $dst 'mapped.txt'))) 'mapped' 'CopyMap content applied'
        Assert-True ([System.IO.File]::Exists((Join-Path $dst 'docs\ARCH.md'))) 'MirrorDirs file preserved despite being in OptionalFiles'
        Assert-True (-not [System.IO.File]::Exists((Join-Path $dst 'CHANGELOG.md'))) 'Missing optional file pruned'
        Assert-True (-not [System.IO.File]::Exists((Join-Path $dst 'docs\EXTRA.md'))) 'Missing optional file in MirrorDirs pruned'
        Assert-True (-not [System.IO.Directory]::Exists((Join-Path $dst 'stale_opt_dir'))) 'Missing optional directory pruned'
        Assert-Equal $syncRes.PrunedCount 3 'Exact PrunedCount without double-counting duplicates or PruneDirs overlap'
    }

    Register-TestCase 'TestAssertions: Assert-Throws and fail-closed Complete-TestSuite on unexecuted or failed cases' {
        Assert-Throws { throw 'expected boom' } 'expected boom' 'Assert-Throws matches pattern'
        $noThrowCaught = $false
        try { Assert-Throws { $null = 1 } 'anything' 'no throw check' } catch { $noThrowCaught = $true }
        Assert-True $noThrowCaught 'Assert-Throws fails when body does not throw'

        $assertionsPath = Join-Path $repoRoot 'test\TestAssertions.ps1'
        $psAssert = [System.Management.Automation.PowerShell]::Create()
        try {
            $null = $psAssert.AddScript({
                param($HelperPath)
                . $HelperPath
                Initialize-TestSuiteState
                Register-TestCase 'never_ran' { Assert-True $true 'ok' }
                $ecUnexecuted = Complete-TestSuite -SuiteName 'ProbeUnexecuted' -NoExit

                Initialize-TestSuiteState
                Register-TestCase 'will_fail' { Assert-True $false 'intentional fail' }
                Invoke-RegisteredTestCases -Salt 'ProbeFail'
                $ecFailed = Complete-TestSuite -SuiteName 'ProbeFailed' -NoExit

                Initialize-TestSuiteState
                Register-TestCase 'will_pass' { Assert-True $true 'ok' }
                Invoke-RegisteredTestCases -Salt 'ProbePass'
                $ecPassed = Complete-TestSuite -SuiteName 'ProbePassed' -NoExit

                return [pscustomobject]@{
                    Unexecuted = $ecUnexecuted
                    Failed     = $ecFailed
                    Passed     = $ecPassed
                }
            }).AddArgument($assertionsPath)
            $res = $psAssert.Invoke() | Select-Object -First 1
            Assert-Equal $res.Unexecuted 1 'Complete-TestSuite fails closed (1) when registered case never executed'
            Assert-Equal $res.Failed 1 'Complete-TestSuite returns 1 when a test case failed'
            Assert-Equal $res.Passed 0 'Complete-TestSuite returns 0 when all registered cases ran and passed'
        }
        finally {
            $psAssert.Dispose()
        }
    }

    Register-TestCase 'PsPrimitives: Format-NativeCommandArgument, positional Join-NativeCommandArgs, Get-AgyPropertyValue & Get-AgySha256Hex' {
        Assert-Equal (Format-NativeCommandArgument '') '""' 'Empty string quotes to ""'
        Assert-Equal (Format-NativeCommandArgument 'plain') 'plain' 'Simple token unquoted'
        Assert-Equal (Format-NativeCommandArgument 'a b') '"a b"' 'Spaces quoted'
        Assert-Equal (Format-NativeCommandArgument 'C:\dir with space\') '"C:\dir with space\\"' 'Trailing backslash doubled inside quotes'
        Assert-Equal (Format-NativeCommandArgument 'foo\"bar') '"foo\\\"bar"' 'Backslash before quote escaped'

        # Positional binding compatibility + empty/null collections
        Assert-Equal (Join-NativeCommandArgs @('arg1', 'two words', '', $null)) 'arg1 "two words" "" ""' 'Positional Join-NativeCommandArgs quotes items'
        Assert-Equal (Join-NativeCommandArgs @()) '' 'Empty array returns empty string'
        Assert-Equal (Join-NativeCommandArgs $null) '' 'Null array returns empty string'

        # Get-AgyPropertyValue: case-insensitive IDictionary/PSObject, null-as-missing, -TrimString
        $ht = @{ MixedCase = '  hello  '; NullKey = $null; BlankKey = '   ' }
        Assert-Equal (Get-AgyPropertyValue $ht 'mixedcase' 'def') '  hello  ' 'Case-insensitive hashtable lookup without trim'
        Assert-Equal (Get-AgyPropertyValue $ht 'mixedcase' 'def' -TrimString) 'hello' '-TrimString trims whitespace'
        Assert-Equal (Get-AgyPropertyValue $ht 'nullkey' 'def') 'def' 'Stored null treated as missing'
        Assert-Equal (Get-AgyPropertyValue $ht 'blankkey' 'def' -TrimString) 'def' 'Whitespace-only string returns Default with -TrimString'
        Assert-Equal (Get-AgyPropertyValue $null 'anything' 'fallback') 'fallback' 'Null object returns Default'
        $pso = [pscustomobject]@{ Alpha = '  val '; EmptyProp = $null }
        Assert-Equal (Get-AgyPropertyValue $pso 'alpha' 'd' -TrimString) 'val' 'Case-insensitive PSObject lookup with -TrimString'
        Assert-Equal (Get-AgyPropertyValue $pso 'emptyprop' 'd') 'd' 'PSObject stored null returns Default'

        # Get-AgySha256Hex: lowercase default, -UpperCase, -HexLength, AllowEmptyString/AllowEmptyCollection, -FilePath
        $emptyShaLower = 'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855'
        Assert-Equal (Get-AgySha256Hex -Text '') $emptyShaLower 'Empty string hashes to lowercase SHA-256 by default'
        Assert-Equal (Get-AgySha256Hex -Text '' -UpperCase) $emptyShaLower.ToUpperInvariant() '-UpperCase returns uppercase hex'
        Assert-Equal (Get-AgySha256Hex -Text 'abc' -HexLength 8) 'ba7816bf' '8-char lowercase prefix'
        Assert-Equal (Get-AgySha256Hex -Text 'abc' -HexLength 8 -UpperCase) 'BA7816BF' '8-char uppercase prefix'
        Assert-Equal (Get-AgySha256Hex -Bytes ([byte[]]@())) $emptyShaLower 'Empty byte array allowed and matches empty SHA-256'
        $sampleBytes = [System.Text.Encoding]::UTF8.GetBytes('plugin-common-sha-probe')
        $shaFile = Join-Path $tempRoot 'sha_probe.bin'
        [System.IO.File]::WriteAllBytes($shaFile, $sampleBytes)
        Assert-Equal (Get-AgySha256Hex -FilePath $shaFile) (Get-AgySha256Hex -Bytes $sampleBytes) '-FilePath matches -Bytes'
        Assert-Throws { [void](Get-AgySha256Hex -FilePath (Join-Path $tempRoot 'no_such_sha_file.bin')) } 'does not exist' 'Missing -FilePath throws'
    }

    Register-TestCase 'ProcessCapture: encoding, large stdin deadlock safety, and structured vs ThrowOnTimeout' {
        $nodeExe = Resolve-AgyNodeCommand -AllowSystemNodeFallback
        $utf16Script = "process.stdout.write(Buffer.from('ok-' + String.fromCharCode(0x00E9, 0x4E2D), 'utf16le'))"
        $encRes = Invoke-AgyCapturedProcess -FilePath $nodeExe -Arguments @('-e', $utf16Script) -OutputEncoding ([System.Text.Encoding]::Unicode)
        Assert-Equal $encRes.ExitCode 0 'UTF-16LE capture exits 0'
        Assert-Equal $encRes.Stdout ("ok-$([char]0x00E9)$([char]0x4E2D)") 'Invoke-AgyCapturedProcess honors custom -OutputEncoding'

        # Large (>128 KB) stdin + stdout echo must not deadlock pipes
        $largePayload = ('X' * 131072)
        $echoScript = "const chunks=[];process.stdin.on('data',c=>chunks.push(c));process.stdin.on('end',()=>{const s=Buffer.concat(chunks).toString('utf8');process.stdout.write(s);});"
        $pipeRes = Invoke-AgyCapturedProcess -FilePath $nodeExe -Arguments @('-e', $echoScript) -StdIn $largePayload -TimeoutMs 15000
        Assert-Equal $pipeRes.ExitCode 0 'Large stdin/stdout round-trip exits 0'
        Assert-True (-not $pipeRes.TimedOut) 'Large stdin/stdout round-trip does not time out'
        Assert-Equal $pipeRes.Stdout.Length $largePayload.Length 'Large stdin/stdout payload preserved without truncation or deadlock'

        # Timeout: structured return by default vs -ThrowOnTimeout
        $sleepArgs = @('-e', 'setTimeout(() => {}, 10000)')
        $structTimeout = Invoke-AgyCapturedProcess -FilePath $nodeExe -Arguments $sleepArgs -TimeoutMs 150
        Assert-True $structTimeout.TimedOut 'Short TimeoutMs reports TimedOut=$true'
        Assert-Equal $structTimeout.ExitCode 124 'TimedOut returns exit code 124'

        Assert-Throws { [void](Invoke-AgyCapturedProcess -FilePath $nodeExe -Arguments $sleepArgs -TimeoutMs 150 -ThrowOnTimeout) } 'timed out after' '-ThrowOnTimeout throws on timeout'
    }

    Register-TestCase 'TestAssertPrimitives: standalone void Assert-Throws default vs -PassThru' {
        $primPath = Join-Path $repoRoot 'test\TestAssertPrimitives.ps1'
        $psPrim = [System.Management.Automation.PowerShell]::Create()
        try {
            $null = $psPrim.AddScript({
                param($HelperPath)
                . $HelperPath
                $hasRunner = ($null -ne (Get-Command 'Invoke-TestCase' -ErrorAction SilentlyContinue)) -or
                    ($null -ne (Get-Command 'Invoke-RegisteredTestCases' -ErrorAction SilentlyContinue))
                $defaultOut = @(Assert-Throws { throw 'prim-boom-42' } 'prim-boom')
                $passThruOut = Assert-Throws { throw 'prim-boom-42' } 'prim-boom' -PassThru
                return [pscustomobject]@{
                    HasRunner    = [bool]$hasRunner
                    DefaultCount = $defaultOut.Count
                    PassThruText = [string]$passThruOut
                }
            }).AddArgument($primPath)
            $res = $psPrim.Invoke() | Select-Object -First 1
            Assert-True (-not $res.HasRunner) 'TestAssertPrimitives.ps1 defines no Invoke-TestCase or Invoke-RegisteredTestCases'
            Assert-Equal $res.DefaultCount 0 'Assert-Throws returns nothing by default'
            Assert-Equal $res.PassThruText 'prim-boom-42' 'Assert-Throws -PassThru returns thrown message'
        }
        finally {
            $psPrim.Dispose()
        }
    }

    Register-TestCase 'Mirror-PluginFiles: Invoke-AgyPluginRegistration copy vs link, exclusions, docs/*.{md,json} & empty docs prune' {
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        $utf8Bom = New-Object System.Text.UTF8Encoding($true)
        $regSrc = Join-Path $tempRoot 'reg_src'
        foreach ($d in @('assets', 'docs\sub', 'tools\__pycache__', 'sidecars\demo', 'shared\js', 'shared\ui', 'shared\ps')) {
            [void][System.IO.Directory]::CreateDirectory((Join-Path $regSrc $d))
        }
        [System.IO.File]::WriteAllText((Join-Path $regSrc 'plugin.json'), '{"id":"reg-demo","version":"1.0.0"}', $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $regSrc 'LICENSE'), 'MIT', $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $regSrc 'assets\logo.svg'), '<svg/>', $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $regSrc 'assets\panel-dark.png'), 'png', $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $regSrc 'docs\GUIDE.md'), '# Guide', $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $regSrc 'docs\sub\schema.json'), '{}', $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $regSrc 'docs\ignored.txt'), 'skip', $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $regSrc 'tools\helper.ps1'), "Write-Output 'ok'`r`n", $utf8Bom)
        [System.IO.File]::WriteAllText((Join-Path $regSrc 'tools\__pycache__\helper.pyc'), 'pyc', $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $regSrc 'sidecars\demo\sidecar.json'), '{"command":"node","args":["main.mjs"],"restart_policy":"always","env":{}}', $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $regSrc 'sidecars\demo\main.mjs'), 'export {}', $utf8NoBom)
        foreach ($rel in @(
            'shared\js\sidecarBootstrap.mjs', 'shared\js\dataDir.mjs', 'shared\js\fsAtomic.mjs', 'shared\js\classicUiBundle.mjs',
            'shared\ui\sidecarClient.js', 'shared\ui\themeSync.js', 'shared\ui\themeTokens.css',
            'shared\ui\twoClickArm.js', 'shared\ui\toast.js', 'shared\ui\components.css',
            'shared\ps\Mirror-PluginFiles.ps1', 'shared\ps\PsPrimitives.ps1'
        )) {
            [System.IO.File]::WriteAllText((Join-Path $regSrc $rel), '// shared', $utf8NoBom)
        }

        # 1. Copy mode without -ExtraSharedPs: includes assets/*.png, prunes stale assets/*.png, excludes docs/*.txt, Mirror-PluginFiles.ps1, and unrequested PsPrimitives.ps1
        $regCopyDst = Join-Path $tempRoot 'reg_copy_dst'
        [void][System.IO.Directory]::CreateDirectory((Join-Path $regCopyDst 'assets'))
        [System.IO.File]::WriteAllText((Join-Path $regCopyDst 'assets\stale-orphan.png'), 'stale', $utf8NoBom)
        Invoke-AgyPluginRegistration `
            -SourceRoot $regSrc `
            -PluginRoot $regCopyDst `
            -PluginId 'reg-demo' `
            -SidecarManifestRelPath 'sidecars\demo\sidecar.json' `
            -SidecarEntryRelPath 'sidecars\demo\main.mjs' `
            -Force `
            -RequiredRelPaths @('plugin.json', 'assets\logo.svg', 'assets\panel-dark.png', 'docs\GUIDE.md', 'docs\sub\schema.json', 'tools\helper.ps1', 'sidecars\demo\main.mjs', 'shared\ui\components.css') `
            -ForbiddenRelPaths @('assets\stale-orphan.png', 'docs\ignored.txt', 'tools\__pycache__', 'shared\ps\Mirror-PluginFiles.ps1', 'shared\ps\PsPrimitives.ps1')

        $copyManifest = ([System.IO.File]::ReadAllText((Join-Path $regCopyDst 'sidecars\demo\sidecar.json'), $utf8NoBom)) | ConvertFrom-Json
        Assert-Equal $copyManifest.args[0] 'main.mjs' 'Copy mode sets relative sidecar entrypoint arg'

        # 2. Copy mode with -ExtraSharedPs @('PsPrimitives.ps1') AND empty/non-matching src/docs prunes dest/docs
        [System.IO.File]::Delete((Join-Path $regSrc 'docs\GUIDE.md'))
        [System.IO.File]::Delete((Join-Path $regSrc 'docs\sub\schema.json'))
        Invoke-AgyPluginRegistration `
            -SourceRoot $regSrc `
            -PluginRoot $regCopyDst `
            -PluginId 'reg-demo' `
            -SidecarManifestRelPath 'sidecars\demo\sidecar.json' `
            -SidecarEntryRelPath 'sidecars\demo\main.mjs' `
            -ExtraSharedPs @('PsPrimitives.ps1') `
            -RequiredRelPaths @('shared\ps\PsPrimitives.ps1') `
            -ForbiddenRelPaths @('docs', 'shared\ps\Mirror-PluginFiles.ps1')
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $regCopyDst 'docs'))) 'Empty dest/docs pruned when no *.md/*.json remain in src/docs'

        # 3. LinkSource mode: junctions tools/ and shared/ and rewrites sidecar entrypoint to forward-slash source path
        $regLinkDst = Join-Path $tempRoot 'reg_link_dst'
        Invoke-AgyPluginRegistration `
            -SourceRoot $regSrc `
            -PluginRoot $regLinkDst `
            -PluginId 'reg-demo' `
            -SidecarManifestRelPath 'sidecars\demo\sidecar.json' `
            -SidecarEntryRelPath 'sidecars\demo\main.mjs' `
            -LinkToolsDir $true `
            -LinkSharedDir $true `
            -LinkSource `
            -LinkRequiredRelPaths @('plugin.json', 'tools\helper.ps1', 'shared\js\sidecarBootstrap.mjs', 'sidecars\demo\sidecar.json') `
            -LinkForbiddenRelPaths @('sidecars\demo\main.mjs')

        foreach ($juncSub in @('tools', 'shared')) {
            $jAttrs = [System.IO.File]::GetAttributes((Join-Path $regLinkDst $juncSub))
            Assert-True (($jAttrs -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) "LinkSource creates junction for $juncSub"
        }
        $linkManifest = ([System.IO.File]::ReadAllText((Join-Path $regLinkDst 'sidecars\demo\sidecar.json'), $utf8NoBom)) | ConvertFrom-Json
        Assert-Equal $linkManifest.args[0] (($regSrc -replace '\\', '/') + '/sidecars/demo/main.mjs') 'LinkSource writes forward-slash source entrypoint'
    }

    Register-TestCase 'P1-2a: TestRamScratch dot-source loads zero Add-Type assemblies and PsPrimitives provides user-key helpers standalone' {
        $psExe = Join-Path $PSHOME 'powershell.exe'
        $utf8Bom = New-Object System.Text.UTF8Encoding($true)
        $scratchPs = Join-Path $repoRoot 'ps\TestRamScratch.ps1'
        $primPs = Join-Path $repoRoot 'ps\PsPrimitives.ps1'

        # 1. Clean child process dot-sourcing TestRamScratch.ps1 must not trigger Add-Type
        $probeScratchScript = Join-Path $tempRoot 'probe_lazy_addtype.ps1'
        $probeScratchBody = @"
Set-StrictMode -Version Latest
`$ErrorActionPreference = 'Stop'
. '$($scratchPs.Replace("'", "''"))'
`$safeDeleteBeforeRefusal = (`$null -ne ('AntigravityPluginCommon.SafeDeleteNative' -as [type]))
`$procLoaded = (`$null -ne ([System.Management.Automation.PSTypeName]'AgyNativeProc').Type)
`$memLoaded = (`$null -ne ([System.Management.Automation.PSTypeName]'AgyNativeMem').Type)
`$refusedRoot = `$false
try {
    Remove-DirectoryReparseSafe -Path 'C:\'
}
catch {
    `$refusedRoot = `$true
}
`$safeDeleteAfterRefusal = (`$null -ne ('AntigravityPluginCommon.SafeDeleteNative' -as [type]))
[pscustomobject]@{
    SafeDeleteBeforeRefusal = `$safeDeleteBeforeRefusal
    SafeDeleteAfterRefusal  = `$safeDeleteAfterRefusal
    RefusedRoot             = `$refusedRoot
    ProcLoaded              = `$procLoaded
    MemLoaded               = `$memLoaded
    HasSanitizedUserKey     = (`$null -ne (Get-Command 'Get-AgyTestSanitizedUserKey' -ErrorAction SilentlyContinue))
    HasReservedName         = (`$null -ne (Get-Command 'Test-AgyWindowsReservedName' -ErrorAction SilentlyContinue))
} | ConvertTo-Json -Compress
"@
        [System.IO.File]::WriteAllText($probeScratchScript, $probeScratchBody, $utf8Bom)
        $scratchRes = Invoke-AgyCapturedProcess -FilePath $psExe -Arguments @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $probeScratchScript)
        Assert-Equal $scratchRes.ExitCode 0 ("Clean child TestRamScratch probe failed: $($scratchRes.Stderr)")
        $scratchJson = $scratchRes.Stdout.Trim() | ConvertFrom-Json
        Assert-True (-not [bool]$scratchJson.SafeDeleteBeforeRefusal) 'AntigravityPluginCommon.SafeDeleteNative must not be loaded at TestRamScratch dot-source time'
        Assert-True ([bool]$scratchJson.RefusedRoot) 'Remove-DirectoryReparseSafe must still refuse C:\'
        Assert-True (-not [bool]$scratchJson.SafeDeleteAfterRefusal) 'AntigravityPluginCommon.SafeDeleteNative must not be loaded when Assert-SafeDeleteTargetPath rejects path'
        Assert-True (-not [bool]$scratchJson.ProcLoaded) 'AgyNativeProc must not be loaded at TestRamScratch dot-source time'
        Assert-True (-not [bool]$scratchJson.MemLoaded) 'AgyNativeMem must not be loaded at TestRamScratch dot-source time'
        Assert-True ([bool]$scratchJson.HasSanitizedUserKey) 'Get-AgyTestSanitizedUserKey available after dot-sourcing TestRamScratch.ps1'
        Assert-True ([bool]$scratchJson.HasReservedName) 'Test-AgyWindowsReservedName available after dot-sourcing TestRamScratch.ps1'

        # 2. Clean child process dot-sourcing PsPrimitives.ps1 standalone provides both relocated helpers
        $probePrimScript = Join-Path $tempRoot 'probe_ps_primitives_standalone.ps1'
        $probePrimBody = @"
Set-StrictMode -Version Latest
`$ErrorActionPreference = 'Stop'
. '$($primPs.Replace("'", "''"))'
[pscustomobject]@{
    HasSanitizedUserKey = (`$null -ne (Get-Command 'Get-AgyTestSanitizedUserKey' -ErrorAction SilentlyContinue))
    HasReservedName     = (`$null -ne (Get-Command 'Test-AgyWindowsReservedName' -ErrorAction SilentlyContinue))
    ReservedCon         = (Test-AgyWindowsReservedName -Name 'CON')
    ReservedConExt      = (Test-AgyWindowsReservedName -Name 'con.txt')
    ReservedNormal      = (Test-AgyWindowsReservedName -Name 'normal')
    UserKeyCon          = (Get-AgyTestSanitizedUserKey -Username 'CON' -UserSid 'S-1-5-21-1-2-3-1001')
    UserKeyNormal       = (Get-AgyTestSanitizedUserKey -Username 'Alice' -UserSid 'S-1-5-21-1-2-3-1002')
} | ConvertTo-Json -Compress
"@
        [System.IO.File]::WriteAllText($probePrimScript, $probePrimBody, $utf8Bom)
        $primRes = Invoke-AgyCapturedProcess -FilePath $psExe -Arguments @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $probePrimScript)
        Assert-Equal $primRes.ExitCode 0 ("Clean child PsPrimitives standalone probe failed: $($primRes.Stderr)")
        $primJson = $primRes.Stdout.Trim() | ConvertFrom-Json
        Assert-True ([bool]$primJson.HasSanitizedUserKey) 'PsPrimitives.ps1 standalone defines Get-AgyTestSanitizedUserKey'
        Assert-True ([bool]$primJson.HasReservedName) 'PsPrimitives.ps1 standalone defines Test-AgyWindowsReservedName'
        Assert-True ([bool]$primJson.ReservedCon) 'Test-AgyWindowsReservedName recognizes CON'
        Assert-True ([bool]$primJson.ReservedConExt) 'Test-AgyWindowsReservedName recognizes con.txt'
        Assert-True (-not [bool]$primJson.ReservedNormal) 'Test-AgyWindowsReservedName returns false for normal name'
        Assert-Equal $primJson.UserKeyCon 'u_con_1001' 'Get-AgyTestSanitizedUserKey prefixes reserved username'
        Assert-Equal $primJson.UserKeyNormal 'alice_1002' 'Get-AgyTestSanitizedUserKey sanitizes username and appends RID'

        # 3. Mixed-version skew guard: pre-existing Get-AgyPropertyValue without Get-AgyTestSanitizedUserKey still loads PsPrimitives.ps1
        $probeSkewScript = Join-Path $tempRoot 'probe_ps_primitives_skew.ps1'
        $probeSkewBody = @"
Set-StrictMode -Version Latest
`$ErrorActionPreference = 'Stop'
function Get-AgyPropertyValue { param(`$Object, `$Name, `$Default = `$null, [switch]`$TrimString) return `$Default }
. '$($scratchPs.Replace("'", "''"))'
[pscustomobject]@{
    HasSanitizedUserKey = (`$null -ne (Get-Command 'Get-AgyTestSanitizedUserKey' -ErrorAction SilentlyContinue))
    HasReservedName     = (`$null -ne (Get-Command 'Test-AgyWindowsReservedName' -ErrorAction SilentlyContinue))
} | ConvertTo-Json -Compress
"@
        [System.IO.File]::WriteAllText($probeSkewScript, $probeSkewBody, $utf8Bom)
        $skewRes = Invoke-AgyCapturedProcess -FilePath $psExe -Arguments @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $probeSkewScript)
        Assert-Equal $skewRes.ExitCode 0 ("Clean child mixed-version skew probe failed: $($skewRes.Stderr)")
        $skewJson = $skewRes.Stdout.Trim() | ConvertFrom-Json
        Assert-True ([bool]$skewJson.HasSanitizedUserKey) 'Mixed-version guard loads PsPrimitives.ps1 when Get-AgyTestSanitizedUserKey is missing'
        Assert-True ([bool]$skewJson.HasReservedName) 'Mixed-version guard provides Test-AgyWindowsReservedName'
    }

    Invoke-RegisteredTestCases -Salt 'Test-PluginCommon'
}
finally {
    if (Test-Path -LiteralPath $tempRoot) {
        Remove-DirectoryReparseSafe -Path $tempRoot
    }
}

Complete-TestSuite -SuiteName 'Test-PluginCommon.ps1'
