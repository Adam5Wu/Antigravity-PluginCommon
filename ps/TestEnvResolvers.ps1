#Requires -Version 5.1
<#
.SYNOPSIS
    Shared runtime/lint discovery, performance-budget reporting, test-order randomization,
    and standalone CRB RAMDisk test-scratch helpers for test runners.
#>

Set-StrictMode -Version Latest

function Resolve-AgyNodeCommand {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [switch]$AllowSystemNodeFallback,

        [Parameter(Mandatory = $false)]
        [switch]$Optional
    )

    if (-not [string]::IsNullOrWhiteSpace($env:AGY_NODE_PATH) -and [System.IO.File]::Exists($env:AGY_NODE_PATH)) {
        return $env:AGY_NODE_PATH
    }

    $agyCmd = Get-Command 'agy-node.cmd' -ErrorAction SilentlyContinue
    if ($null -ne $agyCmd -and (-not [string]::IsNullOrWhiteSpace($agyCmd.Source)) -and [System.IO.File]::Exists($agyCmd.Source)) {
        return $agyCmd.Source
    }

    if (-not [string]::IsNullOrWhiteSpace($env:APPDATA)) {
        $appDataAgy = Join-Path $env:APPDATA 'Antigravity\bin\agy-node.cmd'
        if ([System.IO.File]::Exists($appDataAgy)) {
            return $appDataAgy
        }
    }

    if ($AllowSystemNodeFallback) {
        foreach ($nodeName in @('node.exe', 'node')) {
            $nodeCmd = Get-Command $nodeName -ErrorAction SilentlyContinue
            if ($null -ne $nodeCmd -and (-not [string]::IsNullOrWhiteSpace($nodeCmd.Source)) -and [System.IO.File]::Exists($nodeCmd.Source)) {
                return $nodeCmd.Source
            }
        }
    }

    if ($Optional) {
        return $null
    }
    $fallbackDesc = if ($AllowSystemNodeFallback) { ' or system node' } else { '' }
    throw "agy-node.cmd$fallbackDesc was not found (checked AGY_NODE_PATH, PATH, and APPDATA)."
}

function Resolve-SidecarSdkLoaderUri {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [switch]$Optional
    )

    $candidates = New-Object System.Collections.Generic.List[string]
    if (-not [string]::IsNullOrWhiteSpace($env:SIDECAR_SDK_LOADER)) {
        $candidates.Add($env:SIDECAR_SDK_LOADER)
    }
    if (-not [string]::IsNullOrWhiteSpace($env:ANTIGRAVITY_APP_DATA_DIR)) {
        $candidates.Add((Join-Path $env:ANTIGRAVITY_APP_DATA_DIR 'lib\node_modules\sidecar_sdk\register_loader.js'))
    }
    $candidates.Add((Join-Path $HOME '.gemini\antigravity\lib\node_modules\sidecar_sdk\register_loader.js'))

    foreach ($lp in $candidates) {
        if (-not [string]::IsNullOrWhiteSpace($lp) -and [System.IO.File]::Exists($lp)) {
            return ([System.Uri]$lp).AbsoluteUri
        }
    }

    if ($Optional) {
        return $null
    }
    throw 'sidecar_sdk register_loader.js was not found (checked SIDECAR_SDK_LOADER, ANTIGRAVITY_APP_DATA_DIR, and standard user path).'
}

function Resolve-SidecarSdkLoaderOrMockUri {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$RepoRoot,

        [Parameter(Mandatory = $false)]
        [switch]$ForceMock
    )

    if (-not $ForceMock) {
        $hostUri = Resolve-SidecarSdkLoaderUri -Optional
        if (-not [string]::IsNullOrWhiteSpace($hostUri)) {
            return $hostUri
        }
    }

    $candidates = @(
        (Join-Path $RepoRoot 'shared\test\mockSidecarLoader.mjs'),
        (Join-Path $RepoRoot 'test\mockSidecarLoader.mjs')
    )
    foreach ($cand in $candidates) {
        if ([System.IO.File]::Exists($cand)) {
            return ([System.Uri]$cand).AbsoluteUri
        }
    }
    throw "Neither host sidecar_sdk nor mockSidecarLoader.mjs was found under '$RepoRoot'."
}

function Resolve-ChromiumCommand {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [switch]$Optional
    )

    foreach ($envName in @('ANTIGRAVITY_TEST_BROWSER', 'CHROME_BIN', 'CHROME_PATH')) {
        $val = [System.Environment]::GetEnvironmentVariable($envName, 'Process')
        if (-not [string]::IsNullOrWhiteSpace($val) -and [System.IO.File]::Exists($val)) {
            return $val
        }
    }

    $candidates = New-Object System.Collections.Generic.List[string]
    $pf = if (-not [string]::IsNullOrWhiteSpace($env:ProgramFiles)) { $env:ProgramFiles } else { 'C:\Program Files' }
    $pf86Var = [System.Environment]::GetEnvironmentVariable('ProgramFiles(x86)', 'Process')
    $pf86 = if (-not [string]::IsNullOrWhiteSpace($pf86Var)) { $pf86Var } else { 'C:\Program Files (x86)' }

    $candidates.Add((Join-Path $pf 'Google\Chrome\Application\chrome.exe'))
    $candidates.Add((Join-Path $pf86 'Google\Chrome\Application\chrome.exe'))
    if (-not [string]::IsNullOrWhiteSpace($env:LOCALAPPDATA)) {
        $candidates.Add((Join-Path $env:LOCALAPPDATA 'Google\Chrome\Application\chrome.exe'))
    }
    $candidates.Add((Join-Path $pf86 'Microsoft\Edge\Application\msedge.exe'))
    $candidates.Add((Join-Path $pf 'Microsoft\Edge\Application\msedge.exe'))

    foreach ($cand in $candidates) {
        if ([System.IO.File]::Exists($cand)) {
            return $cand
        }
    }

    foreach ($cmdName in @('chrome.exe', 'msedge.exe', 'google-chrome', 'chromium', 'chromium-browser', 'microsoft-edge')) {
        $cmd = Get-Command $cmdName -ErrorAction SilentlyContinue
        if ($null -ne $cmd -and (-not [string]::IsNullOrWhiteSpace($cmd.Source)) -and [System.IO.File]::Exists($cmd.Source)) {
            return $cmd.Source
        }
    }

    if ($Optional) {
        return $null
    }
    throw 'No Chromium/Chrome/Edge executable found (checked ANTIGRAVITY_TEST_BROWSER, CHROME_BIN, CHROME_PATH, standard install paths, and PATH).'
}

function Resolve-PythonToolCommand {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [switch]$Optional
    )

    $candidates = New-Object System.Collections.Generic.List[string]
    if (-not [string]::IsNullOrWhiteSpace($env:SERIAL_MONITOR_PYTHON)) {
        $candidates.Add($env:SERIAL_MONITOR_PYTHON)
    }
    if (-not [string]::IsNullOrWhiteSpace($env:USERPROFILE)) {
        $candidates.Add((Join-Path $env:USERPROFILE '.platformio\penv\Scripts\python.exe'))
        $candidates.Add((Join-Path $env:USERPROFILE 'scoop\persist\uv\tools\versions\platformio\Scripts\python.exe'))
        $candidates.Add((Join-Path $env:USERPROFILE 'scoop\persist\uv\tools\platformio\Scripts\python.exe'))
        $candidates.Add((Join-Path $env:USERPROFILE 'pipx\venvs\platformio\Scripts\python.exe'))
    }
    if (-not [string]::IsNullOrWhiteSpace($env:APPDATA)) {
        $candidates.Add((Join-Path $env:APPDATA 'uv\tools\platformio\Scripts\python.exe'))
    }

    foreach ($c in $candidates) {
        if (-not [string]::IsNullOrWhiteSpace($c) -and [System.IO.File]::Exists($c)) {
            return $c
        }
    }

    if (-not [string]::IsNullOrWhiteSpace($env:USERPROFILE)) {
        $uvPyRoot = Join-Path $env:USERPROFILE 'scoop\persist\uv\python\versions'
        if ([System.IO.Directory]::Exists($uvPyRoot)) {
            $pyExe = Get-ChildItem -LiteralPath $uvPyRoot -Filter 'python.exe' -Recurse -File -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($null -ne $pyExe) {
                return $pyExe.FullName
            }
        }
    }

    foreach ($cmdName in @('python.exe', 'python', 'py')) {
        $cmd = Get-Command $cmdName -ErrorAction SilentlyContinue
        if ($null -ne $cmd -and (-not [string]::IsNullOrWhiteSpace($cmd.Source)) -and [System.IO.File]::Exists($cmd.Source)) {
            return $cmd.Source
        }
    }

    if ($Optional) {
        return $null
    }
    throw 'No Python executable found (checked SERIAL_MONITOR_PYTHON, PlatformIO penv, uv Python, and PATH).'
}

function Resolve-RuffCommand {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [switch]$Optional
    )

    if (-not [string]::IsNullOrWhiteSpace($env:RUFF_PATH) -and [System.IO.File]::Exists($env:RUFF_PATH)) {
        return $env:RUFF_PATH
    }
    foreach ($cmdName in @('ruff.exe', 'ruff')) {
        $cmd = Get-Command $cmdName -ErrorAction SilentlyContinue
        if ($null -ne $cmd -and (-not [string]::IsNullOrWhiteSpace($cmd.Source)) -and [System.IO.File]::Exists($cmd.Source)) {
            return $cmd.Source
        }
    }
    $scoopRuff = Join-Path $HOME 'scoop\shims\ruff.exe'
    if ([System.IO.File]::Exists($scoopRuff)) {
        return $scoopRuff
    }
    if ($Optional) {
        return $null
    }
    throw 'ruff executable was not found (checked RUFF_PATH, PATH, and Scoop shims).'
}

function Invoke-NodeEslint {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$ConfigPath,

        [Parameter(Mandatory = $false)]
        [string[]]$Targets = @('.'),

        [Parameter(Mandatory = $false)]
        [string]$WorkingDirectory = ''
    )

    $eslintCmd = $null
    foreach ($cand in @('eslint.cmd', 'eslint.exe', 'eslint')) {
        $found = Get-Command $cand -ErrorAction SilentlyContinue
        if ($null -ne $found -and (-not [string]::IsNullOrWhiteSpace($found.Source))) {
            $eslintCmd = $found.Source
            break
        }
    }
    if (-not $eslintCmd) {
        throw 'eslint command was not found on PATH.'
    }

    $pushed = $false
    if (-not [string]::IsNullOrWhiteSpace($WorkingDirectory)) {
        Push-Location -LiteralPath $WorkingDirectory
        $pushed = $true
    }
    try {
        $global:LASTEXITCODE = 0
        $argsList = @('--config', $ConfigPath) + $Targets
        & $eslintCmd @argsList
        $ec = if ($null -ne $LASTEXITCODE) { [int]$LASTEXITCODE } else { 0 }
        return $ec
    }
    finally {
        if ($pushed) { Pop-Location }
    }
}

function Initialize-AgyTestNativeProcType {
    [CmdletBinding()]
    param()

    if ($null -ne ([System.Management.Automation.PSTypeName]'AgyTestNativeProc').Type) {
        return
    }

    Add-Type -TypeDefinition @'
using System;
using System.Globalization;
using System.Runtime.InteropServices;

public static class AgyTestNativeProc {
    public const uint PROCESS_QUERY_LIMITED_INFORMATION = 0x1000;
    public const uint STILL_ACTIVE = 259;
    public const int ERROR_ACCESS_DENIED = 5;

    [StructLayout(LayoutKind.Sequential)]
    public struct FILETIME {
        public uint dwLowDateTime;
        public uint dwHighDateTime;
    }

    public sealed class ProcessLivenessResult {
        public bool Exists { get; set; }
        public bool Alive { get; set; }
        public bool Unverified { get; set; }
        public string StartFileTimeUtc { get; set; }
        public int Win32Error { get; set; }
    }

    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern IntPtr OpenProcess(uint dwDesiredAccess, [MarshalAs(UnmanagedType.Bool)] bool bInheritHandle, uint dwProcessId);

    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    public static extern bool CloseHandle(IntPtr hObject);

    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    public static extern bool GetExitCodeProcess(IntPtr hProcess, out uint lpExitCode);

    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    public static extern bool GetProcessTimes(
        IntPtr hProcess,
        out FILETIME lpCreationTime,
        out FILETIME lpExitTime,
        out FILETIME lpKernelTime,
        out FILETIME lpUserTime);

    public static ProcessLivenessResult QueryProcess(int pid) {
        if (pid <= 0) {
            return new ProcessLivenessResult {
                Exists = false,
                Alive = false,
                Unverified = false,
                StartFileTimeUtc = null,
                Win32Error = 87
            };
        }

        IntPtr handle = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, (uint)pid);
        if (handle == IntPtr.Zero) {
            int err = Marshal.GetLastWin32Error();
            if (err == ERROR_ACCESS_DENIED) {
                return new ProcessLivenessResult {
                    Exists = true,
                    Alive = true,
                    Unverified = true,
                    StartFileTimeUtc = null,
                    Win32Error = err
                };
            }
            return new ProcessLivenessResult {
                Exists = false,
                Alive = false,
                Unverified = false,
                StartFileTimeUtc = null,
                Win32Error = err
            };
        }

        try {
            uint exitCode;
            if (GetExitCodeProcess(handle, out exitCode) && exitCode != STILL_ACTIVE) {
                return new ProcessLivenessResult {
                    Exists = false,
                    Alive = false,
                    Unverified = false,
                    StartFileTimeUtc = null,
                    Win32Error = 0
                };
            }

            FILETIME cTime, eTime, kTime, uTime;
            if (GetProcessTimes(handle, out cTime, out eTime, out kTime, out uTime)) {
                ulong ft = ((ulong)cTime.dwHighDateTime << 32) | (uint)cTime.dwLowDateTime;
                if (ft == 0UL) {
                    return new ProcessLivenessResult {
                        Exists = true,
                        Alive = true,
                        Unverified = true,
                        StartFileTimeUtc = null,
                        Win32Error = 0
                    };
                }
                return new ProcessLivenessResult {
                    Exists = true,
                    Alive = true,
                    Unverified = false,
                    StartFileTimeUtc = ft.ToString(CultureInfo.InvariantCulture),
                    Win32Error = 0
                };
            }

            int ptErr = Marshal.GetLastWin32Error();
            return new ProcessLivenessResult {
                Exists = true,
                Alive = true,
                Unverified = true,
                StartFileTimeUtc = null,
                Win32Error = ptErr
            };
        }
        finally {
            CloseHandle(handle);
        }
    }
}
'@
}

function Get-AgyTestJsonPropertyValue {
    param(
        [AllowNull()][object]$Object,
        [Parameter(Mandatory = $true)][string]$Name,
        [AllowNull()][object]$DefaultValue = $null
    )

    if ($null -eq $Object) {
        return $DefaultValue
    }
    if ($Object -is [System.Collections.IDictionary]) {
        if ($Object.Contains($Name)) {
            return $Object[$Name]
        }
        return $DefaultValue
    }
    $prop = $Object.PSObject.Properties[$Name]
    if ($null -ne $prop) {
        return $prop.Value
    }
    return $DefaultValue
}

function Get-AgyTestSanitizedUserKey {
    [CmdletBinding()]
    param(
        [AllowEmptyString()][AllowNull()][string]$Username = '',
        [AllowEmptyString()][AllowNull()][string]$UserSid = ''
    )

    $effectiveUser = if ([string]::IsNullOrWhiteSpace($Username)) { [Environment]::UserName } else { $Username }
    $rawUser = if ($null -eq $effectiveUser) { '' } else { $effectiveUser.Trim().ToLowerInvariant() }
    $safeUser = [regex]::Replace($rawUser, '[^a-z0-9._-]+', '_')
    $safeUser = [regex]::Replace($safeUser, '^[._]+|[._]+$', '')
    if ([string]::IsNullOrWhiteSpace($safeUser) -or ($safeUser -match '^\.+$')) {
        $safeUser = 'user'
    }
    $userStem = ($safeUser.Split('.', 2))[0]
    if ($userStem -imatch '^(?:con|prn|aux|nul|com[1-9]|lpt[1-9])$') {
        $safeUser = "u_$safeUser"
    }

    $effectiveSid = $UserSid
    if (-not $PSBoundParameters.ContainsKey('UserSid')) {
        try {
            $effectiveSid = [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value
        }
        catch {
            $effectiveSid = ''
        }
    }
    $sidStr = if ($null -eq $effectiveSid) { '' } else { $effectiveSid.Trim() }
    $rid = if ($sidStr -match '-(\d+)$') { $Matches[1] } else { '0' }
    return "${safeUser}_${rid}"
}

function Get-AgyTestSanitizedProjectName {
    [CmdletBinding()]
    param(
        [AllowEmptyString()][AllowNull()][string]$ProjectName = ''
    )

    $raw = if ([string]::IsNullOrWhiteSpace($ProjectName)) {
        Split-Path -Leaf (Get-Location).Path
    }
    else {
        $ProjectName
    }
    if ($null -eq $raw) {
        return 'test'
    }

    $clean = [regex]::Replace($raw.Trim(), '[^A-Za-z0-9._-]+', '_')
    $clean = [regex]::Replace($clean, '^[._]+|[._]+$', '')
    if ($clean.Length -gt 64) {
        $clean = $clean.Substring(0, 64)
        $clean = [regex]::Replace($clean, '^[._]+|[._]+$', '')
    }
    if ([string]::IsNullOrWhiteSpace($clean) -or $clean -eq '.' -or $clean -eq '..' -or ($clean -match '^\.+$')) {
        return 'test'
    }
    $stem = ($clean.Split('.', 2))[0]
    if ($stem -imatch '^(?:con|prn|aux|nul|com[1-9]|lpt[1-9])$') {
        return 'test'
    }
    return $clean
}

function Test-AgyTestDirectoryNonReparse {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [switch]$RequireExists
    )

    if (-not [System.IO.Directory]::Exists($Path)) {
        return (-not $RequireExists)
    }
    $attrs = [System.IO.File]::GetAttributes($Path)
    if (($attrs -band [System.IO.FileAttributes]::Directory) -eq 0) {
        return $false
    }
    if (($attrs -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
        return $false
    }
    return $true
}

function Resolve-AgyTestSafeRootSubfolder {
    [CmdletBinding()]
    param(
        [AllowEmptyString()][AllowNull()][string]$RootSubfolder = ''
    )

    if ($null -eq $RootSubfolder -or $RootSubfolder -eq '') {
        return ''
    }
    if ($RootSubfolder -match '\s') {
        throw "Invalid rootSubfolder '$RootSubfolder': whitespace is not allowed."
    }
    if ($RootSubfolder.Contains(':')) {
        throw "Invalid rootSubfolder '$RootSubfolder': drive letters and colons are not allowed."
    }
    if ($RootSubfolder.StartsWith('\') -or $RootSubfolder.StartsWith('/') -or $RootSubfolder.EndsWith('\') -or $RootSubfolder.EndsWith('/')) {
        throw "Invalid rootSubfolder '$RootSubfolder': leading/trailing slashes are not allowed."
    }
    $norm = $RootSubfolder.Replace('/', '\')
    if ($norm.Contains('\\')) {
        throw "Invalid rootSubfolder '$RootSubfolder': empty path segments are not allowed."
    }
    $segments = $norm.Split('\')
    if ($segments[0] -imatch '^(?:builds|cache|temp|plugins|tests)$') {
        throw "Invalid rootSubfolder '$RootSubfolder': '$($segments[0])' is reserved."
    }
    foreach ($seg in $segments) {
        if ([string]::IsNullOrEmpty($seg) -or $seg -match '^\.+$') {
            throw "Invalid rootSubfolder '$RootSubfolder': invalid dot segment."
        }
        if ($seg -match '[\x00-\x1F<>:"|?*]' -or $seg.EndsWith('.')) {
            throw "Invalid rootSubfolder '$RootSubfolder': invalid Windows characters."
        }
        $baseName = ($seg.Split('.', 2))[0]
        if ($baseName -imatch '^(?:con|prn|aux|nul|com[1-9]|lpt[1-9])$') {
            throw "Invalid rootSubfolder '$RootSubfolder': Windows reserved device name '$seg'."
        }
    }
    return ($segments -join '\')
}

function Resolve-AgyTestCrbDataDir {
    [CmdletBinding()]
    param()

    if (-not [string]::IsNullOrWhiteSpace($env:CACHED_RAM_BUILD_DATA_DIR)) {
        return [System.IO.Path]::GetFullPath($env:CACHED_RAM_BUILD_DATA_DIR.Trim())
    }
    $appDataRoot = if (-not [string]::IsNullOrWhiteSpace($env:ANTIGRAVITY_APP_DATA_DIR)) {
        [System.IO.Path]::GetFullPath($env:ANTIGRAVITY_APP_DATA_DIR.Trim())
    }
    else {
        Join-Path $HOME '.gemini\antigravity'
    }
    return (Join-Path $appDataRoot 'sidecar_data\cached-ram-build\manager\data')
}

function Resolve-AgyTestActiveRamRootFromConfig {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$ConfigPath
    )

    if (-not [System.IO.File]::Exists($ConfigPath)) {
        return $null
    }

    $utf8Strict = New-Object System.Text.UTF8Encoding($false, $true)
    $raw = [System.IO.File]::ReadAllText($ConfigPath, $utf8Strict)
    if ([string]::IsNullOrWhiteSpace($raw)) {
        return $null
    }
    $cfg = $raw | ConvertFrom-Json
    if ($null -eq $cfg) {
        return $null
    }

    $schemaVer = Get-AgyTestJsonPropertyValue $cfg 'schemaVersion' $null
    if ($null -eq $schemaVer -or ([int]$schemaVer -ne 1)) {
        return $null
    }
    $state = [string](Get-AgyTestJsonPropertyValue $cfg 'state' '')
    if ($state -ne 'active') {
        return $null
    }
    $pending = Get-AgyTestJsonPropertyValue $cfg 'pendingJob' $null
    if ($null -ne $pending) {
        return $null
    }

    $vol = Get-AgyTestJsonPropertyValue $cfg 'volume' $null
    $driveLetter = [string](Get-AgyTestJsonPropertyValue $vol 'driveLetter' '')
    if ([string]::IsNullOrWhiteSpace($driveLetter) -or ($driveLetter.Trim() -notmatch '^[A-Za-z]$')) {
        return $null
    }
    $driveUpper = $driveLetter.Trim().ToUpperInvariant()
    if ($driveUpper -eq 'C') {
        return $null
    }

    $bld = Get-AgyTestJsonPropertyValue $cfg 'build' $null
    $rawSub = Get-AgyTestJsonPropertyValue $bld 'rootSubfolder' ''
    if ($null -ne $rawSub -and -not ($rawSub -is [string])) {
        return $null
    }
    $sub = Resolve-AgyTestSafeRootSubfolder -RootSubfolder ([string]$rawSub)
    $driveRoot = "${driveUpper}:\"
    $ramRoot = if ([string]::IsNullOrEmpty($sub)) { $driveRoot } else { Join-Path $driveRoot $sub }

    return [pscustomobject]@{
        DriveRoot = $driveRoot
        RamRoot   = $ramRoot
    }
}

function Write-AgyTestAtomicUtf8NoBom {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Content
    )

    $fullPath = [System.IO.Path]::GetFullPath($Path)
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    $tmpPath = "$fullPath.tmp.$PID.$([Guid]::NewGuid().ToString('N'))"
    try {
        [System.IO.File]::WriteAllText($tmpPath, $Content, $utf8NoBom)
        if ([System.IO.File]::Exists($fullPath)) {
            [System.IO.File]::Replace($tmpPath, $fullPath, [NullString]::Value)
        }
        else {
            [System.IO.File]::Move($tmpPath, $fullPath)
        }
    }
    finally {
        if ([System.IO.File]::Exists($tmpPath)) {
            try { [System.IO.File]::Delete($tmpPath) } catch {}
        }
    }
}

function Send-AgyTestIpcNotify {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$DataDir,
        [Parameter(Mandatory = $true)][string]$Project,
        [Parameter(Mandatory = $true)][ValidateSet('active', 'idle')][string]$State,
        [Parameter(Mandatory = $false)][int]$TimeoutMs = 200
    )

    try {
        $runtimePath = Join-Path $DataDir 'runtime.json'
        if (-not [System.IO.File]::Exists($runtimePath)) {
            return $false
        }
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        $raw = [System.IO.File]::ReadAllText($runtimePath, $utf8NoBom)
        if ([string]::IsNullOrWhiteSpace($raw)) {
            return $false
        }
        $rt = $raw | ConvertFrom-Json
        if ($null -eq $rt) {
            return $false
        }

        $port = 0
        $portVal = Get-AgyTestJsonPropertyValue $rt 'port' 0
        if (-not [int]::TryParse([string]$portVal, [ref]$port) -or $port -lt 1 -or $port -gt 65535) {
            return $false
        }
        $token = [string](Get-AgyTestJsonPropertyValue $rt 'token' '')
        if ([string]::IsNullOrWhiteSpace($token)) {
            return $false
        }
        $pidVal = Get-AgyTestJsonPropertyValue $rt 'pid' $null
        if ($null -ne $pidVal) {
            $rtPid = 0
            if ([int]::TryParse([string]$pidVal, [ref]$rtPid) -and $rtPid -gt 0) {
                $rtProc = Get-Process -Id $rtPid -ErrorAction SilentlyContinue
                if ($null -eq $rtProc -or $rtProc.HasExited) {
                    return $false
                }
            }
        }

        $bodyJson = ([ordered]@{
            event   = 'test-lock-change'
            project = $Project
            state   = $State
        }) | ConvertTo-Json -Depth 4 -Compress
        $bodyBytes = $utf8NoBom.GetBytes($bodyJson)

        $req = [System.Net.HttpWebRequest]([System.Net.WebRequest]::Create("http://127.0.0.1:$port/ipc/notify"))
        $req.Method = 'POST'
        $req.Proxy = $null
        $req.ServicePoint.Expect100Continue = $false
        $req.Timeout = $TimeoutMs
        $req.ReadWriteTimeout = $TimeoutMs
        $req.ContentType = 'application/json; charset=utf-8'
        $req.ContentLength = $bodyBytes.Length
        $req.Headers.Add('Authorization', "Bearer $($token.Trim())")

        $reqStream = $req.GetRequestStream()
        try {
            $reqStream.Write($bodyBytes, 0, $bodyBytes.Length)
        }
        finally {
            $reqStream.Dispose()
        }

        $resp = [System.Net.HttpWebResponse]$req.GetResponse()
        try {
            $code = [int]$resp.StatusCode
            return ($code -ge 200 -and $code -lt 300)
        }
        finally {
            $resp.Close()
        }
    }
    catch {
        return $false
    }
}

function Remove-AgyTestPathInlineReparseSafe {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Path
    )

    if ([string]::IsNullOrWhiteSpace($Path)) {
        return
    }
    $full = [System.IO.Path]::GetFullPath($Path).TrimEnd('\', '/')
    $root = [System.IO.Path]::GetPathRoot($full)
    if (-not [string]::IsNullOrWhiteSpace($root) -and $full.Equals($root.TrimEnd('\', '/'), [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "Refusing to delete filesystem root '$Path'."
    }
    if (-not (Test-Path -LiteralPath $full)) {
        return
    }

    $attrs = [System.IO.File]::GetAttributes($full)
    $isReparse = (($attrs -band [System.IO.FileAttributes]::ReparsePoint) -ne 0)
    $isDir = (($attrs -band [System.IO.FileAttributes]::Directory) -ne 0)

    if (-not $isDir) {
        if (($attrs -band [System.IO.FileAttributes]::ReadOnly) -ne 0) {
            [System.IO.File]::SetAttributes($full, ($attrs -band (-bnot [System.IO.FileAttributes]::ReadOnly)))
        }
        [System.IO.File]::Delete($full)
        return
    }

    if ($isReparse) {
        [System.IO.Directory]::Delete($full, $false)
        return
    }

    $dirInfo = New-Object System.IO.DirectoryInfo($full)
    foreach ($sub in $dirInfo.GetDirectories()) {
        Remove-AgyTestPathInlineReparseSafe -Path $sub.FullName
    }
    foreach ($file in $dirInfo.GetFiles()) {
        $fAttrs = $file.Attributes
        if (($fAttrs -band [System.IO.FileAttributes]::ReadOnly) -ne 0) {
            [System.IO.File]::SetAttributes($file.FullName, ($fAttrs -band (-bnot [System.IO.FileAttributes]::ReadOnly)))
        }
        [System.IO.File]::Delete($file.FullName)
    }
    [System.IO.Directory]::Delete($full, $false)
}

function Invoke-AgyTestReparseSafeDelete {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Path
    )

    if (-not (Get-Command 'Remove-DirectoryReparseSafe' -ErrorAction SilentlyContinue)) {
        $safeDelPath = Join-Path $PSScriptRoot 'SafeDelete.ps1'
        if ([System.IO.File]::Exists($safeDelPath)) {
            . $safeDelPath
        }
    }

    if (Get-Command 'Remove-DirectoryReparseSafe' -ErrorAction SilentlyContinue) {
        Remove-DirectoryReparseSafe -Path $Path
    }
    else {
        Remove-AgyTestPathInlineReparseSafe -Path $Path
    }
}

function Test-AgyTestVerifiedProcessAlive {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][int]$ProcessId,
        [AllowEmptyString()][AllowNull()][string]$ExpectedStartFileTimeUtc
    )

    if ($ProcessId -le 0 -or [string]::IsNullOrWhiteSpace($ExpectedStartFileTimeUtc) -or ($ExpectedStartFileTimeUtc -notmatch '^\d+$')) {
        return $false
    }

    Initialize-AgyTestNativeProcType
    $info = [AgyTestNativeProc]::QueryProcess($ProcessId)
    if (-not $info.Alive) {
        return $false
    }
    if ($info.Unverified -or [string]::IsNullOrWhiteSpace($info.StartFileTimeUtc)) {
        return $true
    }
    return ($info.StartFileTimeUtc -ceq $ExpectedStartFileTimeUtc)
}

function Invoke-AgyTestOrphanGc {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$UserTestsDir,
        [Parameter(Mandatory = $true)][string]$LocksDir
    )

    if (-not (Test-AgyTestDirectoryNonReparse -Path $UserTestsDir -RequireExists)) {
        return
    }
    if (-not (Test-AgyTestDirectoryNonReparse -Path $LocksDir -RequireExists)) {
        return
    }

    # Step A: Enumerate candidate run directories FIRST
    $candidates = New-Object System.Collections.Generic.List[object]
    $userDirInfo = New-Object System.IO.DirectoryInfo($UserTestsDir)
    foreach ($sub in $userDirInfo.GetDirectories()) {
        $candidates.Add([pscustomobject]@{
            Name             = $sub.Name
            FullName         = $sub.FullName
            LastWriteTimeUtc = $sub.LastWriteTimeUtc
            IsReparse        = (($sub.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0)
        })
    }

    # Step B: Read all lock files in tests\.locks\* and verify liveness
    $hasUnresolvedTestLocks = $false
    $liveRunDirs = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    $deadLockFiles = New-Object System.Collections.Generic.List[string]
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    $locksDirInfo = New-Object System.IO.DirectoryInfo($LocksDir)

    foreach ($file in $locksDirInfo.GetFiles('*.json')) {
        if ($file.Name -match '\.tmp\.') {
            continue
        }

        $lockPid = 0
        $lockStartFt = $null
        $lockRunDir = $null
        $parsedOk = $false

        try {
            $raw = [System.IO.File]::ReadAllText($file.FullName, $utf8NoBom)
            if (-not [string]::IsNullOrWhiteSpace($raw)) {
                $obj = $raw | ConvertFrom-Json
                if ($null -ne $obj) {
                    $pVal = Get-AgyTestJsonPropertyValue $obj 'pid' $null
                    $ftVal = Get-AgyTestJsonPropertyValue $obj 'startFileTimeUtc' $null
                    if (($null -ne $pVal) -and (-not [string]::IsNullOrWhiteSpace([string]$ftVal))) {
                        $lockPid = [int]$pVal
                        $lockStartFt = [string]$ftVal
                        $rdVal = Get-AgyTestJsonPropertyValue $obj 'runDir' $null
                        if (-not [string]::IsNullOrWhiteSpace([string]$rdVal)) {
                            $lockRunDir = [string]$rdVal
                        }
                        $parsedOk = $true
                    }
                }
            }
        }
        catch {
            $parsedOk = $false
        }

        if (-not $parsedOk) {
            if ($file.Name -match '^(\d+)-(\d+)-(?:build|shell|test)-([0-9a-f]{8})\.json$') {
                $lockPid = [int]$Matches[1]
                $lockStartFt = [string]$Matches[2]
                $lockRunDir = $null
            }
            elseif ($file.Name -match '^(\d+)-(\d+)\.json$') {
                $lockPid = [int]$Matches[1]
                $lockStartFt = [string]$Matches[2]
                $lockRunDir = $null
            }
            else {
                $hasUnresolvedTestLocks = $true
                continue
            }
        }

        if (Test-AgyTestVerifiedProcessAlive -ProcessId $lockPid -ExpectedStartFileTimeUtc $lockStartFt) {
            if ([string]::IsNullOrWhiteSpace($lockRunDir)) {
                $hasUnresolvedTestLocks = $true
            }
            else {
                [void]$liveRunDirs.Add($lockRunDir)
            }
        }
        else {
            $deadLockFiles.Add($file.FullName)
        }
    }

    # Step C: Prune confirmed-dead lock files owned by current user
    foreach ($deadFile in $deadLockFiles) {
        try {
            if ([System.IO.File]::Exists($deadFile)) {
                [System.IO.File]::Delete($deadFile)
            }
        }
        catch [System.UnauthorizedAccessException] {}
        catch {}
    }

    # Step D: Fail-closed if any unresolved test locks exist
    if ($hasUnresolvedTestLocks) {
        return
    }

    $cutoffUtc = [DateTime]::UtcNow.AddSeconds(-10)
    foreach ($cand in $candidates) {
        if ($cand.IsReparse) {
            continue
        }
        if ($liveRunDirs.Contains($cand.Name)) {
            continue
        }
        if ($cand.LastWriteTimeUtc -ge $cutoffUtc) {
            continue
        }
        try {
            Invoke-AgyTestReparseSafeDelete -Path $cand.FullName
        }
        catch {}
    }
}

function Enter-TestRamScratch {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [string]$ProjectName = '',

        [Parameter(Mandatory = $false)]
        [ValidateRange(1, 1048576)]
        [int]$MinFreeMB = 1024,

        [Parameter(Mandatory = $false)]
        [switch]$NoRamTemp,

        [Parameter(Mandatory = $false)]
        [switch]$CiOnly,

        [Parameter(Mandatory = $false)]
        [switch]$Quiet
    )

    if ($env:AGY_TEST_RAM_SCRATCH_ACTIVE -eq '1') {
        return [pscustomobject]@{
            Active         = $false
            Reentrant      = $true
            TempDir        = $env:TEMP
            FixedTempDir   = $env:AGY_TEST_FIXED_TEMP_DIR
            RunDir         = $null
            LockPath       = $null
            RamRoot        = $null
            UserTestsDir   = $null
            LocksDir       = $null
            CrbDataDir     = $null
            Project        = $null
            UserKey        = $null
            FallbackReason = 'reentrant'
            SavedEnv       = $null
        }
    }

    $origTemp = if (-not [string]::IsNullOrWhiteSpace($env:TEMP)) {
        $env:TEMP
    }
    else {
        [System.IO.Path]::GetTempPath().TrimEnd('\')
    }

    $inactiveBase = {
        param([string]$Reason)
        [pscustomobject]@{
            Active         = $false
            Reentrant      = $false
            TempDir        = $origTemp
            FixedTempDir   = $origTemp
            RunDir         = $null
            LockPath       = $null
            RamRoot        = $null
            UserTestsDir   = $null
            LocksDir       = $null
            CrbDataDir     = $null
            Project        = $null
            UserKey        = $null
            FallbackReason = $Reason
            SavedEnv       = $null
        }
    }

    if ($NoRamTemp -or $CiOnly -or $env:CI -eq 'true' -or $env:GITHUB_ACTIONS -eq 'true') {
        return (& $inactiveBase 'opted-out-or-ci')
    }

    $lockPath = $null
    $runDir = $null
    $createdRunDir = $false

    try {
        $crbDataDir = Resolve-AgyTestCrbDataDir
        $configPath = Join-Path $crbDataDir 'config.json'
        $resolvedCfg = Resolve-AgyTestActiveRamRootFromConfig -ConfigPath $configPath
        if ($null -eq $resolvedCfg) {
            return (& $inactiveBase 'crb-inactive-or-missing')
        }

        $ramRoot = $resolvedCfg.RamRoot
        $driveRoot = $resolvedCfg.DriveRoot
        if (-not [System.IO.Directory]::Exists($ramRoot)) {
            return (& $inactiveBase 'ramroot-missing')
        }

        $driveInfo = New-Object System.IO.DriveInfo($driveRoot)
        if (-not $driveInfo.IsReady) {
            return (& $inactiveBase 'drive-not-ready')
        }
        $minFreeBytes = [int64]$MinFreeMB * 1024L * 1024L
        if ([int64]$driveInfo.AvailableFreeSpace -lt $minFreeBytes) {
            return (& $inactiveBase 'low-free-space')
        }

        $testsDir = Join-Path $ramRoot 'tests'
        if (-not (Test-AgyTestDirectoryNonReparse -Path $testsDir -RequireExists)) {
            return (& $inactiveBase 'tests-dir-missing-or-reparse')
        }

        $locksDir = Join-Path $testsDir '.locks'
        if (-not (Test-AgyTestDirectoryNonReparse -Path $locksDir -RequireExists)) {
            return (& $inactiveBase 'locks-dir-missing-or-reparse')
        }

        $userKey = Get-AgyTestSanitizedUserKey
        $userTestsDir = Join-Path $testsDir $userKey
        if ([System.IO.Directory]::Exists($userTestsDir)) {
            if (-not (Test-AgyTestDirectoryNonReparse -Path $userTestsDir -RequireExists)) {
                return (& $inactiveBase 'user-tests-dir-reparse')
            }
        }
        else {
            [void][System.IO.Directory]::CreateDirectory($userTestsDir)
            if (-not (Test-AgyTestDirectoryNonReparse -Path $userTestsDir -RequireExists)) {
                return (& $inactiveBase 'user-tests-dir-reparse')
            }
        }

        Initialize-AgyTestNativeProcType
        $procInfo = [AgyTestNativeProc]::QueryProcess([int]$PID)
        if (-not $procInfo.Alive -or $procInfo.Unverified -or [string]::IsNullOrWhiteSpace($procInfo.StartFileTimeUtc)) {
            return (& $inactiveBase 'process-start-time-unavailable')
        }
        $startFt = [string]$procInfo.StartFileTimeUtc

        $safeProject = Get-AgyTestSanitizedProjectName -ProjectName $ProjectName
        $nonce8 = [Guid]::NewGuid().ToString('N').Substring(0, 8)
        $nonce6 = [Guid]::NewGuid().ToString('N').Substring(0, 6)
        $stamp = [DateTime]::UtcNow.ToString('yyyyMMdd-HHmmss', [System.Globalization.CultureInfo]::InvariantCulture)
        $runDirName = "$safeProject-$stamp-$nonce6"
        $runDir = Join-Path $userTestsDir $runDirName
        $lockPath = Join-Path $locksDir "$PID-$startFt-test-$nonce8.json"

        $lockPayload = ([ordered]@{
            pid              = [int]$PID
            startFileTimeUtc = $startFt
            kind             = 'test'
            nonce            = $nonce8
            project          = $safeProject
            userKey          = $userKey
            runDir           = $runDirName
            startedAt        = [DateTime]::UtcNow.ToString('o', [System.Globalization.CultureInfo]::InvariantCulture)
        }) | ConvertTo-Json -Depth 4

        Write-AgyTestAtomicUtf8NoBom -Path $lockPath -Content ($lockPayload + "`n")

        # Publish-then-check
        $postCfg = Resolve-AgyTestActiveRamRootFromConfig -ConfigPath $configPath
        if ($null -eq $postCfg -or (-not $postCfg.RamRoot.Equals($ramRoot, [System.StringComparison]::OrdinalIgnoreCase))) {
            if ([System.IO.File]::Exists($lockPath)) {
                try { [System.IO.File]::Delete($lockPath) } catch {}
            }
            return (& $inactiveBase 'config-changed-after-lock')
        }

        if (-not (Test-AgyTestDirectoryNonReparse -Path $userTestsDir -RequireExists)) {
            if ([System.IO.File]::Exists($lockPath)) {
                try { [System.IO.File]::Delete($lockPath) } catch {}
            }
            return (& $inactiveBase 'user-tests-dir-became-reparse')
        }

        [void][System.IO.Directory]::CreateDirectory($runDir)
        $createdRunDir = $true
        if (-not (Test-AgyTestDirectoryNonReparse -Path $runDir -RequireExists)) {
            throw "Created test run directory '$runDir' is a reparse point."
        }

        [void](Send-AgyTestIpcNotify -DataDir $crbDataDir -Project $safeProject -State 'active')

        $savedEnv = @{
            TEMP                        = [System.Environment]::GetEnvironmentVariable('TEMP', 'Process')
            TMP                         = [System.Environment]::GetEnvironmentVariable('TMP', 'Process')
            AGY_TEST_FIXED_TEMP_DIR     = [System.Environment]::GetEnvironmentVariable('AGY_TEST_FIXED_TEMP_DIR', 'Process')
            CRB_TEST_FIXED_TEMP_DIR     = [System.Environment]::GetEnvironmentVariable('CRB_TEST_FIXED_TEMP_DIR', 'Process')
            AGY_TEST_RAM_SCRATCH_ACTIVE = [System.Environment]::GetEnvironmentVariable('AGY_TEST_RAM_SCRATCH_ACTIVE', 'Process')
            PYTHONDONTWRITEBYTECODE     = [System.Environment]::GetEnvironmentVariable('PYTHONDONTWRITEBYTECODE', 'Process')
        }

        $env:TEMP = $runDir
        $env:TMP = $runDir
        $env:AGY_TEST_FIXED_TEMP_DIR = $origTemp
        $env:CRB_TEST_FIXED_TEMP_DIR = $origTemp
        $env:AGY_TEST_RAM_SCRATCH_ACTIVE = '1'
        $env:PYTHONDONTWRITEBYTECODE = '1'

        return [pscustomobject]@{
            Active         = $true
            Reentrant      = $false
            TempDir        = $runDir
            FixedTempDir   = $origTemp
            RunDir         = $runDir
            LockPath       = $lockPath
            RamRoot        = $ramRoot
            UserTestsDir   = $userTestsDir
            LocksDir       = $locksDir
            CrbDataDir     = $crbDataDir
            Project        = $safeProject
            UserKey        = $userKey
            FallbackReason = $null
            SavedEnv       = $savedEnv
        }
    }
    catch {
        if ($createdRunDir -and (-not [string]::IsNullOrWhiteSpace($runDir))) {
            try { Invoke-AgyTestReparseSafeDelete -Path $runDir } catch {}
        }
        if (-not [string]::IsNullOrWhiteSpace($lockPath) -and [System.IO.File]::Exists($lockPath)) {
            try { [System.IO.File]::Delete($lockPath) } catch {}
        }
        if (-not $Quiet) {
            Write-Host "[TEST-RAM] Falling back to system TEMP: $($_.Exception.Message)" -ForegroundColor Yellow
        }
        return (& $inactiveBase ('error: ' + $_.Exception.Message))
    }
}

function Exit-TestRamScratch {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowNull()]
        [object]$Handle = $null,

        [Parameter(Mandatory = $false)]
        [switch]$Quiet
    )

    if ($null -eq $Handle) {
        return
    }
    $isReentrant = [bool](Get-AgyTestJsonPropertyValue $Handle 'Reentrant' $false)
    $isActive = [bool](Get-AgyTestJsonPropertyValue $Handle 'Active' $false)
    if ($isReentrant -or (-not $isActive)) {
        return
    }

    $savedEnv = Get-AgyTestJsonPropertyValue $Handle 'SavedEnv' $null
    if ($savedEnv -is [System.Collections.IDictionary]) {
        foreach ($key in $savedEnv.Keys) {
            $prev = $savedEnv[$key]
            if ($null -eq $prev) {
                [System.Environment]::SetEnvironmentVariable([string]$key, $null, 'Process')
            }
            else {
                [System.Environment]::SetEnvironmentVariable([string]$key, [string]$prev, 'Process')
            }
        }
    }

    $runDir = [string](Get-AgyTestJsonPropertyValue $Handle 'RunDir' '')
    $lockPath = [string](Get-AgyTestJsonPropertyValue $Handle 'LockPath' '')
    $userTestsDir = [string](Get-AgyTestJsonPropertyValue $Handle 'UserTestsDir' '')
    $locksDir = [string](Get-AgyTestJsonPropertyValue $Handle 'LocksDir' '')
    $crbDataDir = [string](Get-AgyTestJsonPropertyValue $Handle 'CrbDataDir' '')
    $project = [string](Get-AgyTestJsonPropertyValue $Handle 'Project' 'test')

    try {
        if (-not [string]::IsNullOrWhiteSpace($runDir) -and (Test-Path -LiteralPath $runDir)) {
            Invoke-AgyTestReparseSafeDelete -Path $runDir
        }
    }
    catch {
        if (-not $Quiet) {
            Write-Host "[TEST-RAM] Non-fatal error deleting run dir '$runDir': $($_.Exception.Message)" -ForegroundColor Yellow
        }
    }

    try {
        if (-not [string]::IsNullOrWhiteSpace($lockPath) -and [System.IO.File]::Exists($lockPath)) {
            [System.IO.File]::Delete($lockPath)
        }
    }
    catch {
        if (-not $Quiet) {
            Write-Host "[TEST-RAM] Non-fatal error removing lock '$lockPath': $($_.Exception.Message)" -ForegroundColor Yellow
        }
    }

    try {
        if ((-not [string]::IsNullOrWhiteSpace($userTestsDir)) -and (-not [string]::IsNullOrWhiteSpace($locksDir))) {
            Invoke-AgyTestOrphanGc -UserTestsDir $userTestsDir -LocksDir $locksDir
        }
    }
    catch {
        if (-not $Quiet) {
            Write-Host "[TEST-RAM] Non-fatal error during orphan GC: $($_.Exception.Message)" -ForegroundColor Yellow
        }
    }

    if (-not [string]::IsNullOrWhiteSpace($crbDataDir)) {
        [void](Send-AgyTestIpcNotify -DataDir $crbDataDir -Project $project -State 'idle')
    }
}

function New-AgyTestCryptoPositiveInt32 {
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try {
        $bytes = New-Object byte[] 4
        $rng.GetBytes($bytes)
        $raw = [System.BitConverter]::ToUInt32($bytes, 0)
        return [int](($raw % ([uint32]2147483647)) + ([uint32]1))
    }
    finally {
        $rng.Dispose()
    }
}

function Resolve-TestOrderConfig {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [ValidateSet('shuffle', 'reverse', 'canonical')]
        [string]$Order = 'shuffle',

        [Parameter(Mandatory = $false)]
        [switch]$OrderExplicit,

        [Parameter(Mandatory = $false)]
        [Nullable[int]]$OrderSeed = $null,

        [Parameter(Mandatory = $false)]
        [switch]$SeedExplicit,

        [Parameter(Mandatory = $false)]
        [switch]$Quiet
    )

    if ($OrderExplicit) {
        $effMode = $Order.ToLowerInvariant()
    }
    elseif ($PSBoundParameters.ContainsKey('Order') -and (-not $PSBoundParameters.ContainsKey('OrderExplicit'))) {
        $effMode = $Order.ToLowerInvariant()
    }
    elseif (-not [string]::IsNullOrWhiteSpace($env:AGY_TEST_ORDER)) {
        $envMode = $env:AGY_TEST_ORDER.Trim().ToLowerInvariant()
        if ($envMode -notin @('shuffle', 'reverse', 'canonical')) {
            throw "Invalid AGY_TEST_ORDER '$($env:AGY_TEST_ORDER)'. Expected shuffle, reverse, or canonical."
        }
        $effMode = $envMode
    }
    else {
        $effMode = 'shuffle'
    }

    $effSeed = $null
    $hasExplicitSeed = ($SeedExplicit -or ($PSBoundParameters.ContainsKey('OrderSeed') -and (-not $PSBoundParameters.ContainsKey('SeedExplicit')))) -and ($null -ne $OrderSeed)
    if ($hasExplicitSeed) {
        if ([int]$OrderSeed -lt 1 -or [int]$OrderSeed -gt [int]::MaxValue) {
            throw "Invalid OrderSeed '$OrderSeed'. Expected positive Int32 in [1..2147483647]."
        }
        $effSeed = [int]$OrderSeed
    }
    elseif (-not [string]::IsNullOrWhiteSpace($env:AGY_TEST_SEED)) {
        $parsedSeed = 0
        if (-not [int]::TryParse($env:AGY_TEST_SEED.Trim(), [ref]$parsedSeed) -or $parsedSeed -lt 1) {
            throw "Invalid AGY_TEST_SEED '$($env:AGY_TEST_SEED)'. Expected positive Int32 in [1..2147483647]."
        }
        $effSeed = $parsedSeed
    }
    else {
        $effSeed = New-AgyTestCryptoPositiveInt32
    }

    $env:AGY_TEST_ORDER = $effMode
    $env:AGY_TEST_SEED = [string]$effSeed

    if (-not $Quiet) {
        Write-Host ("[ORDER] Mode={0} Seed={1} (replay: -Order {0} -OrderSeed {1})" -f $effMode, $effSeed) -ForegroundColor Cyan
    }

    return [pscustomobject]@{
        Mode       = $effMode
        Seed       = [int]$effSeed
        ReplayArgs = ("-Order {0} -OrderSeed {1}" -f $effMode, $effSeed)
    }
}

function Get-OrderedTestItems {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [AllowEmptyCollection()]
        [object[]]$Items,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [ValidateSet('', 'shuffle', 'reverse', 'canonical')]
        [string]$Mode = '',

        [Parameter(Mandatory = $false)]
        [Nullable[int]]$Seed = $null,

        [Parameter(Mandatory = $false)]
        [string]$Salt = ''
    )

    $list = @($Items)
    if ($list.Count -le 1) {
        return ,$list
    }

    $effMode = if (-not [string]::IsNullOrWhiteSpace($Mode)) {
        $Mode.ToLowerInvariant()
    }
    elseif (-not [string]::IsNullOrWhiteSpace($env:AGY_TEST_ORDER)) {
        $envMode = $env:AGY_TEST_ORDER.Trim().ToLowerInvariant()
        if ($envMode -notin @('shuffle', 'reverse', 'canonical')) {
            throw "Invalid AGY_TEST_ORDER '$($env:AGY_TEST_ORDER)'."
        }
        $envMode
    }
    else {
        'shuffle'
    }

    if ($effMode -eq 'canonical') {
        return ,$list
    }

    if ($effMode -eq 'reverse') {
        $rev = @($list.Clone())
        [System.Array]::Reverse($rev)
        return ,$rev
    }

    $effSeed = if ($null -ne $Seed) {
        if ([int]$Seed -lt 1) { throw "Seed must be a positive Int32." }
        [int]$Seed
    }
    elseif (-not [string]::IsNullOrWhiteSpace($env:AGY_TEST_SEED)) {
        $parsed = 0
        if (-not [int]::TryParse($env:AGY_TEST_SEED.Trim(), [ref]$parsed) -or $parsed -lt 1) {
            throw "Invalid AGY_TEST_SEED '$($env:AGY_TEST_SEED)'."
        }
        $parsed
    }
    else {
        New-AgyTestCryptoPositiveInt32
    }

    $arr = @($list.Clone())
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        for ($i = $arr.Length - 1; $i -gt 0; $i--) {
            $tokenBytes = [System.Text.Encoding]::UTF8.GetBytes("${effSeed}:${Salt}:${i}")
            $hashBytes = $sha.ComputeHash($tokenBytes)
            $randVal = [System.BitConverter]::ToUInt32($hashBytes, 0)
            $j = [int]($randVal % [uint32]($i + 1))
            $tmp = $arr[$i]
            $arr[$i] = $arr[$j]
            $arr[$j] = $tmp
        }
    }
    finally {
        $sha.Dispose()
    }

    return ,$arr
}

function Invoke-OrderedTestCases {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [AllowEmptyCollection()]
        [object[]]$Cases,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [ValidateSet('', 'shuffle', 'reverse', 'canonical')]
        [string]$Mode = '',

        [Parameter(Mandatory = $false)]
        [Nullable[int]]$Seed = $null,

        [Parameter(Mandatory = $false)]
        [string]$Salt = '',

        [Parameter(Mandatory = $false)]
        [AllowNull()]
        [scriptblock]$InvokeCase = $null
    )

    $ordered = Get-OrderedTestItems -Items $Cases -Mode $Mode -Seed $Seed -Salt $Salt
    foreach ($caseItem in $ordered) {
        if ($null -ne $InvokeCase) {
            & $InvokeCase $caseItem
        }
        elseif ($caseItem -is [scriptblock]) {
            & $caseItem
        }
        else {
            $body = Get-AgyTestJsonPropertyValue $caseItem 'Body' $null
            if ($null -eq $body) { $body = Get-AgyTestJsonPropertyValue $caseItem 'ScriptBlock' $null }
            if ($null -eq $body) { $body = Get-AgyTestJsonPropertyValue $caseItem 'Action' $null }
            if ($null -eq $body -or (-not ($body -is [scriptblock]))) {
                $caseName = [string](Get-AgyTestJsonPropertyValue $caseItem 'Name' '<unnamed>')
                throw "Test case '$caseName' does not define a Body scriptblock."
            }
            & $body
        }
    }
}

function Write-PerfBudgetSummary {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [object[]]$Results,

        [Parameter(Mandatory = $false)]
        [double]$TotalBudgetSeconds = 180.0,

        [Parameter(Mandatory = $false)]
        [double]$SuiteBudgetSeconds = 30.0,

        [Parameter(Mandatory = $false)]
        [double]$TotalElapsedSeconds = -1.0,

        [Parameter(Mandatory = $false)]
        [string]$JsonReport = '',

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [ValidateSet('', 'shuffle', 'reverse', 'canonical')]
        [string]$OrderMode = '',

        [Parameter(Mandatory = $false)]
        [Nullable[int]]$OrderSeed = $null,

        [Parameter(Mandatory = $false)]
        [switch]$QuietPass
    )

    $normalized = @(
        foreach ($r in $Results) {
            if ($null -eq $r) { continue }
            $name = if ($r.PSObject.Properties['Name']) { [string]$r.Name } elseif ($r.PSObject.Properties['Suite']) { [string]$r.Suite } else { 'Unknown' }
            $status = if ($r.PSObject.Properties['Status']) { [string]$r.Status } else { 'PASS' }
            $elapsed = if ($r.PSObject.Properties['ElapsedSeconds']) { [double]$r.ElapsedSeconds } else { 0.0 }
            $details = if ($r.PSObject.Properties['Details']) { [string]$r.Details } else { '' }
            $passed = if ($r.PSObject.Properties['Passed']) { [int]$r.Passed } else { $(if ($status -eq 'PASS') { 1 } else { 0 }) }
            $failed = if ($r.PSObject.Properties['Failed']) { [int]$r.Failed } else { $(if ($status -eq 'FAIL') { 1 } else { 0 }) }
            $skipped = if ($r.PSObject.Properties['Skipped']) { [int]$r.Skipped } else { $(if ($status -eq 'SKIP') { 1 } else { 0 }) }

            [pscustomobject]@{
                Name           = $name
                Status         = $status
                ElapsedSeconds = [math]::Round($elapsed, 3)
                Details        = $details
                Passed         = $passed
                Failed         = $failed
                Skipped        = $skipped
            }
        }
    )

    $sorted = @($normalized | Sort-Object ElapsedSeconds -Descending)
    $sumElapsed = 0.0
    $totalPassed = 0
    $totalFailed = 0
    $totalSkipped = 0
    $slowSuites = New-Object System.Collections.Generic.List[object]

    foreach ($item in $sorted) {
        $sumElapsed += $item.ElapsedSeconds
        $totalPassed += $item.Passed
        $totalFailed += $item.Failed
        $totalSkipped += $item.Skipped
        if ($item.ElapsedSeconds -gt $SuiteBudgetSeconds) {
            $slowSuites.Add($item)
        }
    }

    $wallSeconds = if ($TotalElapsedSeconds -ge 0.0) { [math]::Round($TotalElapsedSeconds, 3) } else { [math]::Round($sumElapsed, 3) }
    $totalBreached = $wallSeconds -gt $TotalBudgetSeconds
    $budgetBreached = $totalBreached -or ($slowSuites.Count -gt 0)

    $effOrderMode = if (-not [string]::IsNullOrWhiteSpace($OrderMode)) {
        $OrderMode.ToLowerInvariant()
    }
    elseif (-not [string]::IsNullOrWhiteSpace($env:AGY_TEST_ORDER)) {
        $env:AGY_TEST_ORDER.Trim().ToLowerInvariant()
    }
    else {
        $null
    }

    $effOrderSeed = if ($null -ne $OrderSeed) {
        [int]$OrderSeed
    }
    elseif (-not [string]::IsNullOrWhiteSpace($env:AGY_TEST_SEED)) {
        $parsedSeed = 0
        if ([int]::TryParse($env:AGY_TEST_SEED.Trim(), [ref]$parsedSeed) -and $parsedSeed -ge 1) {
            $parsedSeed
        }
        else {
            $null
        }
    }
    else {
        $null
    }

    if (-not $QuietPass -or $totalFailed -gt 0 -or $budgetBreached) {
        Write-Host ''
        Write-Host '=== Sub-Suite Timing Summary (Slowest-First) ===' -ForegroundColor Cyan
        Write-Host ('{0,-32} {1,-8} {2,10}  {3}' -f 'Sub-Suite', 'Status', 'Elapsed(s)', 'Details')
        Write-Host ('{0,-32} {1,-8} {2,10}  {3}' -f ('-' * 32), ('-' * 8), ('-' * 10), ('-' * 24))
        foreach ($row in $sorted) {
            $color = switch ($row.Status) {
                'FAIL' { 'Red' }
                'SKIP' { 'Yellow' }
                default { if ($row.ElapsedSeconds -gt $SuiteBudgetSeconds) { 'Yellow' } else { 'Gray' } }
            }
            Write-Host ('{0,-32} {1,-8} {2,10:F2}  {3}' -f $row.Name, $row.Status, $row.ElapsedSeconds, $row.Details) -ForegroundColor $color
        }
        Write-Host ('Total wall time: {0:F2}s (budget <= {1:F0}s) | Passed: {2} | Failed: {3} | Skipped: {4}' -f $wallSeconds, $TotalBudgetSeconds, $totalPassed, $totalFailed, $totalSkipped) -ForegroundColor Cyan
    }

    if ($slowSuites.Count -gt 0) {
        $offenders = ($slowSuites | ForEach-Object { "$($_.Name) ($('{0:F2}' -f $_.ElapsedSeconds)s)" }) -join ', '
        Write-Warning "[PERF-BUDGET] Sub-suite(s) exceeded ${SuiteBudgetSeconds}s budget: $offenders"
    }
    if ($totalBreached) {
        Write-Warning "[PERF-BUDGET] Total run time ($('{0:F2}' -f $wallSeconds)s) exceeded ${TotalBudgetSeconds}s budget."
    }

    if (-not [string]::IsNullOrWhiteSpace($JsonReport)) {
        $reportFull = [System.IO.Path]::GetFullPath($JsonReport)
        $reportParent = [System.IO.Path]::GetDirectoryName($reportFull)
        if (-not [string]::IsNullOrWhiteSpace($reportParent) -and -not [System.IO.Directory]::Exists($reportParent)) {
            [void][System.IO.Directory]::CreateDirectory($reportParent)
        }
        $payload = [ordered]@{
            totalElapsedSeconds = $wallSeconds
            totalBudgetSeconds  = $TotalBudgetSeconds
            suiteBudgetSeconds  = $SuiteBudgetSeconds
            budgetBreached      = $budgetBreached
            totalPassed         = $totalPassed
            totalFailed         = $totalFailed
            totalSkipped        = $totalSkipped
            orderMode           = $effOrderMode
            orderSeed           = $effOrderSeed
            suites              = @($sorted)
        }
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        [System.IO.File]::WriteAllText($reportFull, ($payload | ConvertTo-Json -Depth 6) + "`n", $utf8NoBom)
    }

    return [pscustomobject]@{
        TotalElapsedSeconds = $wallSeconds
        BudgetBreached      = $budgetBreached
        SlowSuites          = @($slowSuites.ToArray())
        TotalPassed         = $totalPassed
        TotalFailed         = $totalFailed
        TotalSkipped        = $totalSkipped
        OrderMode           = $effOrderMode
        OrderSeed           = $effOrderSeed
    }
}
