#Requires -Version 5.1
<#
.SYNOPSIS
    Unit and integration tests for test/Update-RepoSlocDoc.ps1.
#>
[CmdletBinding(PositionalBinding = $false)]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repoRoot = Split-Path -Parent $PSScriptRoot
. (Join-Path $repoRoot 'ps\SafeDelete.ps1')
. (Join-Path $repoRoot 'test\TestAssertions.ps1')

$slocScript = Join-Path $repoRoot 'test\Update-RepoSlocDoc.ps1'
$encodingCheckScript = Join-Path $repoRoot 'test\Invoke-RepoEncodingAndDocsCheck.ps1'

Initialize-TestSuiteState

$tempRoot = Join-Path ([System.IO.Path]::GetTempPath()) ('pc_ps_sloc_' + [Guid]::NewGuid().ToString('N'))
[void][System.IO.Directory]::CreateDirectory($tempRoot)

function Invoke-IsolatedPsScript {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$ScriptPath,
        [Parameter(Mandatory = $false)][hashtable]$NamedParams = @{},
        [Parameter(Mandatory = $false)][hashtable]$EnvOverrides = @{}
    )

    $ps = [System.Management.Automation.PowerShell]::Create()
    try {
        $null = $ps.AddScript({
            param($TargetPath, $ParamsToPass, $EnvToSet)
            $saved = @{}
            foreach ($k in $EnvToSet.Keys) {
                $saved[$k] = [System.Environment]::GetEnvironmentVariable($k, 'Process')
                [System.Environment]::SetEnvironmentVariable($k, $EnvToSet[$k], 'Process')
            }
            try {
                $global:LASTEXITCODE = 0
                $output = @(& $TargetPath @ParamsToPass)
                $exitVar = $LASTEXITCODE
                return [pscustomobject]@{
                    ExitCode = $(if ($null -ne $exitVar) { [int]$exitVar } else { 0 })
                    Output   = $output
                }
            }
            finally {
                foreach ($k in $saved.Keys) {
                    [System.Environment]::SetEnvironmentVariable($k, $saved[$k], 'Process')
                }
            }
        }).AddArgument($ScriptPath).AddArgument($NamedParams).AddArgument($EnvOverrides)

        $invoked = $ps.Invoke()
        $errs = @($ps.Streams.Error | ForEach-Object { $_.Exception.Message })
        $exitVar = $ps.Runspace.SessionStateProxy.GetVariable('LASTEXITCODE')
        $lastCode = if ($null -ne $exitVar) { [int]$exitVar } else { 0 }

        $resObj = if ($invoked.Count -gt 0) { $invoked[0] } else { $null }
        $ec = if ($null -ne $resObj -and $resObj.PSObject.Properties['ExitCode']) {
            [int]$resObj.ExitCode
        }
        else {
            $lastCode
        }
        if ($errs.Count -gt 0 -and $ec -eq 0) {
            $ec = 1
        }
        return [pscustomobject]@{
            ExitCode = $ec
            Output   = $(if ($null -ne $resObj -and $resObj.PSObject.Properties['Output']) { $resObj.Output } else { @() })
            Errors   = $errs
        }
    }
    finally {
        $ps.Dispose()
    }
}

try {
    Register-TestCase 'Update-RepoSlocDoc: worktree-safe repo identification independent of folder leaf name' {
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        $utf8Bom = New-Object System.Text.UTF8Encoding($true)

        # 1. Structural markers -> Antigravity-PluginCommon even in unrelated leaf folder
        $markerDir = Join-Path $tempRoot 'unrelated-leaf-marker-01'
        foreach ($d in @('ps', 'test', 'tests', 'lint', '.github\workflows')) {
            [void][System.IO.Directory]::CreateDirectory((Join-Path $markerDir $d))
        }
        [System.IO.File]::WriteAllText((Join-Path $markerDir 'ps\TestRamScratch.ps1'), "`$x = 1`r`n", $utf8Bom)
        [System.IO.File]::WriteAllText((Join-Path $markerDir 'test\TestRunnerCore.ps1'), "`$y = 2`r`n", $utf8Bom)
        [System.IO.File]::WriteAllText((Join-Path $markerDir 'tests\Test-PluginCommonSloc.ps1'), "`$z = 3`r`n", $utf8Bom)

        $resMarker = & $slocScript -RepoRoot $markerDir -OutputPath (Join-Path $tempRoot 'marker-sloc.md') -PassThru
        Assert-Equal $resMarker.RepoName 'Antigravity-PluginCommon' 'Structural markers identify Antigravity-PluginCommon regardless of leaf name'
        Assert-True ($resMarker.Markdown.StartsWith('# Codebase SLoC Summary (Antigravity-PluginCommon)')) 'Title uses resolved RepoName'

        # 2. plugin.json alias resolution -> canonical Antigravity-* names
        $aliasCases = @(
            @{ Id = 'cached-ram-build'; Expected = 'Antigravity-CachedRAMBuild' },
            @{ Id = 'elevated-exec'; Expected = 'Antigravity-ElevatedExecution' },
            @{ Id = 'serial-monitor'; Expected = 'Antigravity-ESPRemoteSerial' },
            @{ Id = 'esp-zw-app-scanner'; Expected = 'Antigravity-ZWAppsScanner' }
        )
        foreach ($ac in $aliasCases) {
            $aliasDir = Join-Path $tempRoot ("leaf-alias-$($ac.Id)")
            [void][System.IO.Directory]::CreateDirectory((Join-Path $aliasDir 'sidecars\dummy'))
            [System.IO.File]::WriteAllText((Join-Path $aliasDir 'plugin.json'), "{`"name`":`"$($ac.Id)`"}", $utf8NoBom)
            [System.IO.File]::WriteAllText((Join-Path $aliasDir 'Register-Plugin.ps1'), "`$a = 1`r`n", $utf8Bom)
            $resAlias = & $slocScript -RepoRoot $aliasDir -OutputPath (Join-Path $tempRoot "$($ac.Id)-sloc.md") -PassThru
            Assert-Equal $resAlias.RepoName $ac.Expected "plugin.json '$($ac.Id)' resolves to '$($ac.Expected)'"
        }

        # 3. git remote.origin.url resolution in a leaf folder named something else
        $gitRemoteDir = Join-Path $tempRoot 'leaf-remote-xyz'
        [void][System.IO.Directory]::CreateDirectory($gitRemoteDir)
        $prevEap = $ErrorActionPreference
        try {
            $ErrorActionPreference = 'Continue'
            $null = & git init $gitRemoteDir 2>&1
            $null = & git -C $gitRemoteDir remote add origin 'https://github.com/Adam5Wu/Antigravity-ZWAppsScanner.git' 2>&1
        }
        finally {
            $ErrorActionPreference = $prevEap
        }
        [System.IO.File]::WriteAllText((Join-Path $gitRemoteDir 'Register-Plugin.ps1'), "`$r = 1`r`n", $utf8Bom)
        $resRemote = & $slocScript -RepoRoot $gitRemoteDir -OutputPath (Join-Path $tempRoot 'remote-sloc.md') -PassThru
        Assert-Equal $resRemote.RepoName 'Antigravity-ZWAppsScanner' 'git remote.origin.url stem resolves repo name'

        # 4. Explicit -RepoName overrides auto-detection
        $resOverride = & $slocScript -RepoRoot $gitRemoteDir -RepoName 'Antigravity-CachedRAMBuild' -OutputPath (Join-Path $tempRoot 'override-sloc.md') -PassThru
        Assert-Equal $resOverride.RepoName 'Antigravity-CachedRAMBuild' 'Explicit -RepoName overrides remote detection'

        # 5. Unidentifiable dir fails closed without falling back to folder leaf name
        $unknownDir = Join-Path $tempRoot 'Antigravity-PluginCommon'
        [void][System.IO.Directory]::CreateDirectory($unknownDir)
        Assert-Throws { & $slocScript -RepoRoot $unknownDir -PassThru } 'Unable to resolve repository identity' 'Must not fall back to Split-Path -Leaf'
    }

    Register-TestCase 'Update-RepoSlocDoc: git worktree .git-file discovery, exclusions, and non-git fallback' {
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        $utf8Bom = New-Object System.Text.UTF8Encoding($true)

        # Create a real git repo + worktree (where .git is a FILE)
        $mainRepo = Join-Path $tempRoot 'wt_origin_repo'
        [void][System.IO.Directory]::CreateDirectory($mainRepo)
        $wtDir = Join-Path $tempRoot 'wt_checkout_slug'
        $prevEap = $ErrorActionPreference
        try {
            $ErrorActionPreference = 'Continue'
            $null = & git init $mainRepo 2>&1
            $null = & git -C $mainRepo config core.autocrlf false 2>&1
            $null = & git -C $mainRepo config user.email 'test@example.com' 2>&1
            $null = & git -C $mainRepo config user.name 'Test' 2>&1
            [System.IO.File]::WriteAllText((Join-Path $mainRepo 'plugin.json'), '{"name":"esp-zw-app-scanner"}', $utf8NoBom)
            [System.IO.File]::WriteAllText((Join-Path $mainRepo 'Register-Plugin.ps1'), "`$a = 1`r`n", $utf8Bom)
            [System.IO.File]::WriteAllText((Join-Path $mainRepo 'README.md'), "# Title`nHello world`n", $utf8NoBom)
            [System.IO.File]::WriteAllText((Join-Path $mainRepo '.gitignore'), "ignored.js`n", $utf8NoBom)
            $null = & git -C $mainRepo add plugin.json Register-Plugin.ps1 README.md .gitignore 2>&1
            $null = & git -C $mainRepo commit --no-gpg-sign -m 'init' 2>&1
            $null = & git -C $mainRepo worktree add --detach $wtDir HEAD 2>&1
        }
        finally {
            $ErrorActionPreference = $prevEap
        }
        Assert-True ([System.IO.File]::Exists((Join-Path $wtDir '.git'))) 'Worktree has .git as a file'

        # Add excluded dirs/assets + untracked code file + deleted tracked file + mock shared dir
        foreach ($d in @('shared\ps', 'node_modules\pkg', 'dist', '__pycache__', 'sidecars\scanner', 'tests')) {
            [void][System.IO.Directory]::CreateDirectory((Join-Path $wtDir $d))
        }
        [System.IO.File]::WriteAllText((Join-Path $wtDir 'sidecars\scanner\main.mjs'), "const x = 1;`nconst y = 2;`n", $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $wtDir 'tests\Test-ScannerUnit.mjs'), "const t = 1;`n", $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $wtDir 'shared\ps\Ignored.ps1'), "`$s = 1`r`n", $utf8Bom)
        [System.IO.File]::WriteAllText((Join-Path $wtDir 'node_modules\pkg\index.js'), "const nm = 1;`n", $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $wtDir 'dist\bundle.js'), "const d = 1;`n", $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $wtDir 'ignored.js'), "const ig = 1;`n", $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $wtDir 'LICENSE'), "MIT`n", $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $wtDir 'logo.png'), "png", $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $wtDir 'SLoC.md'), "# Old SLoC`n", $utf8NoBom)

        $resWt = & $slocScript -RepoRoot $wtDir -PassThru
        Assert-Equal $resWt.RepoName 'Antigravity-ZWAppsScanner' 'Worktree resolves repo name'
        Assert-Equal $resWt.Overview.Implementation.Files 2 'Implementation counts Register-Plugin.ps1 + sidecars/scanner/main.mjs only'
        Assert-Equal $resWt.Overview.Implementation.SlocWithComments 3 'Implementation SLoC excludes shared, node_modules, dist, gitignored, assets'
        Assert-Equal $resWt.Overview.Tests.Files 1 'Tests counts Test-ScannerUnit.mjs'
        Assert-Equal $resWt.Overview.Documentation.Files 1 'Documentation excludes SLoC.md'
        Assert-Equal $resWt.Overview.Documentation.Lines 2 'Documentation physical lines without trailing-newline off-by-one'
        Assert-Equal $resWt.Overview.Documentation.Words 3 'Documentation word count (Title, Hello, world)'

        # Remove git worktree cleanly before temp cleanup
        $prevEap = $ErrorActionPreference
        try {
            $ErrorActionPreference = 'Continue'
            $null = & git -C $mainRepo worktree remove --force $wtDir 2>&1
        }
        finally {
            $ErrorActionPreference = $prevEap
        }

        # Non-git fallback directory
        $noGitDir = Join-Path $tempRoot 'nogit_fixture'
        foreach ($d in @('shared', 'dist', 'node_modules', '__pycache__', '.pytest_cache', '.ruff_cache', 'sidecars\scanner', 'tests')) {
            [void][System.IO.Directory]::CreateDirectory((Join-Path $noGitDir $d))
        }
        [System.IO.File]::WriteAllText((Join-Path $noGitDir 'plugin.json'), '{"name":"esp-zw-app-scanner"}', $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $noGitDir 'sidecars\scanner\a.mjs'), "const a = 1;`n", $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $noGitDir 'tests\Test-ScannerUnit.mjs'), "const b = 1;`n", $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $noGitDir 'shared\drop.ps1'), "`$d = 1`r`n", $utf8Bom)
        [System.IO.File]::WriteAllText((Join-Path $noGitDir 'dist\drop.js'), "drop();`n", $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $noGitDir '__pycache__\drop.py'), "x = 1`n", $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $noGitDir 'SLoC.md'), "# Existing`n", $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $noGitDir 'NOTES.md'), "alpha beta gamma", $utf8NoBom)

        $resNoGit = & $slocScript -RepoRoot $noGitDir -PassThru
        Assert-Equal $resNoGit.Overview.Implementation.Files 1 'Non-git fallback excludes shared, dist, caches, plugin.json'
        Assert-Equal $resNoGit.Overview.Tests.Files 1 'Non-git fallback finds Tests'
        Assert-Equal $resNoGit.Overview.Documentation.Files 1 'Non-git fallback excludes SLoC.md'
        Assert-Equal $resNoGit.Overview.Documentation.Lines 1 'Single line without trailing newline'
        Assert-Equal $resNoGit.Overview.Documentation.Words 3 'Word count alpha beta gamma'
    }

    Register-TestCase 'Update-RepoSlocDoc: comment-stripping edge cases across PowerShell, JS, C#, Python, CSS, HTML, YAML' {
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        $utf8Bom = New-Object System.Text.UTF8Encoding($true)

        $langDir = Join-Path $tempRoot 'lang_fixture'
        foreach ($d in @('src', 'tests', 'scripts\screenshots')) {
            [void][System.IO.Directory]::CreateDirectory((Join-Path $langDir $d))
        }

        $mapJson = ConvertTo-Json -InputObject @(
            @{ name = 'AllLangs'; implementation = @('src/*'); tests = @('tests/*', 'scripts/screenshots/*') }
        ) -Depth 4
        $mapPath = Join-Path $tempRoot 'lang-map.json'
        [System.IO.File]::WriteAllText($mapPath, $mapJson, $utf8NoBom)

        # PowerShell: <# ... #>, #, '# not comment', @'...'@ here-string
        $psCode = @(
            '<#',
            '.SYNOPSIS',
            '  Block help comment',
            '#>',
            '# Pure line comment',
            '$a = "hello # inside double" # trailing comment',
            '$b = @''',
            '# preserved inside here-string',
            '''@',
            '$c = 42'
        ) -join "`r`n"
        [System.IO.File]::WriteAllText((Join-Path $langDir 'src\sample.ps1'), "$psCode`r`n", $utf8Bom)
        # With comments: 10 non-blank lines; without comments: lines 6, 7, 8, 9, 10 -> 5 lines

        # JS: //, /* */, template ${...} with nested template & obj, regex vs division (punct & keywords & .return)
        $jsCode = @(
            '// header comment',
            '/* multi',
            '   line comment */',
            'const s = `a ${x / 2 /* inline */} // kept ${`nested ${1 /* strip */} // kept2`}`;',
            'const obj = { k: `${ { a: 1 } /* strip */}` };',
            'const div1 = (a + b) / 2; // div after paren',
            'const div2 = obj.return / 2; // .return is prop, not keyword',
            'const re1 = /https?:\/\/[a\/b]+\/*test/; // regex after =',
            'function f(s) { return /foo\/bar/.test(s); } // regex after return',
            'const u = typeof /abc/; // regex after keyword typeof'
        ) -join "`n"
        [System.IO.File]::WriteAllText((Join-Path $langDir 'src\sample.mjs'), "$jsCode`n", $utf8NoBom)
        # With comments: 10 lines; without comments: 7 lines (lines 4..10)

        # C#: //, ///, /* */, @"...", $"...", $@"...", char '\''
        $csCode = @(
            '/// <summary>Doc</summary>',
            '// line comment',
            '/* block',
            '   comment */',
            'var a = "// not comment";',
            'var b = @"verbatim // "" /* still string */";',
            'var c = $@"interp { /* strip */ 1 } // keep";',
            "char q = '\'';"
        ) -join "`n"
        [System.IO.File]::WriteAllText((Join-Path $langDir 'src\Sample.cs'), "$csCode`n", $utf8Bom)
        # With comments: 8 lines; without comments: 4 lines (lines 5..8)

        # Python: # comments, #, '''...''', """...""", r'...', f"..."
        $pyCode = @(
            '# top comment',
            'a = "string # not comment" # trailing comment',
            "b = r'raw\\#keep'",
            'c = """',
            '# inside triple-quoted string',
            '"""',
            'd = f"val={1 + 2} # keep" # strip'
        ) -join "`n"
        [System.IO.File]::WriteAllText((Join-Path $langDir 'src\sample.py'), "$pyCode`n", $utf8NoBom)
        # With comments: 7 lines; without comments: 6 lines

        # CSS: /* ... */, strings, url(http://...)
        $cssCode = @(
            '/* header */',
            '.box {',
            '  /* inner comment',
            '     continued */',
            '  background: url("http://example.com/a/*b*/");',
            '  color: red; /* inline */',
            '}'
        ) -join "`n"
        [System.IO.File]::WriteAllText((Join-Path $langDir 'src\sample.css'), "$cssCode`n", $utf8NoBom)
        # With comments: 7 lines; without comments: 4 lines (lines 2, 5, 6, 7)

        # HTML: <!-- ... -->, attribute with <!-- inside quotes
        $htmlCode = @(
            '<!-- top comment -->',
            '<div title="<!-- keep in attr -->">',
            '  <!-- multi',
            '       comment -->',
            '  <span>Hello</span>',
            '</div>'
        ) -join "`n"
        [System.IO.File]::WriteAllText((Join-Path $langDir 'src\sample.html'), "$htmlCode`n", $utf8NoBom)
        # With comments: 6 lines; without comments: 3 lines (lines 2, 5, 6)

        # YAML: # comments, quotes, URL#anchor, run: | block scalar + trailing header comment
        $yamlCode = @(
            '# top yaml comment',
            'name: CI # inline comment',
            'url: https://example.com#anchor',
            'quoted: "val # keep" # strip',
            'steps:',
            '  - name: Script',
            '    run: | # header comment',
            '      # preserved bash comment inside block scalar',
            '',
            '      echo "ok"',
            '  # comment outside block scalar after indent drops',
            '  - name: Done'
        ) -join "`n"
        [System.IO.File]::WriteAllText((Join-Path $langDir 'src\ci.yml'), "$yamlCode`n", $utf8NoBom)
        # With comments: 11 non-blank lines; without comments: 9 lines (lines 2,3,4,5,6,7,8,10,12)

        # Screenshot script should classify under Tests
        [System.IO.File]::WriteAllText((Join-Path $langDir 'scripts\screenshots\capture-screenshots.mjs'), "// test`nconst shot = 1;`n", $utf8NoBom)

        $resLang = & $slocScript -RepoRoot $langDir -RepoName 'LangFixture' -FeatureMapPath $mapPath -PassThru
        $byPath = @{}
        foreach ($fm in $resLang.Files) {
            $byPath[$fm.RelativePath] = $fm
        }

        Assert-Equal $byPath['src/sample.ps1'].SlocWithComments 10 'PS with comments'
        Assert-Equal $byPath['src/sample.ps1'].SlocWithoutComments 5 'PS without comments'

        Assert-Equal $byPath['src/sample.mjs'].SlocWithComments 10 'JS with comments'
        Assert-Equal $byPath['src/sample.mjs'].SlocWithoutComments 7 'JS without comments (templates, regex vs div, keywords, .return)'

        Assert-Equal $byPath['src/Sample.cs'].SlocWithComments 8 'C# with comments'
        Assert-Equal $byPath['src/Sample.cs'].SlocWithoutComments 4 'C# without comments'

        Assert-Equal $byPath['src/sample.py'].SlocWithComments 7 'Python with comments (primary path)'
        Assert-Equal $byPath['src/sample.py'].SlocWithoutComments 6 'Python without comments (primary path)'

        Assert-Equal $byPath['src/sample.css'].SlocWithComments 7 'CSS with comments'
        Assert-Equal $byPath['src/sample.css'].SlocWithoutComments 4 'CSS without comments'

        Assert-Equal $byPath['src/sample.html'].SlocWithComments 6 'HTML with comments'
        Assert-Equal $byPath['src/sample.html'].SlocWithoutComments 3 'HTML without comments'

        Assert-Equal $byPath['src/ci.yml'].SlocWithComments 11 'YAML with comments'
        Assert-Equal $byPath['src/ci.yml'].SlocWithoutComments 9 'YAML without comments (block scalar # preserved)'

        Assert-Equal $byPath['scripts/screenshots/capture-screenshots.mjs'].Category 'Tests' 'capture-screenshots.mjs classified as Tests'
        Assert-Equal $byPath['scripts/screenshots/capture-screenshots.mjs'].SlocWithComments 2 'Screenshot script with comments'
        Assert-Equal $byPath['scripts/screenshots/capture-screenshots.mjs'].SlocWithoutComments 1 'Screenshot script without comments'

        # Also exercise Python state-machine fallback explicitly by hiding Python discovery in isolated runspace
        $emptyDir = Join-Path $tempRoot 'empty_py_hide'
        [void][System.IO.Directory]::CreateDirectory($emptyDir)
        $fbOutPath = Join-Path $tempRoot 'lang-fallback-sloc.md'
        $fbRes = Invoke-IsolatedPsScript -ScriptPath $slocScript -NamedParams @{
            RepoRoot       = $langDir
            RepoName       = 'LangFixture'
            FeatureMapPath = $mapPath
            OutputPath     = $fbOutPath
            PassThru       = $true
        } -EnvOverrides @{
            SERIAL_MONITOR_PYTHON = $null
            USERPROFILE           = $emptyDir
            APPDATA               = $emptyDir
            PATH                  = $emptyDir
        }
        Assert-Equal $fbRes.ExitCode 0 ("Python fallback run failed: $($fbRes.Errors -join '; ')")
        $fbObj = $fbRes.Output | Select-Object -First 1
        $fbPy = $fbObj.Files | Where-Object { $_.RelativePath -eq 'src/sample.py' } | Select-Object -First 1
        Assert-Equal $fbPy.SlocWithComments 7 'Python fallback with comments'
        Assert-Equal $fbPy.SlocWithoutComments 6 'Python fallback without comments'
    }

    Register-TestCase 'Update-RepoSlocDoc: -Check drift detection, coverage invariants, and Invoke-RepoEncodingAndDocsCheck hygiene' {
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        $utf8Bom = New-Object System.Text.UTF8Encoding($true)

        $covDir = Join-Path $tempRoot 'cov_fixture'
        foreach ($d in @('src', 'tests', 'docs')) {
            [void][System.IO.Directory]::CreateDirectory((Join-Path $covDir $d))
        }
        [System.IO.File]::WriteAllText((Join-Path $covDir 'src\a.ps1'), "`$a = 1`r`n", $utf8Bom)
        [System.IO.File]::WriteAllText((Join-Path $covDir 'src\b.ps1'), "`$b = 2`r`n", $utf8Bom)
        [System.IO.File]::WriteAllText((Join-Path $covDir 'tests\Test-A.ps1'), "`$t = 1`r`n", $utf8Bom)
        [System.IO.File]::WriteAllText((Join-Path $covDir 'docs\GUIDE.md'), "# Guide`nSome documentation text.`n", $utf8NoBom)

        # Unmapped file fails closed
        $unmappedMap = Join-Path $tempRoot 'unmapped-map.json'
        [System.IO.File]::WriteAllText($unmappedMap, (ConvertTo-Json -InputObject @(
            @{ name = 'OnlyA'; implementation = @('src/a.ps1'); tests = @('tests/Test-A.ps1') }
        ) -Depth 4), $utf8NoBom)
        Assert-Throws { & $slocScript -RepoRoot $covDir -RepoName 'CovRepo' -FeatureMapPath $unmappedMap } 'Unmapped' 'Must fail closed on unmapped code file'

        # Overlapping feature map fails closed
        $overlapMap = Join-Path $tempRoot 'overlap-map.json'
        [System.IO.File]::WriteAllText($overlapMap, (@(
            @{ name = 'Feat1'; implementation = @('src/*.ps1'); tests = @('tests/*.ps1') },
            @{ name = 'Feat2'; implementation = @('src/b.ps1'); tests = @() }
        ) | ConvertTo-Json -Depth 4), $utf8NoBom)
        Assert-Throws { & $slocScript -RepoRoot $covDir -RepoName 'CovRepo' -FeatureMapPath $overlapMap } 'Overlapping' 'Must fail closed on overlapping feature mapping'

        # Valid 100%-disjoint map
        $validMap = Join-Path $tempRoot 'valid-map.json'
        [System.IO.File]::WriteAllText($validMap, (@(
            @{ name = 'FeatA'; implementation = @('src/a.ps1'); tests = @('tests/Test-A.ps1') },
            @{ name = 'FeatB'; implementation = @('src/b.ps1'); tests = @() }
        ) | ConvertTo-Json -Depth 4), $utf8NoBom)

        $slocOut = Join-Path $covDir 'SLoC.md'
        $gen = & $slocScript -RepoRoot $covDir -RepoName 'CovRepo' -FeatureMapPath $validMap -PassThru
        Assert-True ([System.IO.File]::Exists($slocOut)) 'SLoC.md created'

        # UTF-8 without BOM and LF line endings
        $slocBytes = [System.IO.File]::ReadAllBytes($slocOut)
        Assert-True (-not ($slocBytes.Length -ge 3 -and $slocBytes[0] -eq 0xEF -and $slocBytes[1] -eq 0xBB -and $slocBytes[2] -eq 0xBF)) 'SLoC.md must have no UTF-8 BOM'
        $slocText = $utf8NoBom.GetString($slocBytes)
        Assert-True (-not $slocText.Contains("`r")) 'SLoC.md must use LF line endings'

        # Coverage sum invariant
        $sumImpl = ($gen.Features | Measure-Object -Property ImplementationSlocWithComments -Sum).Sum
        $sumTests = ($gen.Features | Measure-Object -Property TestsSlocWithComments -Sum).Sum
        Assert-Equal ([int]$sumImpl) ([int]$gen.Overview.Implementation.SlocWithComments) 'Feature impl SLoC sum equals Overview'
        Assert-Equal ([int]$sumTests) ([int]$gen.Overview.Tests.SlocWithComments) 'Feature tests SLoC sum equals Overview'

        # -Check passes when unchanged
        $chkPass = Invoke-IsolatedPsScript -ScriptPath $slocScript -NamedParams @{
            RepoRoot       = $covDir
            RepoName       = 'CovRepo'
            FeatureMapPath = $validMap
            Check          = $true
        }
        Assert-Equal $chkPass.ExitCode 0 '-Check exits 0 when SLoC.md is up to date'

        # -Check fails on content drift
        [System.IO.File]::WriteAllText($slocOut, "$slocText`n<!-- drifted -->`n", $utf8NoBom)
        $chkDrift = Invoke-IsolatedPsScript -ScriptPath $slocScript -NamedParams @{
            RepoRoot       = $covDir
            RepoName       = 'CovRepo'
            FeatureMapPath = $validMap
            Check          = $true
        }
        Assert-True ($chkDrift.ExitCode -ne 0) '-Check exits non-zero when SLoC.md drifts'

        # -Check fails on BOM drift
        [System.IO.File]::WriteAllText($slocOut, $slocText, $utf8Bom)
        $chkBomDrift = Invoke-IsolatedPsScript -ScriptPath $slocScript -NamedParams @{
            RepoRoot       = $covDir
            RepoName       = 'CovRepo'
            FeatureMapPath = $validMap
            Check          = $true
        }
        Assert-True ($chkBomDrift.ExitCode -ne 0) '-Check exits non-zero when SLoC.md acquires UTF-8 BOM'

        # Regenerate real Antigravity-PluginCommon SLoC.md to a temp path & validate via Invoke-RepoEncodingAndDocsCheck.ps1
        $realSlocDir = Join-Path $tempRoot 'real_sloc_docs_check'
        [void][System.IO.Directory]::CreateDirectory($realSlocDir)
        $realSlocPath = Join-Path $realSlocDir 'SLoC.md'
        $realRes = & $slocScript -RepoRoot $repoRoot -OutputPath $realSlocPath -PassThru
        Assert-Equal $realRes.RepoName 'Antigravity-PluginCommon' 'Real repo resolves to Antigravity-PluginCommon'
        Assert-True ($realRes.Overview.Implementation.Files -gt 0) 'Real repo has Implementation files'
        Assert-True ($realRes.Overview.Tests.Files -gt 0) 'Real repo has Tests files'
        Assert-True ($realRes.Overview.Documentation.Files -gt 0) 'Real repo has Documentation files'
        $realSumImpl = ($realRes.Features | Measure-Object -Property ImplementationSlocWithComments -Sum).Sum
        $realSumTests = ($realRes.Features | Measure-Object -Property TestsSlocWithComments -Sum).Sum
        Assert-Equal ([int]$realSumImpl) ([int]$realRes.Overview.Implementation.SlocWithComments) 'Real repo impl feature sum matches overview'
        Assert-Equal ([int]$realSumTests) ([int]$realRes.Overview.Tests.SlocWithComments) 'Real repo tests feature sum matches overview'

        $encRes = Invoke-IsolatedPsScript -ScriptPath $encodingCheckScript -NamedParams @{
            RepoRoot        = $realSlocDir
            SkipNodeCheck   = $true
            SkipPythonCheck = $true
            Quiet           = $true
        }
        Assert-Equal $encRes.ExitCode 0 ("Generated SLoC.md must pass Invoke-RepoEncodingAndDocsCheck (BOM + inline code-span density <= 15/100): $($encRes.Errors -join '; ')")
    }

    Invoke-RegisteredTestCases -Salt 'Test-PluginCommonSloc'
}
finally {
    if ([System.IO.Directory]::Exists($tempRoot)) {
        Remove-DirectoryReparseSafe -Path $tempRoot
    }
}

Complete-TestSuite -SuiteName 'Test-PluginCommonSloc'
