#Requires -Version 5.1
<#
.SYNOPSIS
    Unit tests for ps/SafeDelete.ps1, ps/Mirror-PluginFiles.ps1, ps/Build-PluginRelease.ps1,
    and ps/TestEnvResolvers.ps1.
#>
[CmdletBinding(PositionalBinding = $false)]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repoRoot = Split-Path -Parent $PSScriptRoot
. (Join-Path $repoRoot 'ps\SafeDelete.ps1')
. (Join-Path $repoRoot 'ps\Mirror-PluginFiles.ps1')
. (Join-Path $repoRoot 'ps\TestEnvResolvers.ps1')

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

$tempRoot = Join-Path ([System.IO.Path]::GetTempPath()) ('pc_ps_test_' + [Guid]::NewGuid().ToString('N'))
[void][System.IO.Directory]::CreateDirectory($tempRoot)

try {
    Invoke-TestCase 'SafeDelete: Remove-DirectoryReparseSafe unlinks junction without touching target' {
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

    Invoke-TestCase 'SafeDelete: Clear-DirectoryContentsReparseSafe preserves root and excludes' {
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

    Invoke-TestCase 'SafeDelete: refuses drive roots and reparse root clear' {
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

    Invoke-TestCase 'Mirror-PluginFiles: Sync-PluginMirror excludes and prunes __pycache__ and *.pyc' {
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

    Invoke-TestCase 'Mirror-PluginFiles: Sync-PluginBundleFiles + Test-PluginRegisteredLayout + Assert-SafePluginRoot' {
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

    Invoke-TestCase 'Build-PluginRelease: deterministic zip, shared flattening, extra assets & unified SHA256SUMS.txt' {
        $mockRepo = Join-Path $tempRoot 'mock_plugin_repo'
        foreach ($d in @('assets', 'docs', 'sidecars\demo', 'tests', 'shared\.git', 'shared\tests', 'shared\ps', 'shared\js', 'shared\ui', 'scripts')) {
            [void][System.IO.Directory]::CreateDirectory((Join-Path $mockRepo $d))
        }
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        $utf8Bom = New-Object System.Text.UTF8Encoding($true)

        [System.IO.File]::WriteAllText((Join-Path $mockRepo 'plugin.json'), '{"id":"demo-plugin","version":"1.2.3"}', $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $mockRepo 'sidecars\demo\package.json'), '{"name":"demo","version":"1.2.3"}', $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $mockRepo 'Register-Plugin.ps1'), "Write-Host 'hi'`r`n", $utf8Bom)
        [System.IO.File]::WriteAllText((Join-Path $mockRepo 'assets\logo.svg'), '<svg/>', $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $mockRepo 'assets\panel-dark.png'), 'png', $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $mockRepo 'docs\ARCHITECTURE.md'), '# Arch', $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $mockRepo 'sidecars\demo\main.mjs'), 'console.log(1);', $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $mockRepo 'tests\Test-Demo.ps1'), 'Write-Host 1', $utf8Bom)
        [System.IO.File]::WriteAllText((Join-Path $mockRepo 'shared\.git\HEAD'), 'ref: refs/heads/dev', $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $mockRepo 'shared\tests\x.ps1'), 'x', $utf8Bom)
        [System.IO.File]::WriteAllText((Join-Path $mockRepo 'shared\ps\SafeDelete.ps1'), '# safe', $utf8Bom)
        [System.IO.File]::WriteAllText((Join-Path $mockRepo 'shared\ps\Mirror-PluginFiles.ps1'), '# mirror', $utf8Bom)
        [System.IO.File]::WriteAllText((Join-Path $mockRepo 'shared\js\dataDir.mjs'), 'export const x = 1;', $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $mockRepo 'shared\ui\twoClickArm.js'), 'export class TwoClickArmController {}', $utf8NoBom)

        $extraScript = Join-Path $mockRepo 'scripts\Extra.ps1'
        [System.IO.File]::WriteAllText($extraScript, "param([string]`$OutputDir)`n[System.IO.File]::WriteAllText((Join-Path `$OutputDir 'extra-asset.json'), '{""ok"":true}', (New-Object System.Text.UTF8Encoding(`$false)))`n", $utf8Bom)

        $out1 = Join-Path $tempRoot 'dist1'
        $out2 = Join-Path $tempRoot 'dist2'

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
            Assert-True (-not ($names -contains 'assets/panel-dark.png')) 'Dev screenshots excluded'
            Assert-True (-not ($names -contains 'tests/Test-Demo.ps1')) 'tests/ excluded'
            Assert-True (-not ($names -contains 'shared/.git/HEAD')) 'shared/.git excluded'
            Assert-True (-not ($names -contains 'shared/tests/x.ps1')) 'shared/tests excluded'

            $psEntry = $zip.Entries | Where-Object { $_.FullName -eq 'Register-Plugin.ps1' } | Select-Object -First 1
            $ms = New-Object System.IO.MemoryStream
            $s = $psEntry.Open(); $s.CopyTo($ms); $s.Dispose()
            $psBytes = $ms.ToArray(); $ms.Dispose()
            Assert-True ($psBytes[0] -eq 0xEF -and $psBytes[1] -eq 0xBB -and $psBytes[2] -eq 0xBF) 'PS1 entry preserves UTF-8 BOM'
        }
        finally {
            $zip.Dispose()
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

    Invoke-TestCase 'TestEnvResolvers: AGY_NODE_PATH, SIDECAR_SDK_LOADER, Python & Write-PerfBudgetSummary' {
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
        $summary = Write-PerfBudgetSummary -Results $sampleResults -JsonReport $reportPath -WarningAction SilentlyContinue
        Assert-True $summary.BudgetBreached 'Budget breach detected'
        Assert-Equal $summary.SlowSuites.Count 1 'One slow suite detected'
        Assert-True ([System.IO.File]::Exists($reportPath)) 'JSON report written'
        $parsedReport = ([System.IO.File]::ReadAllText($reportPath)) | ConvertFrom-Json
        Assert-Equal $parsedReport.suites[0].Name 'SlowSuite' 'Slowest-first sort in JSON report'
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
