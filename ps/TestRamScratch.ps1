#Requires -Version 5.1
<#
.SYNOPSIS
    Shared CRB RAMDisk test-scratch, process-verified and pin lock management.
#>

Set-StrictMode -Version Latest

. (Join-Path $PSScriptRoot 'SafeDelete.ps1')

$script:FileAtomicPath = Join-Path $PSScriptRoot 'FileAtomic.ps1'
if ((-not (Get-Command 'Write-FileAtomicUtf8' -ErrorAction SilentlyContinue)) -and [System.IO.File]::Exists($script:FileAtomicPath)) {
    . $script:FileAtomicPath
}

$script:ProcessLivenessPath = Join-Path $PSScriptRoot 'ProcessLiveness.ps1'
if ((-not (Get-Command 'Get-AgyProcessLiveness' -ErrorAction SilentlyContinue)) -and [System.IO.File]::Exists($script:ProcessLivenessPath)) {
    . $script:ProcessLivenessPath
}

$script:VmMemoryWarmupPath = Join-Path $PSScriptRoot 'VmMemoryWarmup.ps1'
if ((-not (Test-Path -LiteralPath 'Function:\local:Invoke-VmMemoryWarmup')) -and [System.IO.File]::Exists($script:VmMemoryWarmupPath)) {
    . $script:VmMemoryWarmupPath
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

function Get-AgyTestUserTestsDir {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$RamDiskRoot,
        [AllowEmptyString()][AllowNull()][string]$Username = '',
        [AllowEmptyString()][AllowNull()][string]$UserSid = ''
    )

    $normRam = [System.IO.Path]::GetFullPath($RamDiskRoot).TrimEnd('\', '/')
    if ($normRam -match '^[A-Za-z]:$') { $normRam = "$normRam\" }
    $keyParams = @{}
    if ($PSBoundParameters.ContainsKey('Username')) { $keyParams['Username'] = $Username }
    if ($PSBoundParameters.ContainsKey('UserSid')) { $keyParams['UserSid'] = $UserSid }
    $userKey = Get-AgyTestSanitizedUserKey @keyParams
    return (Join-Path (Join-Path $normRam 'tests') $userKey)
}

function Get-AgyTestLocksDir {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$RamDiskRoot
    )

    $normRam = [System.IO.Path]::GetFullPath($RamDiskRoot).TrimEnd('\', '/')
    if ($normRam -match '^[A-Za-z]:$') { $normRam = "$normRam\" }
    return (Join-Path (Join-Path $normRam 'tests') '.locks')
}

function Get-AgyTestSanitizedProjectName {
    [CmdletBinding()]
    param(
        [AllowEmptyString()][AllowNull()][string]$ProjectName = ''
    )

    $raw = if ([string]::IsNullOrWhiteSpace($ProjectName)) {
        $loc = Get-Location
        $locPath = if (($null -ne $loc) -and (-not [string]::IsNullOrWhiteSpace($loc.ProviderPath))) {
            $loc.ProviderPath
        }
        elseif ($null -ne $loc) {
            $loc.Path
        }
        else {
            ''
        }
        if ([string]::IsNullOrWhiteSpace($locPath)) { '' } else { Split-Path -Leaf $locPath }
    }
    else {
        $ProjectName
    }
    if ([string]::IsNullOrWhiteSpace($raw)) {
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
    try {
        $attrs = [System.IO.File]::GetAttributes($Path)
        if (($attrs -band [System.IO.FileAttributes]::Directory) -eq 0) {
            return $false
        }
        if (($attrs -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
            return $false
        }
        return $true
    }
    catch {
        return $false
    }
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

function Resolve-AgyTestLowSpaceWarnPct {
    [CmdletBinding()]
    param(
        [AllowNull()][object]$BuildConfig,
        [Parameter(Mandatory = $false)][int]$DefaultPct = 10
    )

    $fallback = [Math]::Min(20, [Math]::Max(5, $DefaultPct))
    $rawPct = Get-AgyTestJsonPropertyValue $BuildConfig 'lowSpaceWarnPct' $null
    if ($null -ne $rawPct -and ($rawPct -is [ValueType]) -and -not ($rawPct -is [bool]) -and -not ($rawPct -is [char])) {
        try {
            $dblVal = [double]$rawPct
            if (-not [double]::IsNaN($dblVal) -and -not [double]::IsInfinity($dblVal) -and $dblVal -ge 5 -and $dblVal -le 20) {
                $intVal = [int]$dblVal
                if ([double]$intVal -eq $dblVal) {
                    return $intVal
                }
            }
        }
        catch {}
    }
    return $fallback
}

function Read-AgyTestLowSpaceWarnPctFromConfigFile {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$ConfigPath,
        [Parameter(Mandatory = $false)][int]$DefaultPct = 10
    )

    $fallback = [Math]::Min(20, [Math]::Max(5, $DefaultPct))
    if (-not [System.IO.File]::Exists($ConfigPath)) {
        return $fallback
    }
    try {
        $utf8Strict = New-Object System.Text.UTF8Encoding($false, $true)
        $raw = [System.IO.File]::ReadAllText($ConfigPath, $utf8Strict)
        if ([string]::IsNullOrWhiteSpace($raw)) {
            return $fallback
        }
        $cfg = $raw | ConvertFrom-Json
        if ($null -eq $cfg) {
            return $fallback
        }
        $bld = Get-AgyTestJsonPropertyValue $cfg 'build' $null
        return (Resolve-AgyTestLowSpaceWarnPct -BuildConfig $bld -DefaultPct $fallback)
    }
    catch {}
    return $fallback
}

function Resolve-AgyTestVmWarmupSettings {
    [CmdletBinding()]
    param(
        [AllowNull()][object]$BuildConfig,
        [Parameter(Mandatory = $false)][bool]$HasBuildObject = $false
    )

    $enabled = $true
    $rawEnabled = Get-AgyTestJsonPropertyValue $BuildConfig 'vmWarmupEnabled' $null
    if ($rawEnabled -is [bool]) {
        $enabled = [bool]$rawEnabled
    }

    $defaultMinMB = if ($HasBuildObject) { 512 } else { 256 }
    $minMB = $defaultMinMB

    $rawMin = Get-AgyTestJsonPropertyValue $BuildConfig 'vmWarmupMinMB' $null
    $parsedMin = $null
    if ($null -ne $rawMin -and ($rawMin -is [ValueType]) -and -not ($rawMin -is [bool]) -and -not ($rawMin -is [char])) {
        try {
            $dblVal = [double]$rawMin
            if (-not [double]::IsNaN($dblVal) -and -not [double]::IsInfinity($dblVal)) {
                $intVal = [int]$dblVal
                if ([double]$intVal -eq $dblVal) {
                    $parsedMin = $intVal
                }
            }
        }
        catch {}
    }

    if ($null -ne $parsedMin) {
        $minMB = [Math]::Min(65536, [Math]::Max(256, $parsedMin))
    }
    else {
        $rawTrigger = Get-AgyTestJsonPropertyValue $BuildConfig 'vmWarmupTriggerMB' $null
        $parsedTrigger = $null
        if ($null -ne $rawTrigger -and ($rawTrigger -is [ValueType]) -and -not ($rawTrigger -is [bool]) -and -not ($rawTrigger -is [char])) {
            try {
                $dblTrig = [double]$rawTrigger
                if (-not [double]::IsNaN($dblTrig) -and -not [double]::IsInfinity($dblTrig)) {
                    $intTrig = [int]$dblTrig
                    if ([double]$intTrig -eq $dblTrig) {
                        $parsedTrigger = $intTrig
                    }
                }
            }
            catch {}
        }
        if ($null -ne $parsedTrigger) {
            $minMB = [Math]::Min(65536, [Math]::Max(256, $parsedTrigger))
        }
    }

    return [pscustomobject]@{
        VmWarmupEnabled = $enabled
        VmWarmupMinMB   = [int]$minMB
    }
}

function Read-AgyTestVmWarmupSettingsFromConfigFile {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$ConfigPath
    )

    if (-not [System.IO.File]::Exists($ConfigPath)) {
        return (Resolve-AgyTestVmWarmupSettings -BuildConfig $null -HasBuildObject:$false)
    }
    try {
        $utf8Strict = New-Object System.Text.UTF8Encoding($false, $true)
        $raw = [System.IO.File]::ReadAllText($ConfigPath, $utf8Strict)
        if ([string]::IsNullOrWhiteSpace($raw)) {
            return (Resolve-AgyTestVmWarmupSettings -BuildConfig $null -HasBuildObject:$false)
        }
        $cfg = $raw | ConvertFrom-Json
        if ($null -eq $cfg) {
            return (Resolve-AgyTestVmWarmupSettings -BuildConfig $null -HasBuildObject:$false)
        }
        $bld = Get-AgyTestJsonPropertyValue $cfg 'build' $null
        $hasBuildObj = ($null -ne $bld) -and (($bld -is [System.Collections.IDictionary]) -or ($bld -is [System.Management.Automation.PSCustomObject]))
        return (Resolve-AgyTestVmWarmupSettings -BuildConfig $bld -HasBuildObject:$hasBuildObj)
    }
    catch {}
    return (Resolve-AgyTestVmWarmupSettings -BuildConfig $null -HasBuildObject:$false)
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
    $hasBuildObj = ($null -ne $bld) -and (($bld -is [System.Collections.IDictionary]) -or ($bld -is [System.Management.Automation.PSCustomObject]))
    $rawSub = Get-AgyTestJsonPropertyValue $bld 'rootSubfolder' ''
    if ($null -ne $rawSub -and -not ($rawSub -is [string])) {
        return $null
    }
    $sub = Resolve-AgyTestSafeRootSubfolder -RootSubfolder ([string]$rawSub)
    $driveRoot = "${driveUpper}:\"
    $ramRoot = if ([string]::IsNullOrEmpty($sub)) { $driveRoot } else { Join-Path $driveRoot $sub }
    $minFreePct = Resolve-AgyTestLowSpaceWarnPct -BuildConfig $bld
    $warmupSettings = Resolve-AgyTestVmWarmupSettings -BuildConfig $bld -HasBuildObject:$hasBuildObj

    return [pscustomobject]@{
        DriveRoot       = $driveRoot
        RamRoot         = $ramRoot
        MinFreePct      = $minFreePct
        VmWarmupEnabled = $warmupSettings.VmWarmupEnabled
        VmWarmupMinMB   = $warmupSettings.VmWarmupMinMB
    }
}

function Send-AgyCrbIpcNotify {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$DataDir,
        [Parameter(Mandatory = $true)][string]$EventName,
        [Parameter(Mandatory = $false)][hashtable]$Payload = @{},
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

        $bodyObj = [ordered]@{ event = $EventName }
        if ($null -ne $Payload) {
            foreach ($k in $Payload.Keys) {
                if ([string]$k -ne 'event') {
                    $bodyObj[[string]$k] = $Payload[$k]
                }
            }
        }
        $bodyJson = $bodyObj | ConvertTo-Json -Depth 4 -Compress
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

function Send-AgyTestIpcNotify {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$DataDir,
        [Parameter(Mandatory = $true)][string]$Project,
        [Parameter(Mandatory = $true)][ValidateSet('active', 'idle')][string]$State,
        [Parameter(Mandatory = $false)][int]$TimeoutMs = 200
    )

    return (Send-AgyCrbIpcNotify `
        -DataDir $DataDir `
        -EventName 'test-lock-change' `
        -Payload @{ project = $Project; state = $State } `
        -TimeoutMs $TimeoutMs)
}

function Test-AgyTestSafeRunDirSegment {
    [CmdletBinding()]
    param(
        [AllowNull()][AllowEmptyString()][string]$RunDir
    )

    if ([string]::IsNullOrWhiteSpace($RunDir)) {
        return $false
    }
    if ($RunDir.Trim() -ne $RunDir) {
        return $false
    }
    if ($RunDir.Contains('\') -or $RunDir.Contains('/') -or $RunDir.Contains(':') -or $RunDir.Contains('..')) {
        return $false
    }
    if ($RunDir -match '^\.+$') {
        return $false
    }
    if ($RunDir -match '[\x00-\x1F<>:"|?*]' -or $RunDir.EndsWith('.')) {
        return $false
    }
    $baseName = ($RunDir.Split('.', 2))[0]
    if ($baseName -imatch '^(?:con|prn|aux|nul|com[1-9]|lpt[1-9])$') {
        return $false
    }
    return $true
}

function Get-AgyTestLocksSnapshot {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$LocksDir,
        [Parameter(Mandatory = $false)][AllowEmptyString()][AllowNull()][string]$UserTestsDir = ''
    )

    $liveLocks = New-Object System.Collections.Generic.List[object]
    $deadLockFiles = New-Object System.Collections.Generic.List[string]
    $hasUnresolvedTestLocks = $false

    $trimmedUserTestsDir = if ([string]::IsNullOrWhiteSpace($UserTestsDir)) { '' } else { $UserTestsDir.Trim().TrimEnd('\', '/') }
    $targetUserKey = if (-not [string]::IsNullOrWhiteSpace($trimmedUserTestsDir)) { [System.IO.Path]::GetFileName($trimmedUserTestsDir) } else { '' }
    $hasUserTestsDir = (-not [string]::IsNullOrWhiteSpace($trimmedUserTestsDir)) -and (-not [string]::IsNullOrWhiteSpace($targetUserKey))

    if (-not (Test-AgyTestDirectoryNonReparse -Path $LocksDir -RequireExists)) {
        return [pscustomobject]@{
            LiveLocks              = @()
            DeadLockFiles          = @()
            HasUnresolvedTestLocks = $false
        }
    }

    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    $locksDirInfo = New-Object System.IO.DirectoryInfo($LocksDir)
    $files = @()
    try {
        $files = @($locksDirInfo.GetFiles('*.json'))
    }
    catch {
        return [pscustomobject]@{
            LiveLocks              = @()
            DeadLockFiles          = @()
            HasUnresolvedTestLocks = $true
        }
    }

    foreach ($file in $files) {
        if ($file.Name -match '\.tmp\.') {
            continue
        }
        if (($file.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
            continue
        }

        if ($file.Name.StartsWith('pin-', [System.StringComparison]::OrdinalIgnoreCase)) {
            if (-not ($file.Name -cmatch '^pin-([a-z0-9._-]+)-([0-9a-f]{8})\.json$')) {
                $hasUnresolvedTestLocks = $true
                continue
            }
            $fnUserKey = $Matches[1]
            $fnHash8 = $Matches[2]

            $pinUserKey = $null
            $pinRunDir = $null
            $pinProject = $null
            $pinPinnedAt = $null
            $pinValid = $false

            try {
                $rawPin = [System.IO.File]::ReadAllText($file.FullName, $utf8NoBom)
                if (-not [string]::IsNullOrWhiteSpace($rawPin)) {
                    $pinObj = $rawPin | ConvertFrom-Json
                    if ($null -ne $pinObj) {
                        $kindVal = Get-AgyTestJsonPropertyValue $pinObj 'kind' $null
                        $ukVal = Get-AgyTestJsonPropertyValue $pinObj 'userKey' $null
                        $rdVal = Get-AgyTestJsonPropertyValue $pinObj 'runDir' $null
                        if (($kindVal -is [string]) -and ($kindVal -ceq 'pin') -and
                            ($ukVal -is [string]) -and (-not [string]::IsNullOrWhiteSpace($ukVal)) -and
                            ($rdVal -is [string]) -and (-not [string]::IsNullOrWhiteSpace($rdVal))) {
                            $pinUserKey = $ukVal
                            $pinRunDir = $rdVal
                            if (($pinUserKey -ceq $fnUserKey) -and (Test-AgyTestSafeRunDirSegment -RunDir $pinRunDir)) {
                                $sha = [System.Security.Cryptography.SHA256]::Create()
                                try {
                                    $hashBytes = $sha.ComputeHash($utf8NoBom.GetBytes($pinRunDir.ToLowerInvariant()))
                                    $computedHash8 = ([BitConverter]::ToString($hashBytes)).Replace('-', '').Substring(0, 8).ToLowerInvariant()
                                }
                                finally {
                                    $sha.Dispose()
                                }
                                if ($computedHash8 -ceq $fnHash8) {
                                    $projVal = Get-AgyTestJsonPropertyValue $pinObj 'project' $null
                                    if ($projVal -is [string] -and (-not [string]::IsNullOrWhiteSpace($projVal))) {
                                        $pinProject = $projVal
                                    }
                                    $paVal = Get-AgyTestJsonPropertyValue $pinObj 'pinnedAt' $null
                                    if ($paVal -is [DateTime]) {
                                        $pinPinnedAt = $paVal.ToUniversalTime().ToString('o', [System.Globalization.CultureInfo]::InvariantCulture)
                                    }
                                    elseif ($paVal -is [string] -and (-not [string]::IsNullOrWhiteSpace($paVal))) {
                                        $pinPinnedAt = $paVal
                                    }
                                    $pinValid = $true
                                }
                            }
                        }
                    }
                }
            }
            catch {
                $pinValid = $false
            }

            if (-not $pinValid) {
                $hasUnresolvedTestLocks = $true
                continue
            }

            $isPinAlive = $true
            if ($hasUserTestsDir -and ($pinUserKey -ieq $targetUserKey)) {
                try {
                    $userDirAttrs = [System.IO.File]::GetAttributes($trimmedUserTestsDir)
                    if ((($userDirAttrs -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) -or
                        (($userDirAttrs -band [System.IO.FileAttributes]::Directory) -eq 0)) {
                        $isPinAlive = $true
                    }
                    else {
                        $targetPath = Join-Path $trimmedUserTestsDir $pinRunDir
                        try {
                            $null = [System.IO.File]::GetAttributes($targetPath)
                            $isPinAlive = $true
                        }
                        catch [System.IO.FileNotFoundException], [System.IO.DirectoryNotFoundException] {
                            $isPinAlive = $false
                        }
                        catch [System.UnauthorizedAccessException] {
                            $isPinAlive = $true
                        }
                        catch {
                            $isPinAlive = $true
                        }
                    }
                }
                catch [System.IO.FileNotFoundException], [System.IO.DirectoryNotFoundException] {
                    $isPinAlive = $false
                }
                catch [System.UnauthorizedAccessException] {
                    $isPinAlive = $true
                }
                catch {
                    $isPinAlive = $true
                }
            }

            if ($isPinAlive) {
                $liveLocks.Add([pscustomobject]@{
                    LockPath         = $file.FullName
                    FileName         = $file.Name
                    Pid              = $null
                    StartFileTimeUtc = $null
                    Kind             = 'pin'
                    Nonce            = $null
                    Project          = $pinProject
                    UserKey          = $pinUserKey
                    RunDir           = $pinRunDir
                    StartedAt        = $null
                    Pinned           = $true
                    PinnedAt         = $pinPinnedAt
                    Unverified       = $false
                })
            }
            else {
                $deadLockFiles.Add($file.FullName)
            }
            continue
        }

        $lockPid = 0
        $lockStartFt = $null
        $lockKind = 'test'
        $lockNonce = $null
        $lockProject = $null
        $lockUserKey = $null
        $lockRunDir = $null
        $lockStartedAt = $null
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
                        $kVal = Get-AgyTestJsonPropertyValue $obj 'kind' 'test'
                        if (-not [string]::IsNullOrWhiteSpace([string]$kVal)) { $lockKind = [string]$kVal }
                        $nVal = Get-AgyTestJsonPropertyValue $obj 'nonce' $null
                        if (-not [string]::IsNullOrWhiteSpace([string]$nVal)) { $lockNonce = [string]$nVal }
                        $projVal = Get-AgyTestJsonPropertyValue $obj 'project' $null
                        if (-not [string]::IsNullOrWhiteSpace([string]$projVal)) { $lockProject = [string]$projVal }
                        $ukVal = Get-AgyTestJsonPropertyValue $obj 'userKey' $null
                        if (-not [string]::IsNullOrWhiteSpace([string]$ukVal)) { $lockUserKey = [string]$ukVal }
                        $rdVal = Get-AgyTestJsonPropertyValue $obj 'runDir' $null
                        if (-not [string]::IsNullOrWhiteSpace([string]$rdVal)) { $lockRunDir = [string]$rdVal }
                        $lockStartedAt = Get-AgyTestJsonPropertyValue $obj 'startedAt' $null
                        $parsedOk = $true
                    }
                }
            }
        }
        catch {
            $parsedOk = $false
        }

        if (-not $parsedOk) {
            if ($file.Name -match '^(\d+)-(\d+)-(build|shell|test)-([0-9a-f]{8})\.json$') {
                try {
                    $lockPid = [int]$Matches[1]
                    $lockStartFt = [string]$Matches[2]
                    $lockKind = [string]$Matches[3]
                    $lockNonce = [string]$Matches[4]
                    $lockRunDir = $null
                }
                catch {
                    $hasUnresolvedTestLocks = $true
                    continue
                }
            }
            elseif ($file.Name -match '^(\d+)-(\d+)\.json$') {
                try {
                    $lockPid = [int]$Matches[1]
                    $lockStartFt = [string]$Matches[2]
                    $lockRunDir = $null
                }
                catch {
                    $hasUnresolvedTestLocks = $true
                    continue
                }
            }
            else {
                $hasUnresolvedTestLocks = $true
                continue
            }
        }

        # Fail closed on invalid/corrupt pid or non-numeric startFileTimeUtc: never auto-prune
        if ($lockPid -le 0 -or [string]::IsNullOrWhiteSpace($lockStartFt) -or ($lockStartFt -notmatch '^\d+$')) {
            $hasUnresolvedTestLocks = $true
            continue
        }

        $procInfo = Get-AgyProcessLiveness -ProcessId $lockPid
        $isAlive = $false
        $isUnverified = $false
        if ($procInfo.Alive) {
            if ($procInfo.Unverified -or [string]::IsNullOrWhiteSpace($procInfo.StartFileTimeUtc)) {
                $isAlive = $true
                $isUnverified = $true
            }
            elseif ($procInfo.StartFileTimeUtc -ceq $lockStartFt) {
                $isAlive = $true
            }
        }

        if ($isAlive) {
            if ([string]::IsNullOrWhiteSpace($lockRunDir)) {
                $hasUnresolvedTestLocks = $true
            }
            $liveLocks.Add([pscustomobject]@{
                LockPath         = $file.FullName
                FileName         = $file.Name
                Pid              = $lockPid
                StartFileTimeUtc = $lockStartFt
                Kind             = $lockKind
                Nonce            = $lockNonce
                Project          = $lockProject
                UserKey          = $lockUserKey
                RunDir           = $lockRunDir
                StartedAt        = $lockStartedAt
                Pinned           = $false
                PinnedAt         = $null
                Unverified       = $isUnverified
            })
        }
        else {
            $deadLockFiles.Add($file.FullName)
        }
    }

    return [pscustomobject]@{
        LiveLocks              = $liveLocks.ToArray()
        DeadLockFiles          = $deadLockFiles.ToArray()
        HasUnresolvedTestLocks = $hasUnresolvedTestLocks
    }
}

function Resolve-AgyTestRamTarget {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)][int]$MinFreeMB = 0,
        [Parameter(Mandatory = $false)][int]$MinFreePct = 10,
        [AllowEmptyString()][AllowNull()][string]$RamDiskRoot = ''
    )

    $crbDataDir = Resolve-AgyTestCrbDataDir
    $isOverride = $false
    $ramRoot = $null
    $driveRoot = $null
    $configPath = Join-Path $crbDataDir 'config.json'
    $effectivePct = [Math]::Min(20, [Math]::Max(5, $MinFreePct))
    $vmWarmupEnabled = $true
    $vmWarmupMinMB = 256

    if (-not [string]::IsNullOrWhiteSpace($RamDiskRoot)) {
        $isOverride = $true
        $normRam = [System.IO.Path]::GetFullPath($RamDiskRoot.Trim()).TrimEnd('\', '/')
        if ($normRam -match '^([A-Za-z]):$') {
            $driveUpper = $Matches[1].ToUpperInvariant()
            $normRam = "${driveUpper}:\"
            $driveRoot = $normRam
        }
        elseif ($normRam -match '^([A-Za-z]):\\') {
            $driveUpper = $Matches[1].ToUpperInvariant()
            $driveRoot = "${driveUpper}:\"
        }
        else {
            return [pscustomobject]@{ Available = $false; BlockingReason = 'ramroot-invalid' }
        }
        if ($driveRoot.StartsWith('C:', [System.StringComparison]::OrdinalIgnoreCase)) {
            return [pscustomobject]@{ Available = $false; BlockingReason = 'crb-drive-c-forbidden' }
        }
        $ramRoot = $normRam
        if (-not $PSBoundParameters.ContainsKey('MinFreePct')) {
            $effectivePct = Read-AgyTestLowSpaceWarnPctFromConfigFile -ConfigPath $configPath -DefaultPct 10
        }
        $warmupSettings = Read-AgyTestVmWarmupSettingsFromConfigFile -ConfigPath $configPath
        $vmWarmupEnabled = [bool]$warmupSettings.VmWarmupEnabled
        $vmWarmupMinMB = [int]$warmupSettings.VmWarmupMinMB
    }
    else {
        $resolvedCfg = Resolve-AgyTestActiveRamRootFromConfig -ConfigPath $configPath
        if ($null -eq $resolvedCfg) {
            return [pscustomobject]@{ Available = $false; BlockingReason = 'crb-inactive-or-missing' }
        }
        $ramRoot = $resolvedCfg.RamRoot
        $driveRoot = $resolvedCfg.DriveRoot
        if (-not $PSBoundParameters.ContainsKey('MinFreePct')) {
            $effectivePct = [Math]::Min(20, [Math]::Max(5, [int]$resolvedCfg.MinFreePct))
        }
        $vmWarmupEnabled = [bool]$resolvedCfg.VmWarmupEnabled
        $vmWarmupMinMB = [int]$resolvedCfg.VmWarmupMinMB
    }

    if ([string]::IsNullOrWhiteSpace($ramRoot) -or (-not [System.IO.Directory]::Exists($ramRoot))) {
        return [pscustomobject]@{ Available = $false; BlockingReason = 'ramroot-missing' }
    }

    $driveInfo = New-Object System.IO.DriveInfo($driveRoot)
    if (-not $driveInfo.IsReady) {
        return [pscustomobject]@{ Available = $false; BlockingReason = 'drive-not-ready' }
    }

    $minFreeBytes = 0L
    if ($MinFreeMB -gt 0) {
        $minFreeBytes = [int64]$MinFreeMB * 1024L * 1024L
    }
    else {
        if ([int64]$driveInfo.TotalSize -le 0) {
            return [pscustomobject]@{ Available = $false; BlockingReason = 'low-free-space' }
        }
        $minFreeBytes = [int64][math]::Ceiling([double]$driveInfo.TotalSize * ($effectivePct / 100.0))
    }

    if ([int64]$driveInfo.AvailableFreeSpace -lt $minFreeBytes) {
        return [pscustomobject]@{ Available = $false; BlockingReason = 'low-free-space' }
    }

    $testsDir = Join-Path $ramRoot 'tests'
    if (-not (Test-AgyTestDirectoryNonReparse -Path $testsDir -RequireExists)) {
        return [pscustomobject]@{ Available = $false; BlockingReason = 'tests-dir-missing-or-reparse' }
    }

    $locksDir = Join-Path $testsDir '.locks'
    if (-not (Test-AgyTestDirectoryNonReparse -Path $locksDir -RequireExists)) {
        return [pscustomobject]@{ Available = $false; BlockingReason = 'locks-dir-missing-or-reparse' }
    }

    $userKey = Get-AgyTestSanitizedUserKey
    $userTestsDir = Join-Path $testsDir $userKey
    if (-not [System.IO.Directory]::Exists($userTestsDir)) {
        [void][System.IO.Directory]::CreateDirectory($userTestsDir)
    }
    if (-not (Test-AgyTestDirectoryNonReparse -Path $userTestsDir -RequireExists)) {
        return [pscustomobject]@{ Available = $false; BlockingReason = 'user-tests-dir-reparse' }
    }

    return [pscustomobject]@{
        Available       = $true
        IsOverride      = $isOverride
        BlockingReason  = $null
        CrbDataDir      = $crbDataDir
        RamRoot         = $ramRoot
        DriveRoot       = $driveRoot
        TestsDir        = $testsDir
        LocksDir        = $locksDir
        UserTestsDir    = $userTestsDir
        UserKey         = $userKey
        MinFreeBytes    = $minFreeBytes
        VmWarmupEnabled = $vmWarmupEnabled
        VmWarmupMinMB   = $vmWarmupMinMB
    }
}

function New-AgyTestRunLockAndDir {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][pscustomobject]$Target,
        [AllowEmptyString()][AllowNull()][string]$ProjectName = ''
    )

    $procInfo = Get-AgyProcessLiveness -ProcessId ([int]$PID)
    if (-not $procInfo.Alive -or $procInfo.Unverified -or [string]::IsNullOrWhiteSpace($procInfo.StartFileTimeUtc)) {
        return [pscustomobject]@{ Success = $false; FallbackReason = 'process-start-time-unavailable'; RunDir = $null; LockPath = $null; SafeProject = $null }
    }

    $startFt = [string]$procInfo.StartFileTimeUtc
    $safeProject = Get-AgyTestSanitizedProjectName -ProjectName $ProjectName
    $nonce8 = [Guid]::NewGuid().ToString('N').Substring(0, 8)
    $nonce6 = [Guid]::NewGuid().ToString('N').Substring(0, 6)
    $stamp = [DateTime]::UtcNow.ToString('yyyyMMdd-HHmmss', [System.Globalization.CultureInfo]::InvariantCulture)
    $runDirName = "$safeProject-$stamp-$nonce6"
    $runDir = Join-Path $Target.UserTestsDir $runDirName
    $lockPath = Join-Path $Target.LocksDir "$PID-$startFt-test-$nonce8.json"

    $lockPayload = ([ordered]@{
        pid              = [int]$PID
        startFileTimeUtc = $startFt
        kind             = 'test'
        nonce            = $nonce8
        project          = $safeProject
        userKey          = $Target.UserKey
        runDir           = $runDirName
        startedAt        = [DateTime]::UtcNow.ToString('o', [System.Globalization.CultureInfo]::InvariantCulture)
    }) | ConvertTo-Json -Depth 4

    Write-FileAtomicUtf8 -Path $lockPath -Content ($lockPayload + "`n")

    # Publish-then-check
    if ($Target.IsOverride) {
        if ((-not (Test-AgyTestDirectoryNonReparse -Path $Target.TestsDir -RequireExists)) -or
            (-not (Test-AgyTestDirectoryNonReparse -Path $Target.LocksDir -RequireExists))) {
            if ([System.IO.File]::Exists($lockPath)) { try { [System.IO.File]::Delete($lockPath) } catch {} }
            return [pscustomobject]@{ Success = $false; FallbackReason = 'ramroot-changed-after-lock'; RunDir = $null; LockPath = $null; SafeProject = $safeProject }
        }
    }
    else {
        $configPath = Join-Path $Target.CrbDataDir 'config.json'
        $postCfg = Resolve-AgyTestActiveRamRootFromConfig -ConfigPath $configPath
        if ($null -eq $postCfg -or (-not $postCfg.RamRoot.Equals($Target.RamRoot, [System.StringComparison]::OrdinalIgnoreCase))) {
            if ([System.IO.File]::Exists($lockPath)) { try { [System.IO.File]::Delete($lockPath) } catch {} }
            return [pscustomobject]@{ Success = $false; FallbackReason = 'config-changed-after-lock'; RunDir = $null; LockPath = $null; SafeProject = $safeProject }
        }
    }

    if (-not (Test-AgyTestDirectoryNonReparse -Path $Target.UserTestsDir -RequireExists)) {
        if ([System.IO.File]::Exists($lockPath)) { try { [System.IO.File]::Delete($lockPath) } catch {} }
        return [pscustomobject]@{ Success = $false; FallbackReason = 'user-tests-dir-became-reparse'; RunDir = $null; LockPath = $null; SafeProject = $safeProject }
    }

    [void][System.IO.Directory]::CreateDirectory($runDir)
    if (-not (Test-AgyTestDirectoryNonReparse -Path $runDir -RequireExists)) {
        if ([System.IO.File]::Exists($lockPath)) { try { [System.IO.File]::Delete($lockPath) } catch {} }
        throw "Created test run directory '$runDir' is a reparse point."
    }

    return [pscustomobject]@{
        Success        = $true
        FallbackReason = $null
        RunDir         = $runDir
        LockPath       = $lockPath
        SafeProject    = $safeProject
    }
}

function Enter-TestRamScratch {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)][AllowEmptyString()][AllowNull()][string]$ProjectName = '',
        [Parameter(Mandatory = $false)][ValidateRange(0, 1048576)][int]$MinFreeMB = 0,
        [Parameter(Mandatory = $false)][switch]$NoRamTemp,
        [Parameter(Mandatory = $false)][switch]$CiOnly,
        [Parameter(Mandatory = $false)][AllowEmptyString()][AllowNull()][string]$RamDiskRoot = '',
        [Parameter(Mandatory = $false)][switch]$Quiet,
        [Parameter(Mandatory = $true)][ValidateRange(0, 65536)][int]$EstimatedRamDiskMB,
        [Parameter(Mandatory = $false)][ValidateRange(0, 65536)][int]$AdditionalRamTargetMB = 128,
        [Parameter(Mandatory = $false)][ValidateRange(0, 65536)][int]$AdditionalRamMinMB = 128,
        [Parameter(Mandatory = $false)][switch]$SkipMemWarmup
    )

    $existingAgyFixed = [System.Environment]::GetEnvironmentVariable('AGY_TEST_FIXED_TEMP_DIR', 'Process')
    $existingCrbFixed = [System.Environment]::GetEnvironmentVariable('CRB_TEST_FIXED_TEMP_DIR', 'Process')
    $origTemp = if (-not [string]::IsNullOrWhiteSpace($env:TEMP)) { $env:TEMP } else { [System.IO.Path]::GetTempPath().TrimEnd('\') }
    $fixedAgyTemp = if (-not [string]::IsNullOrWhiteSpace($existingAgyFixed)) {
        $existingAgyFixed
    }
    elseif (-not [string]::IsNullOrWhiteSpace($existingCrbFixed)) {
        $existingCrbFixed
    }
    else {
        $origTemp
    }
    $fixedCrbTemp = if (-not [string]::IsNullOrWhiteSpace($existingCrbFixed)) { $existingCrbFixed } else { $fixedAgyTemp }

    if ($env:AGY_TEST_RAM_SCRATCH_ACTIVE -eq '1') {
        return [pscustomobject]@{
            Active          = $false
            Reentrant       = $true
            TempDir         = $env:TEMP
            FixedTempDir    = $fixedAgyTemp
            RunDir          = $null
            LockPath        = $null
            RamRoot         = $null
            UserTestsDir    = $null
            LocksDir        = $null
            CrbDataDir      = $null
            Project         = $null
            UserKey         = $null
            FallbackReason  = 'reentrant'
            SavedEnv        = $null
            WarmupShortfall = $false
            MinAcceptMB     = [Nullable[int]]$null
            TargetCommitMB  = [Nullable[int]]$null
            VmWarmupSeconds = 0.0
            VmWarmup        = $null
        }
    }

    $inactiveBase = {
        param(
            [string]$Reason,
            [Nullable[int]]$MinAccept = $null,
            [Nullable[int]]$TargetCommit = $null,
            [double]$WarmupSec = 0.0,
            [object]$WarmupObj = $null
        )
        [pscustomobject]@{
            Active          = $false
            Reentrant       = $false
            TempDir         = $origTemp
            FixedTempDir    = $fixedAgyTemp
            RunDir          = $null
            LockPath        = $null
            RamRoot         = $null
            UserTestsDir    = $null
            LocksDir        = $null
            CrbDataDir      = $null
            Project         = $null
            UserKey         = $null
            FallbackReason  = $Reason
            SavedEnv        = $null
            WarmupShortfall = $false
            MinAcceptMB     = $MinAccept
            TargetCommitMB  = $TargetCommit
            VmWarmupSeconds = $WarmupSec
            VmWarmup        = $WarmupObj
        }
    }

    if ($NoRamTemp -or $CiOnly -or $env:CI -eq 'true' -or $env:GITHUB_ACTIONS -eq 'true') {
        return (& $inactiveBase 'opted-out-or-ci')
    }

    $runDir = $null
    $lockPath = $null
    try {
        $target = Resolve-AgyTestRamTarget -MinFreeMB $MinFreeMB -RamDiskRoot $RamDiskRoot
        if (-not $target.Available) {
            return (& $inactiveBase $target.BlockingReason)
        }

        $volInfo = New-Object System.IO.DriveInfo($target.DriveRoot)
        $requiredVolumeFreeBytes = [math]::Max([int64]$target.MinFreeBytes, [int64]$EstimatedRamDiskMB * 1MB)
        if ((-not $volInfo.IsReady) -or ([int64]$volInfo.AvailableFreeSpace -lt $requiredVolumeFreeBytes)) {
            return (& $inactiveBase 'low-free-space')
        }

        $ramDynCliffMarginMB = 256
        $effMinAdditional = [math]::Min($AdditionalRamMinMB, $AdditionalRamTargetMB)
        [int]$minAcceptMB = [math]::Max([int]$target.VmWarmupMinMB, $EstimatedRamDiskMB + $effMinAdditional + $ramDynCliffMarginMB)
        [int]$targetCommitMB = [math]::Min(4096, [math]::Max(256, [math]::Max($minAcceptMB, $EstimatedRamDiskMB + $AdditionalRamTargetMB + $ramDynCliffMarginMB)))

        $vmWarmupRes = $null
        [double]$vmWarmupSeconds = 0.0
        $hasWarmupFn = (Test-Path -LiteralPath 'Function:\local:Invoke-VmMemoryWarmup') -or ($null -ne (Get-Command 'Invoke-VmMemoryWarmup' -ErrorAction SilentlyContinue))
        if ((-not $SkipMemWarmup) -and [bool]$target.VmWarmupEnabled -and $hasWarmupFn) {
            $warmupSw = [System.Diagnostics.Stopwatch]::StartNew()
            $vmWarmupRes = Invoke-VmMemoryWarmup -TargetMB $targetCommitMB -Quiet:$Quiet
            $warmupSw.Stop()
            $vmWarmupSeconds = [math]::Round($warmupSw.Elapsed.TotalSeconds, 3)
        }

        if (($null -ne $vmWarmupRes) -and ($null -ne $vmWarmupRes.PSObject.Properties['FinalFreeCommitMB']) -and ($null -ne $vmWarmupRes.FinalFreeCommitMB)) {
            [int64]$finalCommitMB = [int64]$vmWarmupRes.FinalFreeCommitMB
            if ($finalCommitMB -lt $minAcceptMB) {
                if (-not $Quiet) {
                    Write-Host ("[TEST-RAM] Falling back to system TEMP: low VM free commit ({0} MiB free < {1} MiB minimum; target={2} MiB)." -f $finalCommitMB, $minAcceptMB, $targetCommitMB) -ForegroundColor Yellow
                }
                return (& $inactiveBase 'low-vm-commit' ([Nullable[int]]$minAcceptMB) ([Nullable[int]]$targetCommitMB) $vmWarmupSeconds $vmWarmupRes)
            }
        }

        $alloc = New-AgyTestRunLockAndDir -Target $target -ProjectName $ProjectName
        if (-not $alloc.Success) {
            return (& $inactiveBase $alloc.FallbackReason ([Nullable[int]]$minAcceptMB) ([Nullable[int]]$targetCommitMB) $vmWarmupSeconds $vmWarmupRes)
        }
        $runDir = $alloc.RunDir
        $lockPath = $alloc.LockPath

        [void](Send-AgyTestIpcNotify -DataDir $target.CrbDataDir -Project $alloc.SafeProject -State 'active')

        $savedEnv = @{
            TEMP                        = [System.Environment]::GetEnvironmentVariable('TEMP', 'Process')
            TMP                         = [System.Environment]::GetEnvironmentVariable('TMP', 'Process')
            AGY_TEST_FIXED_TEMP_DIR     = $existingAgyFixed
            CRB_TEST_FIXED_TEMP_DIR     = $existingCrbFixed
            AGY_TEST_RAM_SCRATCH_ACTIVE = [System.Environment]::GetEnvironmentVariable('AGY_TEST_RAM_SCRATCH_ACTIVE', 'Process')
            PYTHONDONTWRITEBYTECODE     = [System.Environment]::GetEnvironmentVariable('PYTHONDONTWRITEBYTECODE', 'Process')
        }

        $env:TEMP = $runDir
        $env:TMP = $runDir
        $env:AGY_TEST_FIXED_TEMP_DIR = $fixedAgyTemp
        $env:CRB_TEST_FIXED_TEMP_DIR = $fixedCrbTemp
        $env:AGY_TEST_RAM_SCRATCH_ACTIVE = '1'
        $env:PYTHONDONTWRITEBYTECODE = '1'

        $warmupShortfall = ($null -ne $vmWarmupRes) -and ($null -ne $vmWarmupRes.PSObject.Properties['FinalFreeCommitMB']) -and ($null -ne $vmWarmupRes.FinalFreeCommitMB) -and ([int64]$vmWarmupRes.FinalFreeCommitMB -lt $targetCommitMB)

        return [pscustomobject]@{
            Active          = $true
            Reentrant       = $false
            TempDir         = $runDir
            FixedTempDir    = $fixedAgyTemp
            RunDir          = $runDir
            LockPath        = $lockPath
            RamRoot         = $target.RamRoot
            UserTestsDir    = $target.UserTestsDir
            LocksDir        = $target.LocksDir
            CrbDataDir      = $target.CrbDataDir
            Project         = $alloc.SafeProject
            UserKey         = $target.UserKey
            FallbackReason  = $null
            SavedEnv        = $savedEnv
            WarmupShortfall = $warmupShortfall
            MinAcceptMB     = [Nullable[int]]$minAcceptMB
            TargetCommitMB  = [Nullable[int]]$targetCommitMB
            VmWarmupSeconds = $vmWarmupSeconds
            VmWarmup        = $vmWarmupRes
        }
    }
    catch {
        if (-not [string]::IsNullOrWhiteSpace($runDir) -and (Test-Path -LiteralPath $runDir)) {
            try { Remove-DirectoryReparseSafe -Path $runDir } catch {}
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
        [Parameter(Mandatory = $false)][AllowNull()][object]$Handle = $null,
        [Parameter(Mandatory = $false)][switch]$Quiet,
        [Parameter(Mandatory = $false)][switch]$Failed,
        [Parameter(Mandatory = $false)][Nullable[int]]$ExitCode = $null,
        [Parameter(Mandatory = $false)][switch]$AlwaysClean,
        [Parameter(Mandatory = $false)][int]$RetainSeconds = 600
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
    $crbDataDir = [string](Get-AgyTestJsonPropertyValue $Handle 'CrbDataDir' '')
    $project = [string](Get-AgyTestJsonPropertyValue $Handle 'Project' 'test')
    $effAlwaysClean = [bool]$AlwaysClean -or ([System.Environment]::GetEnvironmentVariable('AGY_TEST_ALWAYS_CLEAN', 'Process') -eq '1')

    if ($Failed -and (-not $effAlwaysClean)) {
        $effRetainSeconds = [Math]::Max(0, $RetainSeconds)
        $finishedAtUtc = [DateTime]::UtcNow
        $expiresAtUtc = $finishedAtUtc.AddSeconds($effRetainSeconds)
        $runDirOk = (-not [string]::IsNullOrWhiteSpace($runDir)) -and (Test-AgyTestDirectoryNonReparse -Path $runDir -RequireExists)

        if ($runDirOk) {
            $metaPath = Join-Path $runDir '.crb-retained.json'
            $metaReparse = $false
            try {
                $metaAttrs = [System.IO.File]::GetAttributes($metaPath)
                if (($metaAttrs -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                    $metaReparse = $true
                }
            }
            catch [System.IO.FileNotFoundException] {
                $metaReparse = $false
            }
            catch [System.IO.DirectoryNotFoundException] {
                $metaReparse = $false
            }
            catch {
                $metaReparse = $true
            }

            if ($metaReparse) {
                if (-not $Quiet) {
                    Write-Host "[TEST-RAM] Refusing to overwrite reparse point metadata '$metaPath'." -ForegroundColor Yellow
                }
            }
            else {
                try {
                    $effExitCode = if ($null -ne $ExitCode) { [int]$ExitCode } else { 1 }
                    $safeProj = Get-AgyTestSanitizedProjectName -ProjectName $project
                    $metaPayload = ([ordered]@{
                        schemaVersion = 1
                        status        = 'failed'
                        project       = $safeProj
                        exitCode      = $effExitCode
                        finishedAtUtc = $finishedAtUtc.ToString('o', [System.Globalization.CultureInfo]::InvariantCulture)
                        expiresAtUtc  = $expiresAtUtc.ToString('o', [System.Globalization.CultureInfo]::InvariantCulture)
                    }) | ConvertTo-Json -Depth 4 -Compress
                    Write-FileAtomicUtf8 -Path $metaPath -Content ($metaPayload + "`n")
                }
                catch {
                    if (-not $Quiet) {
                        Write-Host "[TEST-RAM] Non-fatal error writing retention metadata '$metaPath': $($_.Exception.Message)" -ForegroundColor Yellow
                    }
                }
            }

            try {
                [System.IO.Directory]::SetLastWriteTimeUtc($runDir, $finishedAtUtc)
            }
            catch {
                if (-not $Quiet) {
                    Write-Host "[TEST-RAM] Non-fatal error updating retained run timestamp '$runDir': $($_.Exception.Message)" -ForegroundColor Yellow
                }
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

        if ((-not $Quiet) -and $runDirOk) {
            $ttlDesc = if ($effRetainSeconds -eq 600) { '10-minute TTL' } elseif (($effRetainSeconds % 60) -eq 0 -and $effRetainSeconds -gt 0) { "$([int]($effRetainSeconds / 60))-minute TTL" } else { "${effRetainSeconds}s TTL" }
            Write-Host "[TEST-RAM] Retained failed test scratch '$runDir' ($ttlDesc; use Pin in Cached RAM Build panel to keep)." -ForegroundColor Yellow
        }
    }
    else {
        try {
            if (-not [string]::IsNullOrWhiteSpace($runDir) -and (Test-Path -LiteralPath $runDir)) {
                Remove-DirectoryReparseSafe -Path $runDir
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
    }

    if (-not [string]::IsNullOrWhiteSpace($crbDataDir)) {
        [void](Send-AgyTestIpcNotify -DataDir $crbDataDir -Project $project -State 'idle')
    }
}
