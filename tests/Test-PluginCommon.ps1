#Requires -Version 5.1
<#
.SYNOPSIS
    Unit tests for ps/SafeDelete.ps1, ps/Mirror-PluginFiles.ps1, ps/Build-PluginRelease.ps1,
    ps/TestRamScratch.ps1, and test/*.ps1 / test/checkSyntax.mjs helpers.
#>
[CmdletBinding(PositionalBinding = $false)]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repoRoot = Split-Path -Parent $PSScriptRoot
. (Join-Path $repoRoot 'ps\SafeDelete.ps1')
. (Join-Path $repoRoot 'ps\Mirror-PluginFiles.ps1')
. (Join-Path $repoRoot 'ps\TestRamScratch.ps1')
. (Join-Path $repoRoot 'test\TestCliResolvers.ps1')
. (Join-Path $repoRoot 'test\TestOrder.ps1')
. (Join-Path $repoRoot 'test\TestPerfBudget.ps1')
. (Join-Path $repoRoot 'test\TestRunnerCore.ps1')

$buildScript = Join-Path $repoRoot 'ps\Build-PluginRelease.ps1'

Add-Type -AssemblyName System.IO.Compression.FileSystem

$script:Passed = 0
$script:Failed = 0

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) {
        throw "Assertion failed: $Message"
    }
}

function Assert-Equal {
    param($Actual, $Expected, [string]$Message)
    if ($Actual -ne $Expected) {
        throw "Assertion failed ($Message): expected '$Expected', got '$Actual'."
    }
}

function Invoke-TestCase {
    param([string]$Name, [scriptblock]$Body)
    try {
        & $Body
        $script:Passed++
        Write-Host ("  [PASS] {0}" -f $Name) -ForegroundColor Green
    }
    catch {
        $script:Failed++
        Write-Host ("  [FAIL] {0}: {1}" -f $Name, $_.Exception.Message) -ForegroundColor Red
    }
}

function Register-TestCase {
    param([string]$Name, [scriptblock]$Body)
    $script:RegisteredCases.Add([pscustomobject]@{
        Name = $Name
        Body = $Body
    })
}

function New-MockSubstDrive {
    param([Parameter(Mandatory = $true)][string]$TargetDir)
    foreach ($ltr in @('Z', 'Y', 'X', 'W', 'V', 'U', 'T', 'S', 'Q', 'P', 'N', 'M')) {
        if ($null -ne (Get-PSDrive -Name $ltr -ErrorAction SilentlyContinue)) { continue }
        if ([System.IO.Directory]::Exists("${ltr}:\")) { continue }
        $global:LASTEXITCODE = 0
        & subst.exe "${ltr}:" $TargetDir 2>$null | Out-Null
        if ($LASTEXITCODE -eq 0 -and [System.IO.Directory]::Exists("${ltr}:\")) {
            return $ltr
        }
    }
    throw 'No free drive letter available for mock subst RAMDisk.'
}

function Remove-MockSubstDrive {
    param([AllowEmptyString()][string]$DriveLetter)
    if (-not [string]::IsNullOrWhiteSpace($DriveLetter)) {
        try { & subst.exe "${DriveLetter}:" /d 2>$null | Out-Null } catch {}
    }
}

$script:RegisteredCases = New-Object System.Collections.Generic.List[object]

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
            -BundleFiles @('plugin.json', 'LICENSE', 'assets\logo.svg', 'sidecars\demo\main.mjs') `
            -CopyMap @{ 'sidecars\demo\shared\js\dataDir.mjs' = 'shared\js\dataDir.mjs' } `
            -MirrorDirs @('docs') `
            -PruneDirs @('assets', 'docs', 'sidecars\demo') `
            -PreserveDestRelPaths @('sidecars\demo\sidecar.json')
        Assert-True ($sync.CopiedCount -ge 5) 'Expected copied files'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $dst 'assets\screenshot.png'))) 'Dev screenshot must not be copied'
        $valid = Test-PluginRegisteredLayout `
            -PluginRoot $dst `
            -RequiredRelPaths @('plugin.json', 'LICENSE', 'assets\logo.svg', 'docs\ARCHITECTURE.md', 'sidecars\demo\main.mjs', 'sidecars\demo\shared\js\dataDir.mjs') `
            -ForbiddenRelPaths @('assets\screenshot.png') `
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
                KEEP_ME               = 'yes'
                SERIAL_MONITOR_SCRIPT = 'stale'
                CRB_TEST_STALE        = 'drop'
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
            -RemoveEnvKeys @('SERIAL_MONITOR_SCRIPT') `
            -RemoveEnvPrefixes @('CRB_TEST_') `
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
        Assert-True ($null -eq $parsed.env.PSObject.Properties['SERIAL_MONITOR_SCRIPT']) 'RemoveEnvKeys applied'
        Assert-True ($null -eq $parsed.env.PSObject.Properties['CRB_TEST_STALE']) 'RemoveEnvPrefixes applied'
        Assert-True (-not [string]::IsNullOrWhiteSpace($parsed.env.DEMO_SYNCED_AT)) 'SyncTimestampEnvVar populated'
    }

    Register-TestCase 'Build-PluginRelease: deterministic zip, TODO.md exclusion, SharedInclude opt-in, extra assets & unified SHA256SUMS.txt' {
        $mockRepo = Join-Path $tempRoot 'mock_plugin_repo'
        foreach ($d in @('assets', 'docs', 'sidecars\demo', 'tests', 'shared\.git', 'shared\test', 'shared\tests', 'shared\ps', 'shared\js', 'shared\ui', 'shared\py\antigravity_common', 'scripts')) {
            [void][System.IO.Directory]::CreateDirectory((Join-Path $mockRepo $d))
        }
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        $utf8Bom = New-Object System.Text.UTF8Encoding($true)

        [System.IO.File]::WriteAllText((Join-Path $mockRepo 'plugin.json'), '{"id":"demo-plugin","version":"1.2.3"}', $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $mockRepo 'sidecars\demo\package.json'), '{"name":"demo","version":"1.2.3"}', $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $mockRepo 'TODO.md'), '# Internal TODO', $utf8NoBom)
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
        [System.IO.File]::WriteAllText((Join-Path $mockRepo 'shared\ps\Mirror-PluginFiles.ps1'), '# mirror', $utf8Bom)
        [System.IO.File]::WriteAllText((Join-Path $mockRepo 'shared\ps\TestRamScratch.ps1'), '# scratch', $utf8Bom)
        [System.IO.File]::WriteAllText((Join-Path $mockRepo 'shared\js\dataDir.mjs'), 'export const x = 1;', $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $mockRepo 'shared\ui\twoClickArm.js'), 'export class TwoClickArmController {}', $utf8NoBom)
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
            Assert-True ($names -contains 'shared/ps/Mirror-PluginFiles.ps1') 'shared runtime PS included'
            Assert-True ($names -contains 'shared/js/dataDir.mjs') 'shared runtime JS included'
            Assert-True ($names -contains 'shared/ui/twoClickArm.js') 'shared runtime UI included'
            Assert-True (-not ($names -contains 'TODO.md')) 'TODO.md excluded by default'
            Assert-True (-not ($names -contains 'shared/ps/TestRamScratch.ps1')) 'shared/ps/TestRamScratch.ps1 excluded by default'
            Assert-True (-not ($names -contains 'shared/py/antigravity_common/data_dir.py')) 'shared/py/*.py excluded by default'
            Assert-True (-not ($names -contains 'assets/panel-dark.png')) 'Dev screenshots excluded'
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

    Register-TestCase 'TestEnvResolvers: AGY_NODE_PATH, SIDECAR_SDK_LOADER, Python & Write-PerfBudgetSummary' {
        $fakeExe = Join-Path $tempRoot 'fake-agy-node.cmd'
        [System.IO.File]::WriteAllText($fakeExe, '@echo off')
        $savedAgy = $env:AGY_NODE_PATH
        $savedSdk = $env:SIDECAR_SDK_LOADER
        $savedPy = $env:SERIAL_MONITOR_PYTHON
        try {
            $env:AGY_NODE_PATH = $fakeExe
            Assert-Equal (Resolve-AgyNodeCommand) $fakeExe 'AGY_NODE_PATH override'

            $fakeLoader = Join-Path $tempRoot 'register_loader.js'
            [System.IO.File]::WriteAllText($fakeLoader, '// loader')
            $env:SIDECAR_SDK_LOADER = $fakeLoader
            $uri = Resolve-SidecarSdkLoaderUri
            Assert-True ($uri.StartsWith('file:///')) 'Loader URI starts with file:///'

            $fakePy = Join-Path $tempRoot 'python.exe'
            [System.IO.File]::WriteAllText($fakePy, 'exe')
            $env:SERIAL_MONITOR_PYTHON = $fakePy
            Assert-Equal (Resolve-PythonToolCommand) $fakePy 'SERIAL_MONITOR_PYTHON override'
        }
        finally {
            if ($null -eq $savedAgy) { Remove-Item Env:\AGY_NODE_PATH -ErrorAction SilentlyContinue } else { $env:AGY_NODE_PATH = $savedAgy }
            if ($null -eq $savedSdk) { Remove-Item Env:\SIDECAR_SDK_LOADER -ErrorAction SilentlyContinue } else { $env:SIDECAR_SDK_LOADER = $savedSdk }
            if ($null -eq $savedPy) { Remove-Item Env:\SERIAL_MONITOR_PYTHON -ErrorAction SilentlyContinue } else { $env:SERIAL_MONITOR_PYTHON = $savedPy }
        }

        $reportPath = Join-Path $tempRoot 'perf-report.json'
        $sampleResults = @(
            [pscustomobject]@{ Name = 'FastSuite'; Status = 'PASS'; ElapsedSeconds = 0.5; Details = 'ok' },
            [pscustomobject]@{ Name = 'SlowSuite'; Status = 'PASS'; ElapsedSeconds = 35.2; Details = 'slow' }
        )
        $summary = Write-PerfBudgetSummary -Results $sampleResults -JsonReport $reportPath -OrderMode 'shuffle' -OrderSeed 987654 -WarningAction SilentlyContinue
        Assert-True $summary.BudgetBreached 'Budget breach detected'
        Assert-Equal $summary.SlowSuites.Count 1 'One slow suite detected'
        Assert-Equal $summary.OrderMode 'shuffle' 'Summary exposes OrderMode'
        Assert-Equal $summary.OrderSeed 987654 'Summary exposes OrderSeed'
        Assert-True ([System.IO.File]::Exists($reportPath)) 'JSON report written'
        $parsedReport = ([System.IO.File]::ReadAllText($reportPath)) | ConvertFrom-Json
        Assert-Equal $parsedReport.suites[0].Name 'SlowSuite' 'Slowest-first sort in JSON report'
        Assert-Equal $parsedReport.orderMode 'shuffle' 'JSON report includes camelCase orderMode'
        Assert-Equal ([int]$parsedReport.orderSeed) 987654 'JSON report includes camelCase orderSeed'
    }

    Register-TestCase 'TestEnvResolvers: Enter-TestRamScratch & Exit-TestRamScratch lifecycle and re-entrancy' {
        $caseDir = Join-Path $tempRoot 'ram_lifecycle'
        $substBack = Join-Path $caseDir 'subst_back'
        $crbData = Join-Path $caseDir 'crb_data'
        $origMockTemp = Join-Path $caseDir 'orig_temp'
        foreach ($d in @($substBack, $crbData, $origMockTemp)) {
            [void][System.IO.Directory]::CreateDirectory($d)
        }

        $envKeys = @(
            'CACHED_RAM_BUILD_DATA_DIR', 'ANTIGRAVITY_APP_DATA_DIR',
            'TEMP', 'TMP', 'AGY_TEST_FIXED_TEMP_DIR', 'CRB_TEST_FIXED_TEMP_DIR',
            'AGY_TEST_RAM_SCRATCH_ACTIVE', 'PYTHONDONTWRITEBYTECODE',
            'CI', 'GITHUB_ACTIONS'
        )
        $savedEnv = @{}
        foreach ($k in $envKeys) {
            $savedEnv[$k] = [System.Environment]::GetEnvironmentVariable($k, 'Process')
        }

        $drive = ''
        $outerHandle = $null
        try {
            $drive = New-MockSubstDrive -TargetDir $substBack
            $ramRoot = "${drive}:\crb_tests_root"
            $locksDir = Join-Path $ramRoot 'tests\.locks'
            [void][System.IO.Directory]::CreateDirectory($locksDir)

            $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
            $cfgJson = (@{
                schemaVersion = 1
                state         = 'active'
                pendingJob    = $null
                volume        = @{ driveLetter = $drive }
                build         = @{ rootSubfolder = 'crb_tests_root' }
            } | ConvertTo-Json -Depth 4)
            [System.IO.File]::WriteAllText((Join-Path $crbData 'config.json'), $cfgJson, $utf8NoBom)

            $env:CACHED_RAM_BUILD_DATA_DIR = $crbData
            $env:TEMP = $origMockTemp
            $env:TMP = $origMockTemp
            Remove-Item Env:\AGY_TEST_RAM_SCRATCH_ACTIVE -ErrorAction SilentlyContinue
            Remove-Item Env:\AGY_TEST_FIXED_TEMP_DIR -ErrorAction SilentlyContinue
            Remove-Item Env:\CRB_TEST_FIXED_TEMP_DIR -ErrorAction SilentlyContinue
            Remove-Item Env:\CI -ErrorAction SilentlyContinue
            Remove-Item Env:\GITHUB_ACTIONS -ErrorAction SilentlyContinue

            $outerHandle = Enter-TestRamScratch -ProjectName 'PluginCommon-Unit' -MinFreeMB 1 -Quiet
            Assert-True $outerHandle.Active 'Outer Enter-TestRamScratch should be active'
            Assert-True (-not $outerHandle.Reentrant) 'Outer handle should not be reentrant'
            Assert-Equal $outerHandle.FixedTempDir $origMockTemp 'FixedTempDir preserves original TEMP'
            Assert-Equal $env:TEMP $outerHandle.RunDir 'TEMP redirected to runDir'
            Assert-Equal $env:TMP $outerHandle.RunDir 'TMP redirected to runDir'
            Assert-Equal $env:AGY_TEST_FIXED_TEMP_DIR $origMockTemp 'AGY_TEST_FIXED_TEMP_DIR set'
            Assert-Equal $env:CRB_TEST_FIXED_TEMP_DIR $origMockTemp 'CRB_TEST_FIXED_TEMP_DIR set'
            Assert-Equal $env:AGY_TEST_RAM_SCRATCH_ACTIVE '1' 'Re-entrancy guard env set'
            Assert-Equal $env:PYTHONDONTWRITEBYTECODE '1' 'PYTHONDONTWRITEBYTECODE set'
            Assert-True ([System.IO.Directory]::Exists($outerHandle.RunDir)) 'RunDir exists on mock RAM drive'
            Assert-True ([System.IO.File]::Exists($outerHandle.LockPath)) 'Lock file exists'

            $lockFileName = [System.IO.Path]::GetFileName($outerHandle.LockPath)
            Assert-True ($lockFileName -match '^\d+-\d+-test-[0-9a-f]{8}\.json$') "Lock filename matches schema: $lockFileName"
            $lockBytes = [System.IO.File]::ReadAllBytes($outerHandle.LockPath)
            Assert-True (-not ($lockBytes.Length -ge 3 -and $lockBytes[0] -eq 0xEF -and $lockBytes[1] -eq 0xBB -and $lockBytes[2] -eq 0xBF)) 'Lock JSON has no BOM'
            $lockObj = ($utf8NoBom.GetString($lockBytes)) | ConvertFrom-Json
            Assert-Equal ([int]$lockObj.pid) $PID 'Lock PID matches'
            Assert-Equal $lockObj.kind 'test' 'Lock kind is test'
            Assert-Equal $lockObj.project 'PluginCommon-Unit' 'Lock project matches'
            Assert-Equal $lockObj.runDir ([System.IO.Path]::GetFileName($outerHandle.RunDir)) 'Lock runDir leaf matches'

            # Re-entrant worker call must no-op without creating a second lock or altering *_FIXED_TEMP_DIR
            $nestedHandle = Enter-TestRamScratch -ProjectName 'Nested-Worker' -MinFreeMB 1 -Quiet
            Assert-True (-not $nestedHandle.Active) 'Nested handle Active must be false'
            Assert-True $nestedHandle.Reentrant 'Nested handle Reentrant must be true'
            Assert-Equal $nestedHandle.TempDir $outerHandle.RunDir 'Nested TempDir keeps outer runDir'
            Assert-Equal $nestedHandle.FixedTempDir $origMockTemp 'Nested FixedTempDir keeps original TEMP'
            Assert-Equal (@(Get-ChildItem -LiteralPath $locksDir -Filter '*.json')).Count 1 'No second lock created on re-entry'

            Exit-TestRamScratch -Handle $nestedHandle -Quiet
            Assert-True ([System.IO.File]::Exists($outerHandle.LockPath)) 'Exiting reentrant handle must not delete outer lock'
            Assert-True ([System.IO.Directory]::Exists($outerHandle.RunDir)) 'Exiting reentrant handle must not delete outer runDir'

            $savedRunDir = $outerHandle.RunDir
            Exit-TestRamScratch -Handle $outerHandle -Quiet
            $outerHandle = $null
            Assert-True (-not [System.IO.Directory]::Exists($savedRunDir)) 'RunDir deleted after Exit-TestRamScratch'
            Assert-Equal $env:TEMP $origMockTemp 'TEMP restored after Exit-TestRamScratch'
            Assert-Equal $env:TMP $origMockTemp 'TMP restored after Exit-TestRamScratch'
            Assert-Equal (@(Get-ChildItem -LiteralPath $locksDir -Filter '*.json')).Count 0 'Outer lock removed on exit'
            Assert-True ($null -eq [System.Environment]::GetEnvironmentVariable('AGY_TEST_RAM_SCRATCH_ACTIVE', 'Process')) 'AGY_TEST_RAM_SCRATCH_ACTIVE cleared'

            # Pre-existing AGY_TEST_FIXED_TEMP_DIR / CRB_TEST_FIXED_TEMP_DIR must be preserved and restored
            $preFixedAgy = Join-Path $caseDir 'pre_fixed_agy'
            $preFixedCrb = Join-Path $caseDir 'pre_fixed_crb'
            [void][System.IO.Directory]::CreateDirectory($preFixedAgy)
            [void][System.IO.Directory]::CreateDirectory($preFixedCrb)
            $env:AGY_TEST_FIXED_TEMP_DIR = $preFixedAgy
            $env:CRB_TEST_FIXED_TEMP_DIR = $preFixedCrb
            $hPreserved = Enter-TestRamScratch -ProjectName 'PreserveFixed' -MinFreeMB 1 -Quiet
            Assert-True $hPreserved.Active 'Enter-TestRamScratch active with pre-existing fixed temp'
            Assert-Equal $hPreserved.FixedTempDir $preFixedAgy 'FixedTempDir preserves existing AGY_TEST_FIXED_TEMP_DIR'
            Assert-Equal $env:AGY_TEST_FIXED_TEMP_DIR $preFixedAgy 'AGY_TEST_FIXED_TEMP_DIR not clobbered'
            Assert-Equal $env:CRB_TEST_FIXED_TEMP_DIR $preFixedCrb 'CRB_TEST_FIXED_TEMP_DIR not clobbered'
            Exit-TestRamScratch -Handle $hPreserved -Quiet
            Assert-Equal $env:AGY_TEST_FIXED_TEMP_DIR $preFixedAgy 'AGY_TEST_FIXED_TEMP_DIR restored after exit'
            Assert-Equal $env:CRB_TEST_FIXED_TEMP_DIR $preFixedCrb 'CRB_TEST_FIXED_TEMP_DIR restored after exit'
        }
        finally {
            if ($null -ne $outerHandle -and $outerHandle.Active) {
                try { Exit-TestRamScratch -Handle $outerHandle -Quiet } catch {}
            }
            foreach ($k in $envKeys) {
                if ($null -eq $savedEnv[$k]) {
                    [System.Environment]::SetEnvironmentVariable($k, $null, 'Process')
                }
                else {
                    [System.Environment]::SetEnvironmentVariable($k, $savedEnv[$k], 'Process')
                }
            }
            Remove-MockSubstDrive -DriveLetter $drive
        }
    }

    Register-TestCase 'TestEnvResolvers: Enter-TestRamScratch publish-then-check, opt-out & low-space fallbacks' {
        $caseDir = Join-Path $tempRoot 'ram_fallbacks'
        $substBack = Join-Path $caseDir 'subst_back'
        $crbData = Join-Path $caseDir 'crb_data'
        $origMockTemp = Join-Path $caseDir 'orig_temp'
        foreach ($d in @($substBack, $crbData, $origMockTemp)) {
            [void][System.IO.Directory]::CreateDirectory($d)
        }

        $envKeys = @(
            'CACHED_RAM_BUILD_DATA_DIR', 'TEMP', 'TMP',
            'AGY_TEST_FIXED_TEMP_DIR', 'CRB_TEST_FIXED_TEMP_DIR',
            'AGY_TEST_RAM_SCRATCH_ACTIVE', 'CI', 'GITHUB_ACTIONS'
        )
        $savedEnv = @{}
        foreach ($k in $envKeys) {
            $savedEnv[$k] = [System.Environment]::GetEnvironmentVariable($k, 'Process')
        }
        $origAtomicWriteFn = ${function:Write-AgyTestAtomicUtf8NoBom}
        $drive = ''
        try {
            $drive = New-MockSubstDrive -TargetDir $substBack
            $ramRoot = "${drive}:\sub_fb"
            $locksDir = Join-Path $ramRoot 'tests\.locks'
            [void][System.IO.Directory]::CreateDirectory($locksDir)

            $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
            $cfgPath = Join-Path $crbData 'config.json'
            $writeCfg = {
                param($state, $pending, $schema, $ltr, $sub)
                $json = (@{
                    schemaVersion = $schema
                    state         = $state
                    pendingJob    = $pending
                    volume        = @{ driveLetter = $ltr }
                    build         = @{ rootSubfolder = $sub }
                } | ConvertTo-Json -Depth 4)
                [System.IO.File]::WriteAllText($cfgPath, $json, $utf8NoBom)
            }

            $env:CACHED_RAM_BUILD_DATA_DIR = $crbData
            $env:TEMP = $origMockTemp
            $env:TMP = $origMockTemp
            Remove-Item Env:\AGY_TEST_RAM_SCRATCH_ACTIVE -ErrorAction SilentlyContinue
            Remove-Item Env:\CI -ErrorAction SilentlyContinue
            Remove-Item Env:\GITHUB_ACTIONS -ErrorAction SilentlyContinue

            & $writeCfg 'active' $null 1 $drive 'sub_fb'

            # Opt-out & CI skips
            $hNoRam = Enter-TestRamScratch -ProjectName 'OptOut' -NoRamTemp -Quiet
            Assert-True (-not $hNoRam.Active) '-NoRamTemp returns inactive handle'
            Assert-Equal $hNoRam.FallbackReason 'opted-out-or-ci' '-NoRamTemp fallback reason'

            $hCiSwitch = Enter-TestRamScratch -ProjectName 'CiSwitch' -CiOnly -Quiet
            Assert-True (-not $hCiSwitch.Active) '-CiOnly returns inactive handle'

            $env:CI = 'true'
            $hCiEnv = Enter-TestRamScratch -ProjectName 'CiEnv' -Quiet
            Assert-True (-not $hCiEnv.Active) 'CI=true returns inactive handle'
            Remove-Item Env:\CI -ErrorAction SilentlyContinue

            # Config validation fallbacks
            foreach ($badCfg in @(
                @{ state = 'unmounted'; pending = $null; schema = 1; ltr = $drive; sub = 'sub_fb' },
                @{ state = 'active'; pending = @{ action = 'Rebuild' }; schema = 1; ltr = $drive; sub = 'sub_fb' },
                @{ state = 'active'; pending = $null; schema = 2; ltr = $drive; sub = 'sub_fb' },
                @{ state = 'active'; pending = $null; schema = 1; ltr = 'C'; sub = 'sub_fb' },
                @{ state = 'active'; pending = $null; schema = 1; ltr = $drive; sub = 'tests' }
            )) {
                & $writeCfg $badCfg.state $badCfg.pending $badCfg.schema $badCfg.ltr $badCfg.sub
                $hBad = Enter-TestRamScratch -ProjectName 'BadCfg' -MinFreeMB 1 -Quiet
                Assert-True (-not $hBad.Active) "Bad config must fall back (state=$($badCfg.state), ltr=$($badCfg.ltr), sub=$($badCfg.sub))"
            }

            # Low-free-space fallback
            & $writeCfg 'active' $null 1 $drive 'sub_fb'
            $availMB = [math]::Floor((New-Object System.IO.DriveInfo("${drive}:\")).AvailableFreeSpace / 1MB)
            if ($availMB -lt 1048575) {
                $reqMB = [int]($availMB + 1)
                $hLow = Enter-TestRamScratch -ProjectName 'LowSpace' -MinFreeMB $reqMB -Quiet
                Assert-True (-not $hLow.Active) 'Low free space must fall back'
                Assert-Equal $hLow.FallbackReason 'low-free-space' 'Low free space reason'
                Assert-Equal (@(Get-ChildItem -LiteralPath $locksDir -Filter '*.json')).Count 0 'Low free space creates no lock'
            }

            # Publish-then-check: pendingJob appears right after lock write -> lock deleted & fallback
            $script:InjectedPending = $false
            $script:TargetCfgPath = $cfgPath
            $script:SavedAtomicFn = $origAtomicWriteFn
            Set-Item -Path 'Function:\Write-AgyTestAtomicUtf8NoBom' -Value {
                param([string]$Path, [string]$Content)
                & $script:SavedAtomicFn -Path $Path -Content $Content
                if (-not $script:InjectedPending) {
                    $script:InjectedPending = $true
                    $mutJson = (@{
                        schemaVersion = 1
                        state         = 'active'
                        pendingJob    = @{ action = 'Unmount' }
                        volume        = @{ driveLetter = ($Path.Substring(0, 1)) }
                        build         = @{ rootSubfolder = 'sub_fb' }
                    } | ConvertTo-Json -Depth 4)
                    [System.IO.File]::WriteAllText($script:TargetCfgPath, $mutJson, (New-Object System.Text.UTF8Encoding($false)))
                }
            }

            $hRace = Enter-TestRamScratch -ProjectName 'RaceCheck' -MinFreeMB 1 -Quiet
            Assert-True (-not $hRace.Active) 'Publish-then-check must abort when pendingJob appears'
            Assert-Equal $hRace.FallbackReason 'config-changed-after-lock' 'Publish-then-check fallback reason'
            Assert-Equal (@(Get-ChildItem -LiteralPath $locksDir -Filter '*.json')).Count 0 'Aborted lock file must be deleted'
            Assert-Equal $env:TEMP $origMockTemp 'TEMP remains original after publish-then-check abort'
        }
        finally {
            Set-Item -Path 'Function:\Write-AgyTestAtomicUtf8NoBom' -Value $origAtomicWriteFn
            foreach ($k in $envKeys) {
                if ($null -eq $savedEnv[$k]) {
                    [System.Environment]::SetEnvironmentVariable($k, $null, 'Process')
                }
                else {
                    [System.Environment]::SetEnvironmentVariable($k, $savedEnv[$k], 'Process')
                }
            }
            Remove-MockSubstDrive -DriveLetter $drive
        }
    }

    Register-TestCase 'TestEnvResolvers: ProjectName sanitization and ancestor reparse-point rejection' {
        Assert-Equal (Get-AgyTestSanitizedProjectName -ProjectName 'Antigravity-PluginCommon') 'Antigravity-PluginCommon' 'Valid project name'
        Assert-Equal (Get-AgyTestSanitizedProjectName -ProjectName '  my/bad:proj*name  ') 'my_bad_proj_name' 'Disallowed chars replaced'
        Assert-Equal (Get-AgyTestSanitizedProjectName -ProjectName '...__hello__...') 'hello' 'Leading/trailing dots and underscores stripped'
        foreach ($badName in @('..', '.', '...', 'CON', 'nul.txt', 'COM1', 'LPT9', 'aux')) {
            Assert-Equal (Get-AgyTestSanitizedProjectName -ProjectName $badName) 'test' "Reserved or dot name '$badName' falls back to test"
        }
        $longSan = Get-AgyTestSanitizedProjectName -ProjectName ('p_' + ('a' * 90))
        Assert-True ($longSan.Length -le 64 -and $longSan.Length -gt 0) 'Length capped at 64 chars'

        $caseDir = Join-Path $tempRoot 'ram_reparse'
        $substBack = Join-Path $caseDir 'subst_back'
        $crbData = Join-Path $caseDir 'crb_data'
        $juncTarget = Join-Path $caseDir 'junc_target'
        foreach ($d in @($substBack, $crbData, $juncTarget)) {
            [void][System.IO.Directory]::CreateDirectory($d)
        }

        $envKeys = @('CACHED_RAM_BUILD_DATA_DIR', 'AGY_TEST_RAM_SCRATCH_ACTIVE', 'CI', 'GITHUB_ACTIONS')
        $savedEnv = @{}
        foreach ($k in $envKeys) {
            $savedEnv[$k] = [System.Environment]::GetEnvironmentVariable($k, 'Process')
        }
        $drive = ''
        try {
            $drive = New-MockSubstDrive -TargetDir $substBack
            $ramRoot = "${drive}:\rep_root"
            [void][System.IO.Directory]::CreateDirectory($ramRoot)
            $cfgJson = (@{
                schemaVersion = 1
                state         = 'active'
                pendingJob    = $null
                volume        = @{ driveLetter = $drive }
                build         = @{ rootSubfolder = 'rep_root' }
            } | ConvertTo-Json -Depth 4)
            [System.IO.File]::WriteAllText((Join-Path $crbData 'config.json'), $cfgJson, (New-Object System.Text.UTF8Encoding($false)))

            $env:CACHED_RAM_BUILD_DATA_DIR = $crbData
            Remove-Item Env:\AGY_TEST_RAM_SCRATCH_ACTIVE -ErrorAction SilentlyContinue
            Remove-Item Env:\CI -ErrorAction SilentlyContinue
            Remove-Item Env:\GITHUB_ACTIONS -ErrorAction SilentlyContinue

            # 1. Junction at <RamRoot>\tests
            $testsPath = Join-Path $ramRoot 'tests'
            New-Item -ItemType Junction -Path $testsPath -Target $juncTarget | Out-Null
            $h1 = Enter-TestRamScratch -ProjectName 'Reparse1' -MinFreeMB 1 -Quiet
            Assert-True (-not $h1.Active) 'Junction at tests/ must fail'
            Assert-Equal $h1.FallbackReason 'tests-dir-missing-or-reparse' 'tests/ reparse reason'
            Remove-DirectoryReparseSafe -Path $testsPath

            # 2. Junction at <RamRoot>\tests\.locks
            [void][System.IO.Directory]::CreateDirectory($testsPath)
            $locksPath = Join-Path $testsPath '.locks'
            New-Item -ItemType Junction -Path $locksPath -Target $juncTarget | Out-Null
            $h2 = Enter-TestRamScratch -ProjectName 'Reparse2' -MinFreeMB 1 -Quiet
            Assert-True (-not $h2.Active) 'Junction at tests/.locks must fail'
            Assert-Equal $h2.FallbackReason 'locks-dir-missing-or-reparse' 'tests/.locks reparse reason'
            Remove-DirectoryReparseSafe -Path $locksPath

            # 3. Junction at <RamRoot>\tests\<userKey>
            [void][System.IO.Directory]::CreateDirectory($locksPath)
            $userKey = Get-AgyTestSanitizedUserKey
            $userDir = Join-Path $testsPath $userKey
            New-Item -ItemType Junction -Path $userDir -Target $juncTarget | Out-Null
            $h3 = Enter-TestRamScratch -ProjectName 'Reparse3' -MinFreeMB 1 -Quiet
            Assert-True (-not $h3.Active) 'Junction at tests/<userKey> must fail'
            Assert-Equal $h3.FallbackReason 'user-tests-dir-reparse' 'tests/<userKey> reparse reason'
            Assert-Equal (@(Get-ChildItem -LiteralPath $locksPath -Filter '*.json')).Count 0 'No lock left when user dir is reparse'
            Remove-DirectoryReparseSafe -Path $userDir
        }
        finally {
            foreach ($k in $envKeys) {
                if ($null -eq $savedEnv[$k]) {
                    [System.Environment]::SetEnvironmentVariable($k, $null, 'Process')
                }
                else {
                    [System.Environment]::SetEnvironmentVariable($k, $savedEnv[$k], 'Process')
                }
            }
            Remove-MockSubstDrive -DriveLetter $drive
        }
    }

    Register-TestCase 'TestEnvResolvers: TOCTOU-safe lazy orphan GC and hasUnresolvedTestLocks fail-closed abort' {
        $caseDir = Join-Path $tempRoot 'orphan_gc'
        $userTestsDir = Join-Path $caseDir 'tests\user_1001'
        $locksDir = Join-Path $caseDir 'tests\.locks'
        $juncSentinelDir = Join-Path $caseDir 'external_target'
        foreach ($d in @($userTestsDir, $locksDir, $juncSentinelDir)) {
            [void][System.IO.Directory]::CreateDirectory($d)
        }
        $sentinelFile = Join-Path $juncSentinelDir 'keep.txt'
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        [System.IO.File]::WriteAllText($sentinelFile, 'safe', $utf8NoBom)

        $orphanOld = Join-Path $userTestsDir 'proj-old-000001'
        $orphanRecent = Join-Path $userTestsDir 'proj-recent-000002'
        $liveRun = Join-Path $userTestsDir 'proj-live-000003'
        $orphanJunc = Join-Path $userTestsDir 'proj-junc-000004'
        foreach ($d in @($orphanOld, $orphanRecent, $liveRun)) {
            [void][System.IO.Directory]::CreateDirectory($d)
            [System.IO.File]::WriteAllText((Join-Path $d 'data.tmp'), 'x', $utf8NoBom)
        }
        New-Item -ItemType Junction -Path $orphanJunc -Target $juncSentinelDir | Out-Null

        $oldStamp = [DateTime]::UtcNow.AddSeconds(-30)
        [System.IO.Directory]::SetLastWriteTimeUtc($orphanOld, $oldStamp)
        [System.IO.Directory]::SetLastWriteTimeUtc($liveRun, $oldStamp)
        [System.IO.Directory]::SetLastWriteTimeUtc($orphanRecent, [DateTime]::UtcNow)

        Initialize-AgyTestNativeProcType
        $selfInfo = [AgyTestNativeProc]::QueryProcess([int]$PID)
        $selfFt = [string]$selfInfo.StartFileTimeUtc

        $deadLockPath = Join-Path $locksDir '999999-133000000000000000-test-deadbeef.json'
        $liveLockPath = Join-Path $locksDir "$PID-$selfFt-test-cafebabe.json"
        [System.IO.File]::WriteAllText($deadLockPath, (@{
            pid = 999999; startFileTimeUtc = '133000000000000000'; kind = 'test'; runDir = 'proj-old-000001'
        } | ConvertTo-Json -Compress), $utf8NoBom)
        [System.IO.File]::WriteAllText($liveLockPath, (@{
            pid = [int]$PID; startFileTimeUtc = $selfFt; kind = 'test'; runDir = 'proj-live-000003'
        } | ConvertTo-Json -Compress), $utf8NoBom)

        Invoke-AgyTestOrphanGc -UserTestsDir $userTestsDir -LocksDir $locksDir | Out-Null

        Assert-True (-not [System.IO.Directory]::Exists($orphanOld)) 'Aged unlocked orphan dir should be deleted'
        Assert-True ([System.IO.Directory]::Exists($orphanRecent)) 'Recent dir inside 10s safety window must survive'
        Assert-True ([System.IO.Directory]::Exists($liveRun)) 'Live locked runDir must survive'
        Assert-True ([System.IO.Directory]::Exists($orphanJunc)) 'Reparse-point candidate must be skipped'
        Assert-True ([System.IO.File]::Exists($sentinelFile)) 'External junction target must remain untouched'
        Assert-True (-not [System.IO.File]::Exists($deadLockPath)) 'Confirmed-dead lock file should be pruned'
        Assert-True ([System.IO.File]::Exists($liveLockPath)) 'Live lock file must survive'

        # Fail-closed #1: unparseable junk .json file aborts directory GC
        $orphanAbort1 = Join-Path $userTestsDir 'proj-abort-000005'
        [void][System.IO.Directory]::CreateDirectory($orphanAbort1)
        [System.IO.Directory]::SetLastWriteTimeUtc($orphanAbort1, $oldStamp)
        $junkLockPath = Join-Path $locksDir 'corrupt-junk.json'
        [System.IO.File]::WriteAllText($junkLockPath, '{not-valid-json', $utf8NoBom)

        $gcJunk = Invoke-AgyTestOrphanGc -UserTestsDir $userTestsDir -LocksDir $locksDir
        Assert-True $gcJunk.HasUnresolvedTestLocks 'Unparseable junk lock sets HasUnresolvedTestLocks'
        Assert-True ([System.IO.Directory]::Exists($orphanAbort1)) 'GC must abort and preserve orphan dirs when unparseable lock exists'
        Assert-True ([System.IO.File]::Exists($junkLockPath)) 'Unparseable junk lock must not be deleted'
        [System.IO.File]::Delete($junkLockPath)

        # Fail-closed #2: live filename-fallback lock with missing runDir aborts directory GC
        $fallbackLiveLock = Join-Path $locksDir "$PID-$selfFt-test-11223344.json"
        [System.IO.File]::WriteAllText($fallbackLiveLock, '', $utf8NoBom)
        $gcFallback = Invoke-AgyTestOrphanGc -UserTestsDir $userTestsDir -LocksDir $locksDir
        Assert-True $gcFallback.HasUnresolvedTestLocks 'Live filename-fallback lock sets HasUnresolvedTestLocks'
        Assert-True ([System.IO.Directory]::Exists($orphanAbort1)) 'GC must abort when live filename-fallback lock has null runDir'
        Assert-True ([System.IO.File]::Exists($fallbackLiveLock)) 'Live filename-fallback lock must survive'
        [System.IO.File]::Delete($fallbackLiveLock)

        # Fail-closed #3: pid <= 0 or non-numeric startFileTimeUtc never auto-pruned
        $badPidLock = Join-Path $locksDir '0-133000000000000000-test-badpid01.json'
        [System.IO.File]::WriteAllText($badPidLock, '{"pid":0,"startFileTimeUtc":"133000000000000000","runDir":"x"}', $utf8NoBom)
        $gcBadPid = Invoke-AgyTestOrphanGc -UserTestsDir $userTestsDir -LocksDir $locksDir
        Assert-True $gcBadPid.HasUnresolvedTestLocks 'pid <= 0 must fail closed'
        Assert-True ([System.IO.File]::Exists($badPidLock)) 'pid <= 0 lock must never be auto-pruned'
        Assert-True ([System.IO.Directory]::Exists($orphanAbort1)) 'pid <= 0 lock must abort dir GC'
        [System.IO.File]::Delete($badPidLock)

        $badFtLock = Join-Path $locksDir '999999-notnumeric-test-badft001.json'
        [System.IO.File]::WriteAllText($badFtLock, '{"pid":999999,"startFileTimeUtc":"not-numeric","runDir":"x"}', $utf8NoBom)
        $gcBadFt = Invoke-AgyTestOrphanGc -UserTestsDir $userTestsDir -LocksDir $locksDir
        Assert-True $gcBadFt.HasUnresolvedTestLocks 'Non-numeric startFileTimeUtc must fail closed'
        Assert-True ([System.IO.File]::Exists($badFtLock)) 'Non-numeric startFileTimeUtc lock must never be auto-pruned'
        [System.IO.File]::Delete($badFtLock)

        Remove-DirectoryReparseSafe -Path $orphanJunc
    }

    Register-TestCase 'TestEnvResolvers: Resolve-TestOrderConfig, Get-OrderedTestItems & Invoke-OrderedTestCases' {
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
        $psExe = Join-Path $PSHOME 'powershell.exe'
        $utf8Bom = New-Object System.Text.UTF8Encoding($true)
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)

        $miniRepo = Join-Path $tempRoot 'mini_plugin_docs'
        foreach ($d in @('docs', 'sidecars\demo')) {
            [void][System.IO.Directory]::CreateDirectory((Join-Path $miniRepo $d))
        }
        [System.IO.File]::WriteAllText((Join-Path $miniRepo 'plugin.json'), '{"id":"mini","version":"1.0.0"}', $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $miniRepo 'sidecars\demo\package.json'), '{"name":"demo","type":"module","version":"1.0.0"}', $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $miniRepo 'sidecars\demo\sidecar.json'), '{"command":"node","args":["main.mjs"],"restart_policy":"always","env":{},"ui_config":{"views":[{"entrypoint":"SIDECAR_UI_ENTRYPOINT_AUX_PANE"}]}}', $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $miniRepo 'docs\ARCH.md'), "# Architecture`nSee [README](../README.md).`n", $utf8NoBom)
        $goodReadme = @(
            '# Mini',
            '## Overview', 'Clean overview text.',
            '## Quick Start / Install', 'Install steps.',
            '## Usage', 'Usage text.',
            '## Configuration / Env Vars', 'Env vars.',
            '## Testing', 'See [architecture](docs/ARCH.md).',
            '## Troubleshooting', 'Troubleshooting.',
            '## Uninstall', 'Uninstall.',
            '## License', 'MIT.'
        ) -join "`n"
        [System.IO.File]::WriteAllText((Join-Path $miniRepo 'README.md'), "$goodReadme`n", $utf8NoBom)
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
    }

    Register-TestCase 'Invoke-PluginLint.ps1 & TestRunnerCore.ps1: lint driver and PASS/FAIL/SKIP suite matrix' {
        $lintScript = Join-Path $repoRoot 'test\Invoke-PluginLint.ps1'
        $lintProbe = Join-Path $tempRoot 'lint_probe'
        [void][System.IO.Directory]::CreateDirectory($lintProbe)
        $utf8Bom = New-Object System.Text.UTF8Encoding($true)
        [System.IO.File]::WriteAllText((Join-Path $lintProbe 'clean.ps1'), "Write-Output 'ok'`r`n", $utf8Bom)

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
    }

    Invoke-OrderedTestCases -Cases @($script:RegisteredCases.ToArray()) -Salt 'Test-PluginCommon' -InvokeCase {
        param($caseItem)
        Invoke-TestCase -Name $caseItem.Name -Body $caseItem.Body
    }
}
finally {
    if (Test-Path -LiteralPath $tempRoot) {
        Remove-DirectoryReparseSafe -Path $tempRoot
    }
}

Write-Host ''
Write-Host ("Test-PluginCommon.ps1: {0} passed, {1} failed." -f $script:Passed, $script:Failed) -ForegroundColor $(if ($script:Failed -eq 0) { 'Green' } else { 'Red' })
if ($script:Failed -gt 0) {
    exit 1
}
