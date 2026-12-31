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
        [Parameter(Mandatory = $false)][hashtable]$EnvOverrides = @{},
        [Parameter(Mandatory = $false)][int]$InitialLastExitCode = 0
    )

    $ps = [System.Management.Automation.PowerShell]::Create()
    try {
        $null = $ps.AddScript({
            param($TargetPath, $ParamsToPass, $EnvToSet, $SeedExitCode)
            $saved = @{}
            foreach ($k in $EnvToSet.Keys) {
                $saved[$k] = [System.Environment]::GetEnvironmentVariable($k, 'Process')
                [System.Environment]::SetEnvironmentVariable($k, $EnvToSet[$k], 'Process')
            }
            try {
                $global:LASTEXITCODE = $SeedExitCode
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
        }).AddArgument($ScriptPath).AddArgument($NamedParams).AddArgument($EnvOverrides).AddArgument($InitialLastExitCode)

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
    Register-TestCase 'Update-RepoSlocDoc: sloc.config.json discovery, repoName resolution, and fail-closed guards' {
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        $utf8Bom = New-Object System.Text.UTF8Encoding($true)

        # 1. Auto-discovered root sloc.config.json with repoName even in unrelated leaf folder
        $autoCfgDir = Join-Path $tempRoot 'unrelated-leaf-config-01'
        foreach ($d in @('src', 'tests')) {
            [void][System.IO.Directory]::CreateDirectory((Join-Path $autoCfgDir $d))
        }
        $autoCfgJson = ConvertTo-Json -InputObject @{
            repoName = 'Antigravity-SampleAuto'
            features = @(
                @{ name = 'Core'; implementation = @('src/*.ps1'); tests = @('tests/*.ps1') }
            )
        } -Depth 5
        [System.IO.File]::WriteAllText((Join-Path $autoCfgDir 'sloc.config.json'), $autoCfgJson, $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $autoCfgDir 'src\core.ps1'), "`$x = 1`r`n", $utf8Bom)
        [System.IO.File]::WriteAllText((Join-Path $autoCfgDir 'tests\Test-Core.ps1'), "`$z = 3`r`n", $utf8Bom)

        $resAuto = & $slocScript -RepoRoot $autoCfgDir -OutputPath (Join-Path $tempRoot 'auto-sloc.md') -PassThru
        Assert-Equal $resAuto.RepoName 'Antigravity-SampleAuto' 'Auto-discovered sloc.config.json resolves repoName regardless of leaf name'
        Assert-True ($resAuto.Markdown.StartsWith('# Codebase SLoC Summary (Antigravity-SampleAuto)')) 'Title uses resolved RepoName'

        # 2. Missing sloc.config.json fails closed
        $noCfgDir = Join-Path $tempRoot 'missing-cfg-dir'
        [void][System.IO.Directory]::CreateDirectory($noCfgDir)
        Assert-Throws { & $slocScript -RepoRoot $noCfgDir -PassThru } 'SLoC config file not found' 'Missing sloc.config.json must fail closed'

        # 3. plugin.json repository (https, ssh :, object .url, non-string guard), id, and name fallbacks
        $minimalCfgJson = ConvertTo-Json -InputObject @{
            features = @(
                @{ name = 'Plugin'; implementation = @('Register-Plugin.ps1'); tests = @() }
            )
        } -Depth 5
        $minimalCfgPath = Join-Path $tempRoot 'minimal-sloc.config.json'
        [System.IO.File]::WriteAllText($minimalCfgPath, $minimalCfgJson, $utf8NoBom)

        $pluginCases = @(
            @{ Label = 'https_repo'; Json = '{"id":"ignored-id","repository":"https://github.com/Adam5Wu/Antigravity-SamplePlugin.git/"}'; Expected = 'Antigravity-SamplePlugin' },
            @{ Label = 'ssh_colon_repo'; Json = '{"id":"ignored-id","repository":"git@github.com:Adam5Wu/Antigravity-SshPlugin.git"}'; Expected = 'Antigravity-SshPlugin' },
            @{ Label = 'obj_url_repo'; Json = '{"id":"ignored-id","repository":{"type":"git","url":"https://github.com/Adam5Wu/Antigravity-ObjPlugin.git"}}'; Expected = 'Antigravity-ObjPlugin' },
            @{ Label = 'non_string_repo_guard'; Json = '{"id":"sample-plugin","repository":12345}'; Expected = 'sample-plugin' },
            @{ Label = 'obj_without_url_guard'; Json = '{"name":"sample-plugin-name","repository":{"type":"git"}}'; Expected = 'sample-plugin-name' }
        )
        foreach ($pc in $pluginCases) {
            $pDir = Join-Path $tempRoot ("leaf-plugin-$($pc.Label)")
            [void][System.IO.Directory]::CreateDirectory($pDir)
            [System.IO.File]::WriteAllText((Join-Path $pDir 'plugin.json'), $pc.Json, $utf8NoBom)
            [System.IO.File]::WriteAllText((Join-Path $pDir 'Register-Plugin.ps1'), "`$a = 1`r`n", $utf8Bom)
            $resPlugin = & $slocScript -RepoRoot $pDir -ConfigPath $minimalCfgPath -OutputPath (Join-Path $tempRoot "$($pc.Label)-sloc.md") -PassThru
            Assert-Equal $resPlugin.RepoName $pc.Expected "plugin.json case '$($pc.Label)' resolves to '$($pc.Expected)'"
        }

        # 4. git remote.origin.url resolution in a leaf folder named something else
        $gitRemoteDir = Join-Path $tempRoot 'leaf-remote-xyz'
        [void][System.IO.Directory]::CreateDirectory($gitRemoteDir)
        $prevEap = $ErrorActionPreference
        try {
            $ErrorActionPreference = 'Continue'
            $null = & git init $gitRemoteDir 2>&1
            $null = & git -C $gitRemoteDir remote add origin 'https://github.com/Adam5Wu/Antigravity-SamplePlugin.git' 2>&1
        }
        finally {
            $ErrorActionPreference = $prevEap
        }
        [System.IO.File]::WriteAllText((Join-Path $gitRemoteDir 'Register-Plugin.ps1'), "`$r = 1`r`n", $utf8Bom)
        $resRemote = & $slocScript -RepoRoot $gitRemoteDir -ConfigPath $minimalCfgPath -OutputPath (Join-Path $tempRoot 'remote-sloc.md') -PassThru
        Assert-Equal $resRemote.RepoName 'Antigravity-SamplePlugin' 'git remote.origin.url stem resolves repo name'

        # 5. Explicit -RepoName overrides config, plugin.json, and remote detection
        $resOverride = & $slocScript -RepoRoot $autoCfgDir -RepoName 'Antigravity-ExplicitOverride' -OutputPath (Join-Path $tempRoot 'override-sloc.md') -PassThru
        Assert-Equal $resOverride.RepoName 'Antigravity-ExplicitOverride' 'Explicit -RepoName overrides config and remote detection'

        # 6. Unidentifiable dir fails closed without falling back to folder leaf name
        $unknownDir = Join-Path $tempRoot 'Antigravity-PluginCommon'
        [void][System.IO.Directory]::CreateDirectory($unknownDir)
        Assert-Throws { & $slocScript -RepoRoot $unknownDir -ConfigPath $minimalCfgPath -PassThru } 'Unable to resolve repository identity' 'Must not fall back to Split-Path -Leaf'
    }

    Register-TestCase 'Update-RepoSlocDoc: git worktree .git-file discovery, exclusions, and non-git fallback' {
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        $utf8Bom = New-Object System.Text.UTF8Encoding($true)

        $sampleSlocCfg = ConvertTo-Json -InputObject @{
            features = @(
                @{
                    name           = 'Sample Plugin'
                    implementation = @('Register-Plugin.ps1', 'sidecars/sample/*.mjs')
                    tests          = @('tests/*.mjs')
                }
            )
        } -Depth 5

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
            [System.IO.File]::WriteAllText((Join-Path $mainRepo 'plugin.json'), '{"id":"sample-plugin","repository":"https://github.com/Adam5Wu/Antigravity-SamplePlugin.git"}', $utf8NoBom)
            [System.IO.File]::WriteAllText((Join-Path $mainRepo 'sloc.config.json'), $sampleSlocCfg, $utf8NoBom)
            [System.IO.File]::WriteAllText((Join-Path $mainRepo 'Register-Plugin.ps1'), "`$a = 1`r`n", $utf8Bom)
            [System.IO.File]::WriteAllText((Join-Path $mainRepo 'README.md'), "# Title`nHello world`n", $utf8NoBom)
            [System.IO.File]::WriteAllText((Join-Path $mainRepo '.gitignore'), "ignored.js`n", $utf8NoBom)
            $null = & git -C $mainRepo add plugin.json sloc.config.json Register-Plugin.ps1 README.md .gitignore 2>&1
            $null = & git -C $mainRepo commit --no-gpg-sign -m 'init' 2>&1
            $null = & git -C $mainRepo worktree add --detach $wtDir HEAD 2>&1
        }
        finally {
            $ErrorActionPreference = $prevEap
        }
        Assert-True ([System.IO.File]::Exists((Join-Path $wtDir '.git'))) 'Worktree has .git as a file'

        # Add excluded dirs/assets + untracked code file + deleted tracked file + mock shared dir
        foreach ($d in @('shared\ps', 'node_modules\pkg', 'dist', '__pycache__', 'sidecars\sample', 'tests')) {
            [void][System.IO.Directory]::CreateDirectory((Join-Path $wtDir $d))
        }
        [System.IO.File]::WriteAllText((Join-Path $wtDir 'sidecars\sample\main.mjs'), "const x = 1;`nconst y = 2;`n", $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $wtDir 'tests\Test-SampleUnit.mjs'), "const t = 1;`n", $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $wtDir 'shared\ps\Ignored.ps1'), "`$s = 1`r`n", $utf8Bom)
        [System.IO.File]::WriteAllText((Join-Path $wtDir 'node_modules\pkg\index.js'), "const nm = 1;`n", $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $wtDir 'dist\bundle.js'), "const d = 1;`n", $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $wtDir 'ignored.js'), "const ig = 1;`n", $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $wtDir 'LICENSE'), "MIT`n", $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $wtDir 'logo.png'), "png", $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $wtDir 'SLoC.md'), "# Old SLoC`n", $utf8NoBom)

        $resWt = & $slocScript -RepoRoot $wtDir -PassThru
        Assert-Equal $resWt.RepoName 'Antigravity-SamplePlugin' 'Worktree resolves repo name'
        Assert-Equal $resWt.Overview.Implementation.Files 2 'Implementation counts Register-Plugin.ps1 + sidecars/sample/main.mjs only'
        Assert-Equal $resWt.Overview.Implementation.SlocWithComments 3 'Implementation SLoC excludes shared, node_modules, dist, gitignored, assets'
        Assert-Equal $resWt.Overview.Tests.Files 1 'Tests counts Test-SampleUnit.mjs'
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
        foreach ($d in @('shared', 'dist', 'node_modules', '__pycache__', '.pytest_cache', '.ruff_cache', 'sidecars\sample', 'tests')) {
            [void][System.IO.Directory]::CreateDirectory((Join-Path $noGitDir $d))
        }
        [System.IO.File]::WriteAllText((Join-Path $noGitDir 'plugin.json'), '{"id":"sample-plugin","repository":"https://github.com/Adam5Wu/Antigravity-SamplePlugin.git"}', $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $noGitDir 'sloc.config.json'), $sampleSlocCfg, $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $noGitDir 'sidecars\sample\a.mjs'), "const a = 1;`n", $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $noGitDir 'tests\Test-SampleUnit.mjs'), "const b = 1;`n", $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $noGitDir 'shared\drop.ps1'), "`$d = 1`r`n", $utf8Bom)
        [System.IO.File]::WriteAllText((Join-Path $noGitDir 'dist\drop.js'), "drop();`n", $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $noGitDir '__pycache__\drop.py'), "x = 1`n", $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $noGitDir 'SLoC.md'), "# Existing`n", $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $noGitDir 'NOTES.md'), "alpha beta gamma", $utf8NoBom)

        $resNoGit = & $slocScript -RepoRoot $noGitDir -PassThru
        Assert-Equal $resNoGit.RepoName 'Antigravity-SamplePlugin' 'Non-git fallback resolves repo name'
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

        $mapJson = ConvertTo-Json -InputObject @{
            repoName     = 'LangFixture'
            testPatterns = @('tests/*', 'scripts/screenshots/*')
            features     = @(
                @{ name = 'AllLangs'; implementation = @('src/*'); tests = @('tests/*', 'scripts/screenshots/*') }
            )
        } -Depth 5
        $mapPath = Join-Path $tempRoot 'lang-sloc.config.json'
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

        $resLang = & $slocScript -RepoRoot $langDir -RepoName 'LangFixture' -ConfigPath $mapPath -PassThru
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
            RepoRoot   = $langDir
            RepoName   = 'LangFixture'
            ConfigPath = $mapPath
            OutputPath = $fbOutPath
            PassThru   = $true
        } -EnvOverrides @{
            AGY_PYTHON_PATH = $null
            USERPROFILE     = $emptyDir
            APPDATA         = $emptyDir
            PATH            = $emptyDir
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
        $unmappedMap = Join-Path $tempRoot 'unmapped-sloc.config.json'
        [System.IO.File]::WriteAllText($unmappedMap, (ConvertTo-Json -InputObject @{
            repoName = 'CovRepo'
            features = @(
                @{ name = 'OnlyA'; implementation = @('src/a.ps1'); tests = @('tests/Test-A.ps1') }
            )
        } -Depth 5), $utf8NoBom)
        Assert-Throws { & $slocScript -RepoRoot $covDir -ConfigPath $unmappedMap } 'Unmapped' 'Must fail closed on unmapped code file'

        # Overlapping feature map fails closed
        $overlapMap = Join-Path $tempRoot 'overlap-sloc.config.json'
        [System.IO.File]::WriteAllText($overlapMap, (ConvertTo-Json -InputObject @{
            repoName = 'CovRepo'
            features = @(
                @{ name = 'Feat1'; implementation = @('src/*.ps1'); tests = @('tests/*.ps1') },
                @{ name = 'Feat2'; implementation = @('src/b.ps1'); tests = @() }
            )
        } -Depth 5), $utf8NoBom)
        Assert-Throws { & $slocScript -RepoRoot $covDir -ConfigPath $overlapMap } 'Overlapping' 'Must fail closed on overlapping feature mapping'

        # Valid 100%-disjoint map
        $validMap = Join-Path $tempRoot 'valid-sloc.config.json'
        [System.IO.File]::WriteAllText($validMap, (ConvertTo-Json -InputObject @{
            repoName = 'CovRepo'
            features = @(
                @{ name = 'FeatA'; implementation = @('src/a.ps1'); tests = @('tests/Test-A.ps1') },
                @{ name = 'FeatB'; implementation = @('src/b.ps1'); tests = @() }
            )
        } -Depth 5), $utf8NoBom)

        $slocOut = Join-Path $covDir 'SLoC.md'
        $gen = & $slocScript -RepoRoot $covDir -ConfigPath $validMap -PassThru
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

        # -Check passes when unchanged and resets pre-seeded non-zero $LASTEXITCODE to 0
        $chkPass = Invoke-IsolatedPsScript -ScriptPath $slocScript -NamedParams @{
            RepoRoot   = $covDir
            ConfigPath = $validMap
            Check      = $true
        } -InitialLastExitCode 7
        Assert-Equal $chkPass.ExitCode 0 '-Check exits 0 and resets pre-seeded non-zero LASTEXITCODE when SLoC.md is up to date'

        # -Check fails on content drift
        [System.IO.File]::WriteAllText($slocOut, "$slocText`n<!-- drifted -->`n", $utf8NoBom)
        $chkDrift = Invoke-IsolatedPsScript -ScriptPath $slocScript -NamedParams @{
            RepoRoot   = $covDir
            ConfigPath = $validMap
            Check      = $true
        }
        Assert-True ($chkDrift.ExitCode -ne 0) '-Check exits non-zero when SLoC.md drifts'

        # -Check fails on BOM drift
        [System.IO.File]::WriteAllText($slocOut, $slocText, $utf8Bom)
        $chkBomDrift = Invoke-IsolatedPsScript -ScriptPath $slocScript -NamedParams @{
            RepoRoot   = $covDir
            ConfigPath = $validMap
            Check      = $true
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

    Register-TestCase 'Update-RepoSlocDoc: excludePaths prefix normalization, IncludeShared, testPatterns modes & misfile guards' {
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        $utf8Bom = New-Object System.Text.UTF8Encoding($true)

        $optDir = Join-Path $tempRoot 'opt_fixture'
        foreach ($d in @('src', 'docs', 'docs2', 'shared', 'tests')) {
            [void][System.IO.Directory]::CreateDirectory((Join-Path $optDir $d))
        }
        [System.IO.File]::WriteAllText((Join-Path $optDir 'src\keep.ps1'), "`$k = 1`r`n", $utf8Bom)
        [System.IO.File]::WriteAllText((Join-Path $optDir 'src\skip.ps1'), "`$s = 1`r`n", $utf8Bom)
        [System.IO.File]::WriteAllText((Join-Path $optDir 'src\skip_other.ps1'), "`$so = 1`r`n", $utf8Bom)
        [System.IO.File]::WriteAllText((Join-Path $optDir 'docs\drop.ps1'), "`$dd = 1`r`n", $utf8Bom)
        [System.IO.File]::WriteAllText((Join-Path $optDir 'docs\GUIDE.md'), "# Drop doc`n", $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $optDir 'docs2\keep.ps1'), "`$k2 = 1`r`n", $utf8Bom)
        [System.IO.File]::WriteAllText((Join-Path $optDir 'docs2\KEEP.md'), "# Keep doc`n", $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $optDir 'shared\helper.ps1'), "`$sh = 1`r`n", $utf8Bom)
        [System.IO.File]::WriteAllText((Join-Path $optDir 'tests\Test-Opt.ps1'), "`$t = 1`r`n", $utf8Bom)

        # 1. Bare excludePaths ('docs/', 'src/skip.ps1') + CLI -ExcludePaths ('docs2/keep.ps1') without prefix collision
        $exclCfgPath = Join-Path $tempRoot 'excl-sloc.config.json'
        [System.IO.File]::WriteAllText($exclCfgPath, (ConvertTo-Json -InputObject @{
            repoName      = 'OptRepo'
            includeShared = $false
            excludePaths  = @('docs/', 'src/skip.ps1')
            features      = @(
                @{ name = 'Main'; implementation = @('src/*.ps1', 'docs2/*.ps1'); tests = @('tests/*.ps1') }
            )
        } -Depth 5), $utf8NoBom)

        $resExcl = & $slocScript -RepoRoot $optDir -ConfigPath $exclCfgPath -ExcludePaths @('docs2/keep.ps1') -OutputPath (Join-Path $tempRoot 'excl-sloc.md') -PassThru
        $exclRelPaths = @($resExcl.Files | ForEach-Object { $_.RelativePath })
        Assert-True ($exclRelPaths -contains 'src/keep.ps1') 'src/keep.ps1 included'
        Assert-True ($exclRelPaths -contains 'src/skip_other.ps1') 'Bare excludePath src/skip.ps1 does not match src/skip_other.ps1'
        Assert-True (-not ($exclRelPaths -contains 'src/skip.ps1')) 'Bare excludePath src/skip.ps1 excluded'
        Assert-True (-not ($exclRelPaths -contains 'docs/drop.ps1')) 'Bare dir excludePath docs/ excludes docs/drop.ps1'
        Assert-True (-not ($exclRelPaths -contains 'docs/GUIDE.md')) 'Bare dir excludePath docs/ excludes docs/GUIDE.md'
        Assert-True (-not ($exclRelPaths -contains 'docs2/keep.ps1')) 'CLI -ExcludePaths adds docs2/keep.ps1 exclusion'
        Assert-True ($exclRelPaths -contains 'docs2/KEEP.md') 'Bare dir excludePath docs/ does not prefix-collide with docs2/KEEP.md'
        Assert-True (-not ($exclRelPaths -contains 'shared/helper.ps1')) 'shared/helper.ps1 excluded when includeShared is false'

        # 2. -IncludeShared switch overrides config includeShared: false
        $incSharedCfgPath = Join-Path $tempRoot 'incshared-sloc.config.json'
        [System.IO.File]::WriteAllText($incSharedCfgPath, (ConvertTo-Json -InputObject @{
            repoName      = 'OptRepo'
            includeShared = $false
            excludePaths  = @('docs', 'src/skip.ps1')
            features      = @(
                @{ name = 'Main'; implementation = @('src/*.ps1', 'docs2/*.ps1', 'shared/*.ps1'); tests = @('tests/*.ps1') }
            )
        } -Depth 5), $utf8NoBom)
        $resShared = & $slocScript -RepoRoot $optDir -ConfigPath $incSharedCfgPath -IncludeShared -OutputPath (Join-Path $tempRoot 'incshared-sloc.md') -PassThru
        $sharedRelPaths = @($resShared.Files | ForEach-Object { $_.RelativePath })
        Assert-True ($sharedRelPaths -contains 'shared/helper.ps1') '-IncludeShared overrides config includeShared=false'
        Assert-True ($sharedRelPaths -contains 'docs2/keep.ps1') 'Bare excludePath docs does not prefix-collide with docs2/keep.ps1'

        # 3. Explicit "testPatterns": [] preserves zero test patterns (tests/*.ps1 classified as Implementation)
        $emptyTpCfgPath = Join-Path $tempRoot 'emptytp-sloc.config.json'
        [System.IO.File]::WriteAllText($emptyTpCfgPath, '{"repoName":"OptRepo","excludePaths":["docs"],"testPatterns":[],"features":[{"name":"AllImpl","implementation":["src/*.ps1","docs2/*.ps1","tests/*.ps1"],"tests":[]}]}', $utf8NoBom)
        $resEmptyTp = & $slocScript -RepoRoot $optDir -ConfigPath $emptyTpCfgPath -OutputPath (Join-Path $tempRoot 'emptytp-sloc.md') -PassThru
        Assert-Equal $resEmptyTp.Overview.Tests.Files 0 'Explicit testPatterns: [] yields zero test files'
        $testFileMetric = $resEmptyTp.Files | Where-Object { $_.RelativePath -eq 'tests/Test-Opt.ps1' } | Select-Object -First 1
        Assert-Equal $testFileMetric.Category 'Implementation' 'tests/Test-Opt.ps1 classified as Implementation when testPatterns is []'

        # 4. Null testPatterns in JSON falls back to default ['tests/**'], while CLI -TestPatterns @() overrides it
        $nullTpCfgPath = Join-Path $tempRoot 'nulltp-sloc.config.json'
        [System.IO.File]::WriteAllText($nullTpCfgPath, '{"repoName":"OptRepo","excludePaths":["docs"],"testPatterns":null,"features":[{"name":"DefaultTest","implementation":["src/*.ps1","docs2/*.ps1"],"tests":["tests/*.ps1"]}]}', $utf8NoBom)
        $resNullTp = & $slocScript -RepoRoot $optDir -ConfigPath $nullTpCfgPath -OutputPath (Join-Path $tempRoot 'nulltp-sloc.md') -PassThru
        Assert-Equal $resNullTp.Overview.Tests.Files 1 'Null testPatterns in JSON defaults to tests/**'

        $cliOverrideCfgPath = Join-Path $tempRoot 'clitp-sloc.config.json'
        [System.IO.File]::WriteAllText($cliOverrideCfgPath, '{"repoName":"OptRepo","excludePaths":["docs"],"testPatterns":["tests/**"],"features":[{"name":"AllImpl","implementation":["src/*.ps1","docs2/*.ps1","tests/*.ps1"],"tests":[]}]}', $utf8NoBom)
        $resCliTp = & $slocScript -RepoRoot $optDir -ConfigPath $cliOverrideCfgPath -TestPatterns @() -OutputPath (Join-Path $tempRoot 'clitp-sloc.md') -PassThru
        Assert-Equal $resCliTp.Overview.Tests.Files 0 'CLI -TestPatterns @() overrides config testPatterns'

        # 5. Misfiled guard: test file placed only in implementation fails closed as Unmapped Tests file; impl file placed only in tests fails closed as Unmapped Implementation file
        $misfileTestCfgPath = Join-Path $tempRoot 'misfile-test-sloc.config.json'
        [System.IO.File]::WriteAllText($misfileTestCfgPath, '{"repoName":"OptRepo","excludePaths":["docs"],"testPatterns":["tests/**"],"features":[{"name":"Misfiled","implementation":["src/*.ps1","docs2/*.ps1","tests/*.ps1"],"tests":[]}]}', $utf8NoBom)
        Assert-Throws { & $slocScript -RepoRoot $optDir -ConfigPath $misfileTestCfgPath -PassThru } 'Unmapped Tests file' 'File matching testPatterns in implementation-only glob must fail closed'

        $misfileImplCfgPath = Join-Path $tempRoot 'misfile-impl-sloc.config.json'
        [System.IO.File]::WriteAllText($misfileImplCfgPath, '{"repoName":"OptRepo","excludePaths":["docs"],"testPatterns":["tests/**"],"features":[{"name":"Misfiled","implementation":["docs2/*.ps1"],"tests":["src/*.ps1","tests/*.ps1"]}]}', $utf8NoBom)
        Assert-Throws { & $slocScript -RepoRoot $optDir -ConfigPath $misfileImplCfgPath -PassThru } 'Unmapped Implementation file' 'File not matching testPatterns in tests-only glob must fail closed'
    }

    Invoke-RegisteredTestCases -Salt 'Test-PluginCommonSloc'
}
finally {
    if ([System.IO.Directory]::Exists($tempRoot)) {
        Remove-DirectoryReparseSafe -Path $tempRoot
    }
}

Complete-TestSuite -SuiteName 'Test-PluginCommonSloc'
