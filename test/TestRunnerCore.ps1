#Requires -Version 5.1
<#
.SYNOPSIS
    Shared parallel/sequential process test runner with LPT scheduling, bounded MaxWorkers,
    taskkill /F /T cleanup, drive-quota leasing, and unified PASS/FAIL/SKIP reporting.
#>

Set-StrictMode -Version Latest

. (Join-Path $PSScriptRoot 'TestCliResolvers.ps1')
. (Join-Path $PSScriptRoot 'TestOrder.ps1')
. (Join-Path $PSScriptRoot 'TestPerfBudget.ps1')

$script:TestRunnerRamScratchPath = Join-Path (Split-Path -Parent $PSScriptRoot) 'ps\TestRamScratch.ps1'
if ([System.IO.File]::Exists($script:TestRunnerRamScratchPath)) {
    . $script:TestRunnerRamScratchPath
}

$script:TestRunnerVmWarmupPath = Join-Path (Split-Path -Parent $PSScriptRoot) 'ps\VmMemoryWarmup.ps1'
if ((-not (Test-Path -LiteralPath 'Function:\local:Invoke-VmMemoryWarmup')) -and [System.IO.File]::Exists($script:TestRunnerVmWarmupPath)) {
    . $script:TestRunnerVmWarmupPath
}

function New-AgyProcessStartInfo {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$FilePath,
        [Parameter(Mandatory = $false)][string[]]$Arguments = @(),
        [Parameter(Mandatory = $false)][string]$RawArguments = '',
        [Parameter(Mandatory = $false)][string]$WorkingDirectory = '',
        [Parameter(Mandatory = $false)][AllowNull()][System.Collections.IDictionary]$Environment = $null,
        [Parameter(Mandatory = $false)][switch]$RedirectStandardInput
    )

    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $FilePath
    $psi.Arguments = if (-not [string]::IsNullOrEmpty($RawArguments)) { $RawArguments } else { Join-NativeCommandArgs -Arguments $Arguments }
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardInput = [bool]$RedirectStandardInput
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = $utf8NoBom
    $psi.StandardErrorEncoding = $utf8NoBom
    if (-not [string]::IsNullOrWhiteSpace($WorkingDirectory)) {
        $psi.WorkingDirectory = $WorkingDirectory
    }

    if ($null -ne $Environment) {
        foreach ($kv in $Environment.GetEnumerator()) {
            $k = [string]$kv.Key
            if ($null -eq $kv.Value) {
                if ($psi.EnvironmentVariables.ContainsKey($k)) {
                    $psi.EnvironmentVariables.Remove($k)
                }
            }
            else {
                $psi.EnvironmentVariables[$k] = [string]$kv.Value
            }
        }
    }
    return $psi
}

function Stop-ProcessTreeForce {
    param([Parameter(Mandatory = $true)][System.Diagnostics.Process]$Process)

    try {
        if (-not $Process.HasExited) {
            $null = & taskkill.exe /F /T /PID $Process.Id 2>&1
            if (-not $Process.HasExited) {
                try { $Process.Kill() } catch {}
            }
            $null = $Process.WaitForExit(5000)
        }
    }
    catch {}
}

function Invoke-AgyCapturedProcess {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$FilePath,
        [Parameter(Mandatory = $false)][string[]]$Arguments = @(),
        [Parameter(Mandatory = $false)][string]$RawArguments = '',
        [Parameter(Mandatory = $false)][string]$WorkingDirectory = '',
        [Parameter(Mandatory = $false)][AllowNull()][System.Collections.IDictionary]$Environment = $null,
        [Parameter(Mandatory = $false)][int]$TimeoutMs = 240000,
        [Parameter(Mandatory = $false)][AllowNull()][string]$StdIn = $null
    )

    $hasStdIn = $PSBoundParameters.ContainsKey('StdIn') -and ($null -ne $StdIn)
    $psi = New-AgyProcessStartInfo `
        -FilePath $FilePath `
        -Arguments $Arguments `
        -RawArguments $RawArguments `
        -WorkingDirectory $WorkingDirectory `
        -Environment $Environment `
        -RedirectStandardInput:$hasStdIn

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $timedOut = $false

    try {
        if (-not $proc.Start()) {
            throw "Failed to start process '$FilePath'."
        }
        if ($hasStdIn) {
            try {
                $stdinBytes = (New-Object System.Text.UTF8Encoding($false)).GetBytes($StdIn)
                if ($stdinBytes.Length -gt 0) {
                    $proc.StandardInput.BaseStream.Write($stdinBytes, 0, $stdinBytes.Length)
                    $proc.StandardInput.BaseStream.Flush()
                }
                $proc.StandardInput.Close()
            }
            catch {}
        }

        $outTask = $proc.StandardOutput.ReadToEndAsync()
        $errTask = $proc.StandardError.ReadToEndAsync()

        if ($TimeoutMs -gt 0) {
            $exited = $proc.WaitForExit($TimeoutMs)
            if (-not $exited) {
                $timedOut = $true
                Stop-ProcessTreeForce -Process $proc
            }
        }
        else {
            $proc.WaitForExit()
        }

        if (-not $timedOut) {
            $proc.WaitForExit()
        }
        $sw.Stop()

        $stdout = if ($outTask.Wait(2000)) { $outTask.Result } else { '' }
        $stderr = if ($errTask.Wait(2000)) { $errTask.Result } else { '' }
        $exitCode = if ($timedOut) { 124 } else { [int]$proc.ExitCode }

        return [pscustomobject]@{
            ExitCode  = $exitCode
            Stdout    = $stdout
            Stderr    = $stderr
            TimedOut  = $timedOut
            ElapsedMs = $sw.ElapsedMilliseconds
        }
    }
    finally {
        Stop-ProcessTreeForce -Process $proc
        try { $proc.Dispose() } catch {}
    }
}

function Register-AgyWorkerProcessIOType {
    if (-not ('AgyWorkerProcessIO' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Diagnostics;
using System.Text;

public sealed class AgyWorkerProcessIO
{
    private readonly Process _proc;
    private readonly object _outLock = new object();
    private readonly object _errLock = new object();
    private readonly StringBuilder _outBuf = new StringBuilder();
    private readonly StringBuilder _errBuf = new StringBuilder();
    private volatile string _activeJobId = null;
    private volatile bool _outDone = false;
    private volatile bool _errDone = false;
    private volatile bool _sawOutEnd = false;
    private volatile bool _sawErrEnd = false;
    private volatile int _exitCode = 0;

    public AgyWorkerProcessIO(Process proc)
    {
        _proc = proc;
        _proc.OutputDataReceived += OnOutputData;
        _proc.ErrorDataReceived += OnErrorData;
    }

    public void StartReading()
    {
        _proc.BeginOutputReadLine();
        _proc.BeginErrorReadLine();
    }

    public void BeginJob(string jobId)
    {
        lock (_outLock)
        {
            _outBuf.Length = 0;
            _outDone = false;
            _sawOutEnd = false;
            _exitCode = 0;
        }
        lock (_errLock)
        {
            _errBuf.Length = 0;
            _errDone = false;
            _sawErrEnd = false;
        }
        _activeJobId = jobId;
    }

    public bool IsJobDone
    {
        get { return _outDone && _errDone; }
    }

    public bool SawEndMarkers
    {
        get { return _sawOutEnd && _sawErrEnd; }
    }

    public int JobExitCode
    {
        get { return _exitCode; }
    }

    public string TakeStdout()
    {
        lock (_outLock)
        {
            string s = _outBuf.ToString();
            _outBuf.Length = 0;
            return s;
        }
    }

    public string TakeStderr()
    {
        lock (_errLock)
        {
            string s = _errBuf.ToString();
            _errBuf.Length = 0;
            return s;
        }
    }

    private void OnOutputData(object sender, DataReceivedEventArgs e)
    {
        if (e.Data == null)
        {
            _outDone = true;
            return;
        }
        string jobId = _activeJobId;
        if (jobId == null)
        {
            return;
        }
        string marker = "__AGY_JOB_END__" + jobId + ":";
        int idx = e.Data.LastIndexOf(marker, StringComparison.Ordinal);
        if (idx >= 0)
        {
            string codeText = e.Data.Substring(idx + marker.Length);
            int parsed;
            if (int.TryParse(codeText, out parsed))
            {
                lock (_outLock)
                {
                    if (idx > 0)
                    {
                        _outBuf.Append(e.Data, 0, idx);
                    }
                    _exitCode = parsed;
                    _sawOutEnd = true;
                    _outDone = true;
                }
                return;
            }
        }
        lock (_outLock)
        {
            _outBuf.AppendLine(e.Data);
        }
    }

    private void OnErrorData(object sender, DataReceivedEventArgs e)
    {
        if (e.Data == null)
        {
            _errDone = true;
            return;
        }
        string jobId = _activeJobId;
        if (jobId == null)
        {
            return;
        }
        string marker = "__AGY_JOB_END__" + jobId;
        if (e.Data.EndsWith(marker, StringComparison.Ordinal))
        {
            int idx = e.Data.Length - marker.Length;
            lock (_errLock)
            {
                if (idx > 0)
                {
                    _errBuf.Append(e.Data, 0, idx);
                }
                _sawErrEnd = true;
                _errDone = true;
            }
            return;
        }
        lock (_errLock)
        {
            _errBuf.AppendLine(e.Data);
        }
    }
}
'@
    }
}

function Get-AgyWorkerPSHostAssemblyPath {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$CacheDir
    )

    $hostLines = @(
        'using System;',
        'using System.Collections.Generic;',
        'using System.Globalization;',
        'using System.Management.Automation;',
        'using System.Management.Automation.Host;',
        'using System.Security;',
        '',
        'public sealed class AgyWorkerPSHostRawUI : PSHostRawUserInterface {',
        '    private ConsoleColor _fg = ConsoleColor.Gray;',
        '    private ConsoleColor _bg = ConsoleColor.Black;',
        '    private Size _buf = new Size(160, 3000);',
        '    private Size _win = new Size(160, 50);',
        '    private Coordinates _cur = new Coordinates(0, 0);',
        '    private Coordinates _wp = new Coordinates(0, 0);',
        '    public override ConsoleColor BackgroundColor { get { return _bg; } set { _bg = value; } }',
        '    public override ConsoleColor ForegroundColor { get { return _fg; } set { _fg = value; } }',
        '    public override Coordinates CursorPosition { get { return _cur; } set { _cur = value; } }',
        '    public override Coordinates WindowPosition { get { return _wp; } set { _wp = value; } }',
        '    public override int CursorSize { get { return 25; } set {} }',
        '    public override bool KeyAvailable { get { return false; } }',
        '    public override Size BufferSize { get { return _buf; } set { _buf = value; } }',
        '    public override Size WindowSize { get { return _win; } set { _win = value; } }',
        '    public override Size MaxPhysicalWindowSize { get { return new Size(240, 120); } }',
        '    public override Size MaxWindowSize { get { return new Size(240, 120); } }',
        '    public override string WindowTitle { get { return "AgyWorker"; } set {} }',
        '    public override void FlushInputBuffer() {}',
        '    public override BufferCell[,] GetBufferContents(Rectangle rectangle) { return new BufferCell[0, 0]; }',
        '    public override KeyInfo ReadKey(ReadKeyOptions options) { throw new NotSupportedException(); }',
        '    public override void ScrollBufferContents(Rectangle source, Coordinates destination, Rectangle clip, BufferCell fill) {}',
        '    public override void SetBufferContents(Coordinates origin, BufferCell[,] contents) {}',
        '    public override void SetBufferContents(Rectangle rectangle, BufferCell fill) {}',
        '}',
        '',
        'public sealed class AgyWorkerPSHostUI : PSHostUserInterface {',
        '    private readonly AgyWorkerPSHostRawUI _raw = new AgyWorkerPSHostRawUI();',
        '    public override PSHostRawUserInterface RawUI { get { return _raw; } }',
        '    public override Dictionary<string, PSObject> Prompt(string caption, string message, System.Collections.ObjectModel.Collection<FieldDescription> descriptions) { throw new NotSupportedException(); }',
        '    public override int PromptForChoice(string caption, string message, System.Collections.ObjectModel.Collection<ChoiceDescription> choices, int defaultChoice) { return defaultChoice; }',
        '    public override PSCredential PromptForCredential(string caption, string message, string userName, string targetName) { throw new NotSupportedException(); }',
        '    public override PSCredential PromptForCredential(string caption, string message, string userName, string targetName, PSCredentialTypes allowedCredentialTypes, PSCredentialUIOptions options) { throw new NotSupportedException(); }',
        '    public override string ReadLine() { return string.Empty; }',
        '    public override SecureString ReadLineAsSecureString() { throw new NotSupportedException(); }',
        '    public override void Write(string value) { Console.Out.Write(value); }',
        '    public override void Write(ConsoleColor foregroundColor, ConsoleColor backgroundColor, string value) { Console.Out.Write(value); }',
        '    public override void WriteLine() { Console.Out.WriteLine(); }',
        '    public override void WriteLine(string value) { Console.Out.WriteLine(value); }',
        '    public override void WriteLine(ConsoleColor foregroundColor, ConsoleColor backgroundColor, string value) { Console.Out.WriteLine(value); }',
        '    public override void WriteErrorLine(string value) { Console.Error.WriteLine(value); }',
        '    public override void WriteDebugLine(string message) { Console.Out.WriteLine("DEBUG: " + message); }',
        '    public override void WriteProgress(long sourceId, ProgressRecord record) {}',
        '    public override void WriteVerboseLine(string message) { Console.Out.WriteLine("VERBOSE: " + message); }',
        '    public override void WriteWarningLine(string message) { Console.Out.WriteLine("WARNING: " + message); }',
        '}',
        '',
        'public sealed class AgyWorkerPSHost : PSHost {',
        '    private readonly Guid _id = Guid.NewGuid();',
        '    private readonly AgyWorkerPSHostUI _ui = new AgyWorkerPSHostUI();',
        '    public bool ShouldExit { get; private set; }',
        '    public int ExitCode { get; private set; }',
        '    public void ResetExit() { ShouldExit = false; ExitCode = 0; }',
        '    public override CultureInfo CurrentCulture { get { return CultureInfo.CurrentCulture; } }',
        '    public override CultureInfo CurrentUICulture { get { return CultureInfo.CurrentUICulture; } }',
        '    public override Guid InstanceId { get { return _id; } }',
        '    public override string Name { get { return "AgyWorkerHost"; } }',
        '    public override PSHostUserInterface UI { get { return _ui; } }',
        '    public override Version Version { get { return new Version(1, 0); } }',
        '    public override void EnterNestedPrompt() {}',
        '    public override void ExitNestedPrompt() {}',
        '    public override void NotifyBeginApplication() {}',
        '    public override void NotifyEndApplication() {}',
        '    public override void SetShouldExit(int exitCode) { ShouldExit = true; ExitCode = exitCode; }',
        '}'
    ) -join "`n"

    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $hashBytes = $sha.ComputeHash((New-Object System.Text.UTF8Encoding($false)).GetBytes($hostLines))
        $hash8 = ([BitConverter]::ToString($hashBytes)).Replace('-', '').Substring(0, 8).ToLowerInvariant()
    }
    finally {
        $sha.Dispose()
    }

    $dllPath = Join-Path $CacheDir ("AgyWorkerPSHost_{0}.dll" -f $hash8)
    if ([System.IO.File]::Exists($dllPath)) {
        return $dllPath
    }

    $tmpDll = Join-Path $CacheDir ("AgyWorkerPSHost_{0}_{1}.tmp.dll" -f $hash8, [Guid]::NewGuid().ToString('N').Substring(0, 8))
    try {
        Add-Type -TypeDefinition $hostLines -ReferencedAssemblies @([System.Management.Automation.PSObject].Assembly.Location) -OutputAssembly $tmpDll
        try {
            if (-not [System.IO.File]::Exists($dllPath)) {
                [System.IO.File]::Move($tmpDll, $dllPath)
            }
        }
        catch {
            if (-not [System.IO.File]::Exists($dllPath)) {
                throw
            }
        }
    }
    finally {
        if ([System.IO.File]::Exists($tmpDll)) {
            try { [System.IO.File]::Delete($tmpDll) } catch {}
        }
    }
    return $dllPath
}

function New-AgyPs1WorkerScript {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$HostAssemblyPath
    )

    $escapedHostDll = $HostAssemblyPath.Replace("'", "''")
    $scriptText = (@'
$ErrorActionPreference = 'Continue'
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$stdinReader = New-Object System.IO.StreamReader([Console]::OpenStandardInput(), $utf8NoBom)
[Console]::OutputEncoding = $utf8NoBom
$OutputEncoding = $utf8NoBom

if (-not ('AgyWorkerPSHost' -as [type])) {
    Add-Type -Path '__HOST_DLL_PATH__'
}

$workerHost = New-Object AgyWorkerPSHost
'@).Replace('__HOST_DLL_PATH__', $escapedHostDll) + "`n" + @'
$commonSwitches = @('Verbose', 'Debug', 'WhatIf', 'Confirm')
$commonValueParams = @('ErrorAction', 'WarningAction', 'InformationAction', 'OutVariable', 'ErrorVariable', 'WarningVariable', 'InformationVariable', 'OutBuffer', 'PipelineVariable')

while ($true) {
    $line = $stdinReader.ReadLine()
    if ($null -eq $line) { break }
    if ([string]::IsNullOrWhiteSpace($line)) { continue }

    $req = $line | ConvertFrom-Json
    if ([string]$req.cmd -eq 'shutdown') { break }

    $jobId = [string]$req.jobId
    $suitePath = [string]$req.suitePath
    $workDir = [string]$req.workingDirectory
    $argList = if ($null -ne $req.arguments) { @($req.arguments) } else { @() }
    $envSpec = $req.environment

    $savedCwd = [System.Environment]::CurrentDirectory
    $savedEnv = New-Object 'System.Collections.Generic.Dictionary[string,string]' ([System.StringComparer]::OrdinalIgnoreCase)
    $envEnum = [System.Environment]::GetEnvironmentVariables('Process').GetEnumerator()
    while ($envEnum.MoveNext()) {
        $ek = [string]$envEnum.Key
        if (-not [string]::IsNullOrEmpty($ek)) {
            $savedEnv[$ek] = [string]$envEnum.Value
        }
    }

    $jobExitCode = 0
    $rs = $null
    $ps = $null
    try {
        if (-not [string]::IsNullOrWhiteSpace($workDir) -and [System.IO.Directory]::Exists($workDir)) {
            [System.Environment]::CurrentDirectory = $workDir
        }
        if ($null -ne $envSpec) {
            foreach ($ep in $envSpec.PSObject.Properties) {
                $ev = if ($null -eq $ep.Value) { $null } else { [string]$ep.Value }
                [System.Environment]::SetEnvironmentVariable($ep.Name, $ev, 'Process')
            }
        }

        $workerHost.ResetExit()
        $rs = [System.Management.Automation.Runspaces.RunspaceFactory]::CreateRunspace($workerHost)
        $rs.Open()

        $extCmd = $rs.SessionStateProxy.InvokeCommand.GetCommand($suitePath, [System.Management.Automation.CommandTypes]::ExternalScript)
        $ps = [PowerShell]::Create()
        $ps.Runspace = $rs
        [void]$ps.AddCommand($extCmd)

        $cmdParams = $extCmd.Parameters
        for ($ai = 0; $ai -lt $argList.Count; $ai++) {
            $argStr = [string]$argList[$ai]
            if ($argStr -match '^-([A-Za-z_][A-Za-z0-9_]*):(.*)$') {
                $pName = $Matches[1]
                $pRawVal = $Matches[2]
                if (($cmdParams.ContainsKey($pName) -and $cmdParams[$pName].SwitchParameter) -or ($pName -in $commonSwitches)) {
                    $bVal = ($pRawVal -imatch '^(?:\$?true|1|yes)$')
                    [void]$ps.AddParameter($pName, $bVal)
                }
                else {
                    [void]$ps.AddParameter($pName, $pRawVal)
                }
            }
            elseif ($argStr -match '^-([A-Za-z_][A-Za-z0-9_]*)$') {
                $pName = $Matches[1]
                if ($cmdParams.ContainsKey($pName)) {
                    if ($cmdParams[$pName].SwitchParameter) {
                        [void]$ps.AddParameter($pName, $true)
                    }
                    elseif (($ai + 1) -lt $argList.Count) {
                        $ai++
                        [void]$ps.AddParameter($pName, $argList[$ai])
                    }
                    else {
                        [void]$ps.AddParameter($pName, $true)
                    }
                }
                elseif ($pName -in $commonSwitches) {
                    [void]$ps.AddParameter($pName, $true)
                }
                elseif (($pName -in $commonValueParams) -and (($ai + 1) -lt $argList.Count)) {
                    $ai++
                    [void]$ps.AddParameter($pName, $argList[$ai])
                }
                else {
                    [void]$ps.AddArgument($argStr)
                }
            }
            else {
                [void]$ps.AddArgument($argStr)
            }
        }

        [void]$ps.AddCommand('Out-Default')
        $null = $ps.Invoke()
        if ($workerHost.ShouldExit) {
            $jobExitCode = [int]$workerHost.ExitCode
        }
    }
    catch {
        [Console]::Error.WriteLine($_.ToString())
        if ($workerHost.ShouldExit -and [int]$workerHost.ExitCode -ne 0) {
            $jobExitCode = [int]$workerHost.ExitCode
        }
        else {
            $jobExitCode = 1
        }
    }
    finally {
        if ($null -ne $ps) { try { $ps.Dispose() } catch {} }
        if ($null -ne $rs) { try { $rs.Close(); $rs.Dispose() } catch {} }

        try { [System.Environment]::CurrentDirectory = $savedCwd } catch {}
        $curKeys = New-Object System.Collections.Generic.List[string]
        $curEnum = [System.Environment]::GetEnvironmentVariables('Process').GetEnumerator()
        while ($curEnum.MoveNext()) {
            $ck = [string]$curEnum.Key
            if (-not [string]::IsNullOrEmpty($ck)) {
                $curKeys.Add($ck)
            }
        }
        foreach ($ck in $curKeys) {
            if (-not $savedEnv.ContainsKey($ck)) {
                [System.Environment]::SetEnvironmentVariable($ck, $null, 'Process')
            }
        }
        foreach ($sk in $savedEnv.Keys) {
            [System.Environment]::SetEnvironmentVariable($sk, $savedEnv[$sk], 'Process')
        }

        [Console]::Error.Flush()
        [Console]::Error.WriteLine("__AGY_JOB_END__$jobId")
        [Console]::Error.Flush()
        [Console]::Out.Flush()
        [Console]::Out.WriteLine("__AGY_JOB_END__${jobId}:$jobExitCode")
        [Console]::Out.Flush()
    }
}
'@
    [System.IO.File]::WriteAllText($Path, $scriptText, (New-Object System.Text.UTF8Encoding($true)))
}

function Start-AgyPersistentPs1Worker {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$WorkerScriptPath,
        [Parameter(Mandatory = $true)][string]$WorkingDirectory,
        [Parameter(Mandatory = $false)][int]$SlotId = 0,
        [Parameter(Mandatory = $false)][AllowEmptyString()][string]$ModuleCachePath = ''
    )

    Register-AgyWorkerProcessIOType
    $psExe = Join-Path $PSHOME 'powershell.exe'
    $workerEnv = @{}
    if (-not [string]::IsNullOrWhiteSpace($ModuleCachePath)) {
        $workerEnv['PSModuleAnalysisCachePath'] = $ModuleCachePath
    }
    $psi = New-AgyProcessStartInfo `
        -FilePath $psExe `
        -Arguments @('-NoProfile', '-InputFormat', 'None', '-ExecutionPolicy', 'Bypass', '-File', $WorkerScriptPath) `
        -WorkingDirectory $WorkingDirectory `
        -Environment $workerEnv `
        -RedirectStandardInput

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    if (-not $proc.Start()) {
        try { $proc.Dispose() } catch {}
        throw "Failed starting persistent PowerShell worker for slot $SlotId."
    }

    $io = New-Object AgyWorkerProcessIO($proc)
    $io.StartReading()
    return [pscustomobject]@{
        SlotId  = $SlotId
        Process = $proc
        IO      = $io
    }
}

function Stop-AgyPersistentPs1Pool {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][System.Collections.IDictionary]$Workers
    )

    if ($Workers.Count -eq 0) {
        return
    }

    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    $shutdownBytes = $utf8NoBom.GetBytes("{`"cmd`":`"shutdown`"}`n")
    $list = New-Object System.Collections.Generic.List[object]
    foreach ($k in @($Workers.Keys)) {
        $w = $Workers[$k]
        if ($null -ne $w) { $list.Add($w) }
    }
    $Workers.Clear()

    foreach ($w in $list) {
        try {
            if ($null -ne $w.Process -and (-not $w.Process.HasExited)) {
                $w.Process.StandardInput.BaseStream.Write($shutdownBytes, 0, $shutdownBytes.Length)
                $w.Process.StandardInput.BaseStream.Flush()
                $w.Process.StandardInput.Close()
            }
        }
        catch {}
    }

    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    while ($sw.ElapsedMilliseconds -lt 2000) {
        $allExited = $true
        foreach ($w in $list) {
            try {
                if ($null -ne $w.Process -and (-not $w.Process.HasExited)) {
                    $allExited = $false
                    break
                }
            }
            catch {}
        }
        if ($allExited) { break }
        Start-Sleep -Milliseconds 25
    }

    foreach ($w in $list) {
        if ($null -ne $w.Process) {
            Stop-ProcessTreeForce -Process $w.Process
            try { $w.Process.Dispose() } catch {}
        }
    }
}

function Resolve-SelectedTestSuites {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][object[]]$Suites,
        [Parameter(Mandatory = $false)][string[]]$Only = @(),
        [Parameter(Mandatory = $false)][hashtable]$AliasMap = @{},
        [Parameter(Mandatory = $false)][string[]]$ExcludeNames = @(),
        [Parameter(Mandatory = $false)][switch]$CiOnly
    )

    $onlyTokens = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($item in @($Only)) {
        if ([string]::IsNullOrWhiteSpace([string]$item)) { continue }
        foreach ($part in ([string]$item -split ',')) {
            $trimmed = $part.Trim()
            if ([string]::IsNullOrWhiteSpace($trimmed)) { continue }
            if ($AliasMap.ContainsKey($trimmed)) {
                foreach ($aliasTarget in @($AliasMap[$trimmed])) {
                    [void]$onlyTokens.Add([string]$aliasTarget)
                }
            }
            else {
                [void]$onlyTokens.Add($trimmed)
            }
        }
    }

    $excludeSet = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($ex in @($ExcludeNames)) {
        if (-not [string]::IsNullOrWhiteSpace($ex)) {
            [void]$excludeSet.Add($ex.Trim())
        }
    }

    $selected = New-Object System.Collections.Generic.List[object]
    foreach ($suite in $Suites) {
        $name = [string](Get-OrderCasePropertyValue $suite 'Name' '')
        if ([string]::IsNullOrWhiteSpace($name)) {
            throw 'Each suite entry must define a non-empty Name.'
        }
        if ($excludeSet.Contains($name)) { continue }

        $ciSafe = [bool](Get-OrderCasePropertyValue $suite 'CiSafe' $true)
        if ($CiOnly -and (-not $ciSafe)) { continue }

        if ($onlyTokens.Count -gt 0) {
            $group = [string](Get-OrderCasePropertyValue $suite 'Group' '')
            $suitePath = [string](Get-OrderCasePropertyValue $suite 'Path' '')
            $stem = if (-not [string]::IsNullOrWhiteSpace($suitePath)) { [System.IO.Path]::GetFileNameWithoutExtension($suitePath) } else { '' }
            $fileName = if (-not [string]::IsNullOrWhiteSpace($suitePath)) { [System.IO.Path]::GetFileName($suitePath) } else { '' }

            $matched = $onlyTokens.Contains($name) -or
                (-not [string]::IsNullOrWhiteSpace($group) -and $onlyTokens.Contains($group)) -or
                (-not [string]::IsNullOrWhiteSpace($stem) -and $onlyTokens.Contains($stem)) -or
                (-not [string]::IsNullOrWhiteSpace($fileName) -and $onlyTokens.Contains($fileName))
            if (-not $matched) { continue }
        }

        $selected.Add($suite)
    }

    if ($selected.Count -eq 0) {
        $avail = (@($Suites | ForEach-Object { [string](Get-OrderCasePropertyValue $_ 'Name' '') }) -join ', ')
        throw "No suites matched filters (-Only '$($Only -join ', ')', -CiOnly:$CiOnly). Available: $avail"
    }

    return ,($selected.ToArray())
}

function Resolve-DefaultSuiteLaunchSpec {
    param(
        [Parameter(Mandatory = $true)][object]$Suite,
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [Parameter(Mandatory = $true)][bool]$CiOnly,
        [Parameter(Mandatory = $false)][AllowNull()][scriptblock]$CustomResolver = $null,
        [Parameter(Mandatory = $false)][hashtable]$Context = @{}
    )

    $name = [string](Get-OrderCasePropertyValue $Suite 'Name' '')
    $suitePath = [string](Get-OrderCasePropertyValue $Suite 'Path' '')
    $timeoutMs = [int](Get-OrderCasePropertyValue $Suite 'TimeoutMs' 240000)

    if ($null -ne $CustomResolver) {
        $custom = & $CustomResolver $Suite $Context
        if ($null -ne $custom) {
            return $custom
        }
    }

    $skipReason = [string](Get-OrderCasePropertyValue $Suite 'SkipReason' '')
    if (-not [string]::IsNullOrWhiteSpace($skipReason)) {
        return [pscustomobject]@{ SkipReason = $skipReason }
    }

    $explicitFilePath = [string](Get-OrderCasePropertyValue $Suite 'FilePath' '')
    $kind = [string](Get-OrderCasePropertyValue $Suite 'Kind' '')
    if ([string]::IsNullOrWhiteSpace($kind)) {
        if (-not [string]::IsNullOrWhiteSpace($explicitFilePath)) {
            $kind = 'custom'
        }
        elseif (-not [string]::IsNullOrWhiteSpace($suitePath)) {
            $ext = [System.IO.Path]::GetExtension($suitePath).ToLowerInvariant()
            $kind = switch ($ext) {
                '.ps1' { 'ps1' }
                '.mjs' { 'mjs' }
                '.js'  { 'mjs' }
                '.py'  { 'py' }
                default { 'custom' }
            }
        }
    }

    $extraEnv = @{}
    $suiteEnv = Get-OrderCasePropertyValue $Suite 'Environment' $null
    if ($suiteEnv -is [System.Collections.IDictionary]) {
        foreach ($ek in $suiteEnv.Keys) {
            $extraEnv[[string]$ek] = $suiteEnv[$ek]
        }
    }

    $workDir = [string](Get-OrderCasePropertyValue $Suite 'WorkingDirectory' $RepoRoot)
    $suiteArgs = [string[]]@(Get-OrderCasePropertyValue $Suite 'Arguments' @())

    if ($kind -eq 'custom') {
        if ([string]::IsNullOrWhiteSpace($explicitFilePath)) {
            throw "Custom suite '$name' must specify FilePath."
        }
        return [pscustomobject]@{
            FilePath         = $explicitFilePath
            Arguments        = $suiteArgs
            RawArguments     = [string](Get-OrderCasePropertyValue $Suite 'RawArguments' '')
            WorkingDirectory = $workDir
            Environment      = $extraEnv
            TimeoutMs        = $timeoutMs
            SkipReason       = ''
        }
    }

    if ([string]::IsNullOrWhiteSpace($suitePath) -or (-not [System.IO.File]::Exists($suitePath))) {
        throw "Test file not found for suite '$name': '$suitePath'"
    }

    if ($kind -eq 'ps1') {
        $psExe = Join-Path $PSHOME 'powershell.exe'
        $ps1Args = @($suiteArgs)
        if ([bool](Get-OrderCasePropertyValue $Suite 'ForwardCiOnly' $false) -and $CiOnly) {
            $ps1Args += '-CiOnly'
        }
        $psArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $suitePath) + $ps1Args
        return [pscustomobject]@{
            FilePath         = $psExe
            Arguments        = $psArgs
            RawArguments     = ''
            WorkingDirectory = $workDir
            Environment      = $extraEnv
            TimeoutMs        = $timeoutMs
            SkipReason       = ''
            IsPs1File        = $true
            SuitePath        = $suitePath
            Ps1Arguments     = $ps1Args
        }
    }

    if ($kind -eq 'mjs') {
        $requiresBrowser = [bool](Get-OrderCasePropertyValue $Suite 'RequiresBrowser' $false)
        if ($requiresBrowser) {
            $browserExe = Resolve-ChromiumCommand -Optional
            if ([string]::IsNullOrWhiteSpace($browserExe)) {
                if ($CiOnly -or $env:CI -eq 'true' -or $env:GITHUB_ACTIONS -eq 'true') {
                    throw "No Chromium/Chrome/Edge executable found for $name in CI."
                }
                return [pscustomobject]@{ SkipReason = 'no local Chromium/Chrome/Edge executable found' }
            }
            $extraEnv['ANTIGRAVITY_TEST_BROWSER'] = $browserExe
            if ($CiOnly -or $env:CI -eq 'true' -or $env:GITHUB_ACTIONS -eq 'true') {
                $extraEnv['AGY_BROWSER_REQUIRED'] = '1'
            }
            if (-not [string]::IsNullOrWhiteSpace($env:AGY_BROWSER_ARTIFACT_DIR)) {
                $extraEnv['AGY_BROWSER_ARTIFACT_DIR'] = $env:AGY_BROWSER_ARTIFACT_DIR
            }
        }

        $nodeCmd = Resolve-AgyNodeCommand -AllowSystemNodeFallback
        $launch = Resolve-NodeLaunchSpec -NodePath $nodeCmd
        foreach ($lk in $launch.Env.Keys) {
            if (-not $extraEnv.ContainsKey($lk)) {
                $extraEnv[$lk] = $launch.Env[$lk]
            }
        }

        $nodeArgs = New-Object System.Collections.Generic.List[string]
        foreach ($na in @(Get-OrderCasePropertyValue $Suite 'NodeArgs' @())) {
            $nodeArgs.Add([string]$na)
        }
        if ([bool](Get-OrderCasePropertyValue $Suite 'UseSidecarLoader' $false)) {
            $loaderUri = Resolve-SidecarSdkLoaderOrMockUri -RepoRoot $RepoRoot -ForceMock:$CiOnly
            $nodeArgs.Add("--import=$loaderUri")
        }
        if ([bool](Get-OrderCasePropertyValue $Suite 'ExposeHostLoaderEnv' $false) -and (-not $CiOnly)) {
            $hostLoader = Resolve-SidecarSdkLoaderUri -Optional
            if (-not [string]::IsNullOrWhiteSpace($hostLoader)) {
                $extraEnv['AGY_HOST_SIDECAR_SDK_LOADER'] = $hostLoader
            }
        }
        if (-not [bool](Get-OrderCasePropertyValue $Suite 'OmitNodeTestFlag' $false)) {
            $nodeArgs.Add('--test')
        }
        $nodeArgs.Add($suitePath)
        foreach ($sa in $suiteArgs) {
            $nodeArgs.Add([string]$sa)
        }

        $rawArgs = ''
        $filePath = $launch.FilePath
        $finalArgs = @($nodeArgs.ToArray())
        if ($launch.UseCmd) {
            $filePath = 'cmd.exe'
            $rawArgs = '/d /c "' + (Join-NativeCommandArgs -Arguments (@($launch.CmdPath) + $finalArgs)) + '"'
            $finalArgs = @()
        }

        return [pscustomobject]@{
            FilePath         = $filePath
            Arguments        = $finalArgs
            RawArguments     = $rawArgs
            WorkingDirectory = $workDir
            Environment      = $extraEnv
            TimeoutMs        = $timeoutMs
            SkipReason       = ''
        }
    }

    if ($kind -eq 'py') {
        $pyExe = Resolve-PythonToolCommand
        $pyArgs = New-Object System.Collections.Generic.List[string]
        $pyArgs.Add('-B')
        $useDirect = [bool](Get-OrderCasePropertyValue $Suite 'DirectPython' $false)
        if (-not $useDirect) {
            $orderPy = Join-Path $PSScriptRoot 'test_order.py'
            if (-not [System.IO.File]::Exists($orderPy)) {
                throw "Missing test_order.py at '$orderPy'."
            }
            $pyArgs.Add($orderPy)
            $pyArgs.Add('-v')
        }
        $targetArg = [string](Get-OrderCasePropertyValue $Suite 'PythonTarget' $suitePath)
        $pyArgs.Add($targetArg)
        foreach ($sa in $suiteArgs) {
            $pyArgs.Add([string]$sa)
        }
        return [pscustomobject]@{
            FilePath         = $pyExe
            Arguments        = @($pyArgs.ToArray())
            RawArguments     = ''
            WorkingDirectory = $workDir
            Environment      = $extraEnv
            TimeoutMs        = $timeoutMs
            SkipReason       = ''
        }
    }

    throw "Unsupported suite Kind '$kind' for '$name'."
}

function Get-SuiteOutcomeStatus {
    param(
        [Parameter(Mandatory = $true)][int]$ExitCode,
        [Parameter(Mandatory = $false)][string]$OutputText = ''
    )

    if ($ExitCode -ne 0) {
        return 'FAIL'
    }

    $sawSkip = $false
    $sawPassOrFail = $false
    $nodeTests = -1
    $nodePass = -1
    $nodeFail = -1
    $nodeSkipped = -1

    if (-not [string]::IsNullOrEmpty($OutputText)) {
        foreach ($line in ($OutputText -split "\r?\n")) {
            $trim = $line.Trim()
            if ($trim -match '^(?:\[SKIP\]|SKIP:)') { $sawSkip = $true }
            if ($trim -match '^\[(?:PASS|FAIL)\]') { $sawPassOrFail = $true }
            if ($trim -match '^# tests (\d+)$') { $nodeTests = [int]$Matches[1] }
            elseif ($trim -match '^# pass (\d+)$') { $nodePass = [int]$Matches[1] }
            elseif ($trim -match '^# fail (\d+)$') { $nodeFail = [int]$Matches[1] }
            elseif ($trim -match '^# skipped (\d+)$') { $nodeSkipped = [int]$Matches[1] }
        }
    }

    if ($sawSkip -and (-not $sawPassOrFail)) {
        return 'SKIP'
    }
    if ($nodeTests -gt 0 -and $nodeSkipped -eq $nodeTests -and $nodePass -eq 0 -and $nodeFail -eq 0) {
        return 'SKIP'
    }
    return 'PASS'
}

function Test-AgyKnownSmtCpuName {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$CpuName = ''
    )

    if ([string]::IsNullOrWhiteSpace($CpuName)) {
        return $false
    }
    if ($CpuName -match '(?i)\b(?:Celeron|Pentium|Atom|Core\s*(?:\(TM\))?\s*2|N\d+)\b') {
        return $false
    }
    if ($CpuName -match '(?i)\b(?:i[35]-[89]\d{3}(?![UY])|i7-97\d{2})') {
        return $false
    }
    return ($CpuName -match '(?i)(?:\b(?:Xeon|EPYC|Ryzen|Threadripper)\b|Core(?:\(TM\))?\s*i[3579]\b)')
}

function Resolve-AgyTestMaxWorkers {
    [CmdletBinding(PositionalBinding = $false)]
    param(
        [Parameter(Mandatory = $false)][int]$MaxWorkers = 0,
        [Parameter(Mandatory = $false)][switch]$IsCi,
        [Parameter(Mandatory = $false)][AllowNull()][object[]]$Processors = $null,
        [Parameter(Mandatory = $false)][AllowNull()][Nullable[bool]]$HypervisorPresent = $null,
        [Parameter(Mandatory = $false)][int]$LogicalProcessorFallback = 0,
        [Parameter(Mandatory = $false)][AllowNull()][AllowEmptyString()][string]$EnvMaxWorkers = $null,
        [Parameter(Mandatory = $false)][AllowNull()][AllowEmptyString()][string]$EnvCpuSmt = $null
    )

    if ($MaxWorkers -gt 0) {
        return $MaxWorkers
    }

    $rawEnvMax = if ($PSBoundParameters.ContainsKey('EnvMaxWorkers')) {
        $EnvMaxWorkers
    }
    else {
        [System.Environment]::GetEnvironmentVariable('AGY_TEST_MAX_WORKERS', 'Process')
    }
    if (-not [string]::IsNullOrWhiteSpace($rawEnvMax)) {
        $parsedMax = 0
        if ([int]::TryParse($rawEnvMax.Trim(), [ref]$parsedMax) -and $parsedMax -gt 0) {
            return $parsedMax
        }
    }

    $effIsCi = if ($PSBoundParameters.ContainsKey('IsCi')) {
        [bool]$IsCi
    }
    else {
        ($env:CI -eq 'true' -or $env:GITHUB_ACTIONS -eq 'true')
    }
    $reserve = if ($effIsCi) { 0 } else { 1 }

    $hasInjectedProcessors = $PSBoundParameters.ContainsKey('Processors')
    $effProcessors = if ($hasInjectedProcessors) {
        @($Processors)
    }
    else {
        try {
            @(Get-CimInstance -ClassName 'Win32_Processor' -ErrorAction Stop)
        }
        catch {
            @()
        }
    }

    $effHypervisor = if ($PSBoundParameters.ContainsKey('HypervisorPresent') -and $null -ne $HypervisorPresent) {
        [bool]$HypervisorPresent
    }
    elseif ($hasInjectedProcessors) {
        $false
    }
    else {
        try {
            $cs = Get-CimInstance -ClassName 'Win32_ComputerSystem' -ErrorAction Stop | Select-Object -First 1
            if ($null -ne $cs -and $null -ne $cs.HypervisorPresent) { [bool]$cs.HypervisorPresent } else { $false }
        }
        catch {
            $false
        }
    }

    $physicalCores = 0
    $logicalProcessors = 0
    $cpuNames = New-Object System.Collections.Generic.List[string]
    foreach ($proc in @($effProcessors)) {
        if ($null -eq $proc) { continue }
        $nc = Get-OrderCasePropertyValue $proc 'NumberOfCores' $null
        $nl = Get-OrderCasePropertyValue $proc 'NumberOfLogicalProcessors' $null
        $pn = Get-OrderCasePropertyValue $proc 'Name' $null
        if ($null -ne $nc) {
            $ncInt = 0
            if ([int]::TryParse([string]$nc, [ref]$ncInt) -and $ncInt -gt 0) {
                $physicalCores += $ncInt
            }
        }
        if ($null -ne $nl) {
            $nlInt = 0
            if ([int]::TryParse([string]$nl, [ref]$nlInt) -and $nlInt -gt 0) {
                $logicalProcessors += $nlInt
            }
        }
        if (-not [string]::IsNullOrWhiteSpace([string]$pn)) {
            $cpuNames.Add([string]$pn)
        }
    }

    if ($logicalProcessors -le 0) {
        $logicalProcessors = if ($LogicalProcessorFallback -gt 0) {
            $LogicalProcessorFallback
        }
        else {
            [Math]::Max(1, [Environment]::ProcessorCount)
        }
    }

    $effectiveCores = $logicalProcessors
    if ($physicalCores -gt 0 -and $logicalProcessors -gt $physicalCores) {
        $effectiveCores = [Math]::Floor($physicalCores + 0.5 * ($logicalProcessors - $physicalCores))
    }
    else {
        $rawCpuSmt = if ($PSBoundParameters.ContainsKey('EnvCpuSmt')) {
            $EnvCpuSmt
        }
        else {
            [System.Environment]::GetEnvironmentVariable('AGY_CPU_SMT', 'Process')
        }
        $smtHint = $null
        if (-not [string]::IsNullOrWhiteSpace($rawCpuSmt)) {
            switch ($rawCpuSmt.Trim().ToLowerInvariant()) {
                { $_ -in @('1', 'true', 'yes') } { $smtHint = $true; break }
                { $_ -in @('0', 'false', 'no') } { $smtHint = $false; break }
            }
        }

        if ($null -ne $smtHint) {
            $effectiveCores = if ($smtHint) {
                [Math]::Floor(($logicalProcessors / 2.0) * 1.5)
            }
            else {
                $logicalProcessors
            }
        }
        elseif ($effHypervisor) {
            $knownSmt = $false
            foreach ($n in $cpuNames) {
                if (Test-AgyKnownSmtCpuName -CpuName $n) {
                    $knownSmt = $true
                    break
                }
            }
            $effectiveCores = if ($knownSmt) {
                [Math]::Floor(($logicalProcessors / 2.0) * 1.5)
            }
            else {
                $logicalProcessors
            }
        }
        else {
            $effectiveCores = $logicalProcessors
        }
    }

    return [int][Math]::Max(1, [int]$effectiveCores - $reserve)
}

function Read-AgyTestQueueHolderInfo {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$InfoName
    )

    $project = '<unknown>'
    $holderPid = '<unknown>'
    $mmf = $null
    $accessor = $null
    try {
        $mmf = [System.IO.MemoryMappedFiles.MemoryMappedFile]::OpenExisting($InfoName, [System.IO.MemoryMappedFiles.MemoryMappedFileRights]::Read)
        $accessor = $mmf.CreateViewAccessor(0, 4096, [System.IO.MemoryMappedFiles.MemoryMappedFileAccess]::Read)
        $len = $accessor.ReadInt32(0)
        if ($len -ge 4 -and $len -le 4092) {
            $buf = New-Object byte[] $len
            $readCount = $accessor.ReadArray(4, $buf, 0, $len)
            if ($readCount -eq $len) {
                $utf8Strict = New-Object System.Text.UTF8Encoding($false, $true)
                $jsonText = $utf8Strict.GetString($buf)
                $info = $jsonText | ConvertFrom-Json
                if ($null -ne $info) {
                    $projProp = $info.PSObject.Properties['project']
                    if ($null -ne $projProp -and (-not [string]::IsNullOrWhiteSpace([string]$projProp.Value))) {
                        $project = [string]$projProp.Value
                    }
                    $pidProp = $info.PSObject.Properties['pid']
                    if ($null -ne $pidProp -and ($null -ne $pidProp.Value)) {
                        $holderPid = [string]$pidProp.Value
                    }
                }
            }
        }
    }
    catch {}
    finally {
        if ($null -ne $accessor) { try { $accessor.Dispose() } catch {} }
        if ($null -ne $mmf) { try { $mmf.Dispose() } catch {} }
    }

    return [pscustomobject]@{
        Project = $project
        Pid     = $holderPid
    }
}

function Enter-AgyTestRunQueue {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)][string]$ProjectName = '',
        [Parameter(Mandatory = $false)][string]$MutexName = 'Local\Antigravity-TestRun-Queue',
        [Parameter(Mandatory = $false)][ValidateRange(1, 86400)][int]$TimeoutSec = 600,
        [Parameter(Mandatory = $false)][switch]$NoTestQueue,
        [Parameter(Mandatory = $false)][switch]$CiOnly,
        [Parameter(Mandatory = $false)][switch]$Quiet
    )

    $effMutexName = if ([string]::IsNullOrWhiteSpace($MutexName)) { 'Local\Antigravity-TestRun-Queue' } else { $MutexName.Trim() }
    $infoName = "$effMutexName-Info"

    if ($NoTestQueue -or $CiOnly -or $env:CI -eq 'true' -or $env:GITHUB_ACTIONS -eq 'true' -or $env:AGY_TEST_QUEUE_HELD -eq '1') {
        return [pscustomobject]@{
            Held             = $false
            Mutex            = $null
            MemoryMappedFile = $null
            MutexName        = $effMutexName
            InfoName         = $infoName
            WaitSeconds      = 0.0
            Abandoned        = $false
            SavedQueueHeld   = $null
        }
    }

    $mutex = New-Object System.Threading.Mutex($false, $effMutexName)
    $acquired = $false
    $abandoned = $false
    $waitSeconds = 0.0
    $waitSw = [System.Diagnostics.Stopwatch]::StartNew()

    try {
        try {
            $acquired = $mutex.WaitOne(0)
        }
        catch [System.Threading.AbandonedMutexException] {
            $acquired = $true
            $abandoned = $true
        }

        if (-not $acquired) {
            $nextLogSec = 0.0
            $timeoutMs = [double]$TimeoutSec * 1000.0
            while (-not $acquired) {
                $elapsedSec = $waitSw.Elapsed.TotalSeconds
                if ($elapsedSec -ge $nextLogSec) {
                    if (-not $Quiet) {
                        $holder = Read-AgyTestQueueHolderInfo -InfoName $infoName
                        Write-Host ("[test-queue] Waiting for active test run: {0} (PID {1}, elapsed {2}s)..." -f $holder.Project, $holder.Pid, [int][math]::Floor($elapsedSec)) -ForegroundColor Yellow
                    }
                    $nextLogSec = $elapsedSec + 15.0
                }

                $remainingMs = [int][math]::Ceiling($timeoutMs - $waitSw.Elapsed.TotalMilliseconds)
                if ($remainingMs -le 0) {
                    break
                }
                $sliceMs = [math]::Min(1000, $remainingMs)
                try {
                    $acquired = $mutex.WaitOne($sliceMs)
                }
                catch [System.Threading.AbandonedMutexException] {
                    $acquired = $true
                    $abandoned = $true
                }
            }
            if ($acquired) {
                $waitSeconds = [math]::Max(0.001, [math]::Round($waitSw.Elapsed.TotalSeconds, 3))
            }
        }
    }
    catch {
        if ($acquired) {
            try { $mutex.ReleaseMutex() } catch {}
        }
        try { $mutex.Dispose() } catch {}
        throw
    }

    if (-not $acquired) {
        try { $mutex.Dispose() } catch {}
        throw "Timed out after ${TimeoutSec}s waiting for test queue mutex '$effMutexName'."
    }

    $mmf = $null
    $accessor = $null
    try {
        $mmf = [System.IO.MemoryMappedFiles.MemoryMappedFile]::CreateOrOpen($infoName, 4096)
        $accessor = $mmf.CreateViewAccessor(0, 4096, [System.IO.MemoryMappedFiles.MemoryMappedFileAccess]::ReadWrite)
        try {
            $effProject = if ([string]::IsNullOrWhiteSpace($ProjectName)) { 'test' } else { $ProjectName.Trim() }
            $payloadObj = [ordered]@{
                pid          = [int]$PID
                project      = $effProject
                startedAtUtc = [DateTime]::UtcNow.ToString('o', [System.Globalization.CultureInfo]::InvariantCulture)
            }
            $jsonText = $payloadObj | ConvertTo-Json -Depth 2 -Compress
            $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
            $jsonBytes = $utf8NoBom.GetBytes($jsonText)
            if ($jsonBytes.Length -gt 4092) {
                $payloadObj['project'] = $effProject.Substring(0, [math]::Min(128, $effProject.Length))
                $jsonText = $payloadObj | ConvertTo-Json -Depth 2 -Compress
                $jsonBytes = $utf8NoBom.GetBytes($jsonText)
            }
            $accessor.Write(0, [int]$jsonBytes.Length)
            if ($jsonBytes.Length -gt 0) {
                $accessor.WriteArray(4, $jsonBytes, 0, $jsonBytes.Length)
            }
        }
        finally {
            if ($null -ne $accessor) { try { $accessor.Dispose() } catch {} }
        }
    }
    catch {
        if ($null -ne $mmf) { try { $mmf.Dispose() } catch {} }
        try { $mutex.ReleaseMutex() } catch {}
        try { $mutex.Dispose() } catch {}
        throw
    }

    $savedQueueHeld = [System.Environment]::GetEnvironmentVariable('AGY_TEST_QUEUE_HELD', 'Process')
    [System.Environment]::SetEnvironmentVariable('AGY_TEST_QUEUE_HELD', '1', 'Process')

    return [pscustomobject]@{
        Held             = $true
        Mutex            = $mutex
        MemoryMappedFile = $mmf
        MutexName        = $effMutexName
        InfoName         = $infoName
        WaitSeconds      = $waitSeconds
        Abandoned        = $abandoned
        SavedQueueHeld   = $savedQueueHeld
    }
}

function Exit-AgyTestRunQueue {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)][AllowNull()][object]$Handle = $null
    )

    if ($null -eq $Handle) {
        return
    }
    $heldProp = $Handle.PSObject.Properties['Held']
    if ($null -eq $heldProp -or (-not [bool]$heldProp.Value)) {
        return
    }

    if ($Handle.PSObject.Properties['SavedQueueHeld']) {
        [System.Environment]::SetEnvironmentVariable('AGY_TEST_QUEUE_HELD', $Handle.SavedQueueHeld, 'Process')
    }

    $mmf = $null
    if ($Handle.PSObject.Properties['MemoryMappedFile']) {
        $mmf = $Handle.MemoryMappedFile
    }
    if ($null -ne $mmf) {
        try {
            $acc = $mmf.CreateViewAccessor(0, 4, [System.IO.MemoryMappedFiles.MemoryMappedFileAccess]::Write)
            try {
                $acc.Write(0, [int]0)
            }
            finally {
                if ($null -ne $acc) { try { $acc.Dispose() } catch {} }
            }
        }
        catch {}
    }

    $mutex = $null
    if ($Handle.PSObject.Properties['Mutex']) {
        $mutex = $Handle.Mutex
    }
    if ($null -ne $mutex) {
        try { $mutex.ReleaseMutex() } catch {}
        try { $mutex.Dispose() } catch {}
    }
    if ($null -ne $mmf) {
        try { $mmf.Dispose() } catch {}
    }
}

function Invoke-AgyTestSuiteMatrix {
    [CmdletBinding(PositionalBinding = $false)]
    param(
        [Parameter(Mandatory = $true)][object[]]$Suites,
        [Parameter(Mandatory = $true)][string]$ProjectName,
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [Parameter(Mandatory = $false)][string[]]$Only = @(),
        [Parameter(Mandatory = $false)][hashtable]$AliasMap = @{},
        [Parameter(Mandatory = $false)][string[]]$ExcludeNames = @(),
        [Parameter(Mandatory = $false)][Alias('Serial')][switch]$Sequential,
        [Parameter(Mandatory = $false)][ValidateSet('shuffle', 'reverse', 'canonical')][string]$Order = 'shuffle',
        [Parameter(Mandatory = $false)][switch]$OrderExplicit,
        [Parameter(Mandatory = $false)][Nullable[int]]$OrderSeed = $null,
        [Parameter(Mandatory = $false)][switch]$SeedExplicit,
        [Parameter(Mandatory = $false)][switch]$NoRamTemp,
        [Parameter(Mandatory = $false)][switch]$SkipRamScratch,
        [Parameter(Mandatory = $false)][string]$JsonReport = '',
        [Parameter(Mandatory = $false)][switch]$QuietPass,
        [Parameter(Mandatory = $false)][switch]$CiOnly,
        [Parameter(Mandatory = $false)][int]$MaxWorkers = 0,
        [Parameter(Mandatory = $false)][string]$OrderSalt = 'runner-outer',
        [Parameter(Mandatory = $false)][double]$SuiteBudgetSeconds = 60.0,
        [Parameter(Mandatory = $false)][double]$TotalBudgetSeconds = 180.0,
        [Parameter(Mandatory = $false)][double]$MinParallelUtilization = 0.85,
        [Parameter(Mandatory = $false)][switch]$FailFast,
        [Parameter(Mandatory = $false)][string[]]$DrivePool = @(),
        [Parameter(Mandatory = $false)][AllowNull()][scriptblock]$ResolveDrivePool = $null,
        [Parameter(Mandatory = $false)][string]$DrivePoolEnvVar = 'AGY_TEST_DRIVE_POOL',
        [Parameter(Mandatory = $false)][ValidateRange(1, 86400)][int]$TestQueueTimeoutSec = 600,
        [Parameter(Mandatory = $false)][switch]$NoTestQueue,
        [Parameter(Mandatory = $false)][string]$TestQueueMutexName = 'Local\Antigravity-TestRun-Queue',
        [Parameter(Mandatory = $false)][ValidateRange(1, 64)][int]$MaxBrowserWorkers = 2,
        [Parameter(Mandatory = $false)][switch]$SkipMemWarmup,
        [Parameter(Mandatory = $false)][switch]$AlwaysClean,
        [Parameter(Mandatory = $false)][AllowNull()][scriptblock]$ResolveSuiteCommand = $null,
        [Parameter(Mandatory = $false)][AllowNull()][scriptblock]$OnBeforeRun = $null,
        [Parameter(Mandatory = $false)][AllowNull()][scriptblock]$OnSuiteComplete = $null
    )

    $selectedSuites = Resolve-SelectedTestSuites `
        -Suites $Suites `
        -Only $Only `
        -AliasMap $AliasMap `
        -ExcludeNames $ExcludeNames `
        -CiOnly:$CiOnly

    $effQueueTimeoutSec = $TestQueueTimeoutSec
    if (-not $PSBoundParameters.ContainsKey('TestQueueTimeoutSec')) {
        $rawQueueTimeout = [System.Environment]::GetEnvironmentVariable('AGY_TEST_QUEUE_TIMEOUT_SEC', 'Process')
        if (-not [string]::IsNullOrWhiteSpace($rawQueueTimeout)) {
            $parsedQueueTimeout = 0
            if ([int]::TryParse($rawQueueTimeout.Trim(), [ref]$parsedQueueTimeout) -and $parsedQueueTimeout -ge 1 -and $parsedQueueTimeout -le 86400) {
                $effQueueTimeoutSec = $parsedQueueTimeout
            }
        }
    }

    $effMaxBrowserWorkers = $MaxBrowserWorkers
    if (-not $PSBoundParameters.ContainsKey('MaxBrowserWorkers')) {
        $rawMaxBrowser = [System.Environment]::GetEnvironmentVariable('AGY_TEST_MAX_BROWSER_WORKERS', 'Process')
        if (-not [string]::IsNullOrWhiteSpace($rawMaxBrowser)) {
            $parsedMaxBrowser = 0
            if ([int]::TryParse($rawMaxBrowser.Trim(), [ref]$parsedMaxBrowser) -and $parsedMaxBrowser -ge 1 -and $parsedMaxBrowser -le 64) {
                $effMaxBrowserWorkers = $parsedMaxBrowser
            }
        }
    }

    $effSkipMemWarmup = if ($PSBoundParameters.ContainsKey('SkipMemWarmup')) {
        [bool]$SkipMemWarmup
    }
    else {
        ([System.Environment]::GetEnvironmentVariable('AGY_TEST_SKIP_MEM_WARMUP', 'Process') -eq '1')
    }

    $savedOrder = [System.Environment]::GetEnvironmentVariable('AGY_TEST_ORDER', 'Process')
    $savedSeed = [System.Environment]::GetEnvironmentVariable('AGY_TEST_SEED', 'Process')
    $savedModCache = [System.Environment]::GetEnvironmentVariable('PSModuleAnalysisCachePath', 'Process')
    $savedDrivePool = if (-not [string]::IsNullOrWhiteSpace($DrivePoolEnvVar)) { [System.Environment]::GetEnvironmentVariable($DrivePoolEnvVar, 'Process') } else { $null }
    $savedBrowser = [System.Environment]::GetEnvironmentVariable('ANTIGRAVITY_TEST_BROWSER', 'Process')
    $savedNodePath = [System.Environment]::GetEnvironmentVariable('AGY_NODE_PATH', 'Process')
    $savedSidecarLoader = [System.Environment]::GetEnvironmentVariable('SIDECAR_SDK_LOADER', 'Process')
    $savedQueueHeld = [System.Environment]::GetEnvironmentVariable('AGY_TEST_QUEUE_HELD', 'Process')

    $queueHandle = $null
    $queueWaitSeconds = 0.0
    $vmWarmupSeconds = 0.0
    $ramScratch = $null
    $orderCfg = $null
    $results = New-Object System.Collections.Generic.List[object]
    $runningWorkers = New-Object System.Collections.Generic.List[object]
    $persistentWorkers = @{}
    $workerScriptPath = ''
    $slotCacheDirs = New-Object System.Collections.Generic.List[string]
    $parallelWorkersUsed = 1
    $overallSw = $null
    $runState = [pscustomobject]@{
        Failed            = $false
        FirstFailExitCode = $null
    }
    $tryCompleted = $false

    try {
        $queueHandle = Enter-AgyTestRunQueue `
            -ProjectName $ProjectName `
            -MutexName $TestQueueMutexName `
            -TimeoutSec $effQueueTimeoutSec `
            -NoTestQueue:$NoTestQueue `
            -CiOnly:$CiOnly
        $queueWaitSeconds = [double]$queueHandle.WaitSeconds
        if ($queueWaitSeconds -gt 0 -and (-not $QuietPass)) {
            Write-Host ("[test-queue] Acquired after {0:N1}s" -f $queueWaitSeconds) -ForegroundColor Cyan
        }

        $orderCfg = Resolve-TestOrderConfig `
            -Order $Order `
            -OrderExplicit:$OrderExplicit `
            -OrderSeed $OrderSeed `
            -SeedExplicit:$SeedExplicit `
            -Quiet:$QuietPass

        $resolvedDrivePool = if ($null -ne $ResolveDrivePool) {
            & $ResolveDrivePool $selectedSuites
        }
        else {
            $DrivePool
        }
        $freeDrives = New-Object System.Collections.Generic.List[string]
        foreach ($d in @($resolvedDrivePool)) {
            if (-not [string]::IsNullOrWhiteSpace([string]$d)) {
                $freeDrives.Add(([string]$d).Trim().ToUpperInvariant())
            }
        }

        $maxDriveQuota = 0
        foreach ($s in $selectedSuites) {
            $dq = [int](Get-OrderCasePropertyValue $s 'DriveQuota' 0)
            if ($dq -gt $maxDriveQuota) { $maxDriveQuota = $dq }
        }
        if ($maxDriveQuota -gt 0 -and $freeDrives.Count -lt $maxDriveQuota) {
            throw "Insufficient drive pool letters ($($freeDrives.Count) available) for maximum required DriveQuota ($maxDriveQuota)."
        }

        $effMaxWorkers = Resolve-AgyTestMaxWorkers -MaxWorkers $MaxWorkers
        if ($effMaxWorkers -lt 1) { $effMaxWorkers = 1 }
        if ($MaxWorkers -le 0 -and $maxDriveQuota -gt 0 -and $freeDrives.Count -gt 0) {
            $effMaxWorkers = [Math]::Min($effMaxWorkers, [Math]::Max(1, $freeDrives.Count))
        }

        $parallelCount = (@($selectedSuites | Where-Object { -not [bool](Get-OrderCasePropertyValue $_ 'SerialOnly' $false) })).Count
        $browserSuiteCount = (@($selectedSuites | Where-Object { [bool](Get-OrderCasePropertyValue $_ 'RequiresBrowser' $false) })).Count
        $useParallel = (-not $Sequential) -and ($selectedSuites.Count -gt 1)
        $wCount = if ($useParallel) { [math]::Max(1, [math]::Min($effMaxWorkers, $parallelCount)) } else { 1 }
        $bIdeal = if ($useParallel) { [math]::Min($effMaxBrowserWorkers, $browserSuiteCount) } else { [math]::Min(1, $browserSuiteCount) }
        $bMin = if ($browserSuiteCount -gt 0) { 1 } else { 0 }

        $estimatedRamDiskMB = 64 + (32 * $wCount) + (32 * $bIdeal)
        $additionalRamTargetMB = (320 * $wCount) + (448 * $bIdeal)
        $additionalRamMinMB = 320 + (448 * $bMin)

        if ((-not $SkipRamScratch) -and (Get-Command 'Enter-TestRamScratch' -ErrorAction SilentlyContinue)) {
            $enterScratchCmd = Get-Command 'Enter-TestRamScratch' -ErrorAction SilentlyContinue
            $scratchParams = @{
                ProjectName = $ProjectName
                NoRamTemp   = ($NoRamTemp -or $CiOnly)
                Quiet       = $QuietPass
            }
            if ($null -ne $enterScratchCmd -and $enterScratchCmd.Parameters.ContainsKey('EstimatedRamDiskMB')) {
                $scratchParams['EstimatedRamDiskMB'] = $estimatedRamDiskMB
                $scratchParams['AdditionalRamTargetMB'] = $additionalRamTargetMB
                $scratchParams['AdditionalRamMinMB'] = $additionalRamMinMB
                $scratchParams['SkipMemWarmup'] = $effSkipMemWarmup
            }
            $ramScratch = Enter-TestRamScratch @scratchParams
            if ($null -ne $ramScratch -and $ramScratch.PSObject.Properties['VmWarmupSeconds'] -and $null -ne $ramScratch.VmWarmupSeconds) {
                $vmWarmupSeconds = [double]$ramScratch.VmWarmupSeconds
            }
            if ($null -ne $ramScratch -and
                $ramScratch.PSObject.Properties['FallbackReason'] -and
                $ramScratch.FallbackReason -eq 'low-vm-commit' -and
                $ramScratch.PSObject.Properties['VmWarmup'] -and
                $null -ne $ramScratch.VmWarmup -and
                $ramScratch.VmWarmup.PSObject.Properties['FinalFreeCommitMB'] -and
                $null -ne $ramScratch.VmWarmup.FinalFreeCommitMB -and
                [int64]$ramScratch.VmWarmup.FinalFreeCommitMB -lt 768) {
                $useParallel = $false
                Write-Warning ("[TEST-RAM] Degrading test runner to sequential mode due to low VM free commit ({0} MiB < 768 MiB)." -f $ramScratch.VmWarmup.FinalFreeCommitMB)
            }
        }

        $parallelQueue = New-Object System.Collections.Generic.List[object]
        $serialQueue = New-Object System.Collections.Generic.List[object]

        if ($useParallel) {
            $parList = New-Object System.Collections.Generic.List[object]
            $serList = New-Object System.Collections.Generic.List[object]
            foreach ($s in $selectedSuites) {
                if ([bool](Get-OrderCasePropertyValue $s 'SerialOnly' $false)) {
                    $serList.Add($s)
                }
                else {
                    $parList.Add($s)
                }
            }
            if ($parList.Count -gt 0) {
                $preOrderedPar = Get-OrderedTestItems -Items @($parList.ToArray()) -Mode $orderCfg.Mode -Seed $orderCfg.Seed -Salt "$OrderSalt-parallel" -Quiet
                $indexedPar = New-Object System.Collections.Generic.List[object]
                for ($pi = 0; $pi -lt $preOrderedPar.Count; $pi++) {
                    $s = $preOrderedPar[$pi]
                    $indexedPar.Add([pscustomobject]@{
                        Item   = $s
                        Idx    = $pi
                        Weight = [double](Get-OrderCasePropertyValue $s 'Weight' 0)
                    })
                }
                foreach ($entry in @($indexedPar.ToArray() | Sort-Object -Property @{ Expression = { -$_.Weight } }, @{ Expression = { $_.Idx } })) {
                    $parallelQueue.Add($entry.Item)
                }
            }
            if ($serList.Count -gt 0) {
                $orderedSerial = Get-OrderedTestItems -Items @($serList.ToArray()) -Mode $orderCfg.Mode -Seed $orderCfg.Seed -Salt "$OrderSalt-serial" -Quiet
                foreach ($item in $orderedSerial) {
                    $serialQueue.Add($item)
                }
            }
        }
        else {
            $orderedAll = Get-OrderedTestItems -Items $selectedSuites -Mode $orderCfg.Mode -Seed $orderCfg.Seed -Salt $OrderSalt -Quiet
            foreach ($item in $orderedAll) {
                $serialQueue.Add($item)
            }
        }

        $parallelWorkersUsed = if ($useParallel -and $parallelQueue.Count -gt 1) {
            [Math]::Max(1, [Math]::Min($effMaxWorkers, $parallelQueue.Count))
        }
        else {
            1
        }

        if ($vmWarmupSeconds -gt 0 -and (-not $QuietPass)) {
            Write-Host ("[mem-warmup] VM memory warm-up completed in {0:N2}s" -f $vmWarmupSeconds) -ForegroundColor Cyan
        }
        $overallSw = [System.Diagnostics.Stopwatch]::StartNew()

        $needsSidecar = $false
        $needsBrowser = $false
        $needsNode = $false
        foreach ($s in $selectedSuites) {
            if ([bool](Get-OrderCasePropertyValue $s 'UseSidecarLoader' $false) -or [bool](Get-OrderCasePropertyValue $s 'ExposeHostLoaderEnv' $false)) {
                $needsSidecar = $true
            }
            if ([bool](Get-OrderCasePropertyValue $s 'RequiresBrowser' $false)) {
                $needsBrowser = $true
            }
            $sKind = [string](Get-OrderCasePropertyValue $s 'Kind' '')
            $sExplicitFile = [string](Get-OrderCasePropertyValue $s 'FilePath' '')
            $sPath = [string](Get-OrderCasePropertyValue $s 'Path' '')
            $sExt = if (-not [string]::IsNullOrWhiteSpace($sPath)) { [System.IO.Path]::GetExtension($sPath).ToLowerInvariant() } else { '' }
            $isMjs = ($sKind -eq 'mjs') -or ([string]::IsNullOrWhiteSpace($sKind) -and [string]::IsNullOrWhiteSpace($sExplicitFile) -and $sExt -in @('.mjs', '.js'))
            if ($isMjs -or [bool](Get-OrderCasePropertyValue $s 'UsesNode' $false)) {
                $needsNode = $true
            }
        }

        if ((-not $CiOnly) -and $needsSidecar -and [string]::IsNullOrWhiteSpace($env:SIDECAR_SDK_LOADER)) {
            $sidecarUri = Resolve-SidecarSdkLoaderUri -Optional
            if (-not [string]::IsNullOrWhiteSpace($sidecarUri)) {
                $env:SIDECAR_SDK_LOADER = ([System.Uri]$sidecarUri).LocalPath
            }
        }
        if ($needsBrowser -and [string]::IsNullOrWhiteSpace($env:ANTIGRAVITY_TEST_BROWSER)) {
            $browserCmd = Resolve-ChromiumCommand -Optional
            if (-not [string]::IsNullOrWhiteSpace($browserCmd)) {
                $env:ANTIGRAVITY_TEST_BROWSER = $browserCmd
            }
        }
        if ($needsNode -and [string]::IsNullOrWhiteSpace($env:AGY_NODE_PATH)) {
            $nodeCmd = Resolve-AgyNodeCommand -AllowSystemNodeFallback -Optional
            if (-not [string]::IsNullOrWhiteSpace($nodeCmd)) {
                $env:AGY_NODE_PATH = $nodeCmd
            }
        }

        $context = @{
            RepoRoot         = $RepoRoot
            CiOnly           = [bool]$CiOnly
            QuietPass        = [bool]$QuietPass
            OrderCfg         = $orderCfg
            RamScratch       = $ramScratch
            Selected         = $selectedSuites
            QueueWaitSeconds = $queueWaitSeconds
            VmWarmupSeconds  = $vmWarmupSeconds
        }

        if ($null -ne $OnBeforeRun) {
            & $OnBeforeRun $context
        }

        $runId = [Guid]::NewGuid().ToString('N').Substring(0, 8)
        $tempRoot = [System.IO.Path]::GetTempPath()

        $warmModCacheSrc = $null
        if (-not [string]::IsNullOrWhiteSpace($savedModCache) -and [System.IO.File]::Exists($savedModCache)) {
            $warmModCacheSrc = $savedModCache
        }
        elseif (-not [string]::IsNullOrWhiteSpace($env:LOCALAPPDATA)) {
            $defaultModCache = Join-Path $env:LOCALAPPDATA 'Microsoft\Windows\PowerShell\ModuleAnalysisCache'
            if ([System.IO.File]::Exists($defaultModCache)) {
                $warmModCacheSrc = $defaultModCache
            }
        }

        $availableSlots = New-Object System.Collections.Generic.List[int]
        $slotCount = if ($parallelQueue.Count -gt 0) { [Math]::Max(1, $effMaxWorkers) } else { 1 }
        for ($slotIdx = 0; $slotIdx -lt $slotCount; $slotIdx++) {
            $availableSlots.Add($slotIdx)
            if ($null -ne $warmModCacheSrc) {
                $cPath = Join-Path $tempRoot ("agy_ps_cache_{0}_{1}" -f $runId, $slotIdx)
                try {
                    [System.IO.File]::Copy($warmModCacheSrc, $cPath, $true)
                    $slotCacheDirs.Add($cPath)
                }
                catch {}
            }
        }

        $recordCompletion = {
            param($Suite, [int]$ExitCode, [double]$ElapsedSec, [string]$StdoutText, [string]$StderrText, [string]$ExplicitSkip)

            $combinedOut = if (-not [string]::IsNullOrEmpty($StdoutText) -and -not [string]::IsNullOrEmpty($StderrText)) {
                $StdoutText.TrimEnd("`r", "`n") + "`n" + $StderrText
            }
            elseif (-not [string]::IsNullOrEmpty($StdoutText)) {
                $StdoutText
            }
            else {
                $StderrText
            }

            $status = if (-not [string]::IsNullOrWhiteSpace($ExplicitSkip)) {
                'SKIP'
            }
            else {
                Get-SuiteOutcomeStatus -ExitCode $ExitCode -OutputText $combinedOut
            }
            if ($status -eq 'FAIL') {
                $runState.Failed = $true
                if ($null -eq $runState.FirstFailExitCode) {
                    $runState.FirstFailExitCode = if ($ExitCode -ne 0) { $ExitCode } else { 1 }
                }
            }

            $details = if (-not [string]::IsNullOrWhiteSpace($ExplicitSkip)) {
                "SKIP: $ExplicitSkip"
            }
            elseif ($status -eq 'SKIP') {
                $skipLines = @($combinedOut -split "\r?\n" | Where-Object { $_ -match '^(?:\[SKIP\]|SKIP:)' } | Select-Object -First 1)
                if ($skipLines.Count -gt 0) { $skipLines[0].Trim() } else { 'SKIP: skipped' }
            }
            elseif ($status -eq 'FAIL') {
                $errTail = @($combinedOut -split "\r?\n" | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -Last 3)
                if ($errTail.Count -gt 0) { ($errTail -join ' | ') } else { "exit=$ExitCode" }
            }
            else {
                "exit=0"
            }

            $suiteName = [string](Get-OrderCasePropertyValue $Suite 'Name' '')
            if ((-not $QuietPass) -or ($status -eq 'FAIL')) {
                $color = switch ($status) { 'FAIL' { 'Red' }; 'SKIP' { 'Yellow' }; default { 'Cyan' } }
                Write-Host ("==> {0} [{1}] ({2:F2}s)" -f $suiteName, $status, $ElapsedSec) -ForegroundColor $color
                if (-not [string]::IsNullOrWhiteSpace($combinedOut)) {
                    Write-Host ($combinedOut.TrimEnd("`r", "`n"))
                }
            }

            $row = [pscustomobject]@{
                Name           = $suiteName
                Status         = $status
                ElapsedSeconds = $ElapsedSec
                ExitCode       = $ExitCode
                Details        = $details
                Stdout         = $StdoutText
                Stderr         = $StderrText
            }
            $results.Add($row)

            if ($null -ne $OnSuiteComplete) {
                & $OnSuiteComplete $Suite $row $context
            }
            return $row
        }

        if ($parallelQueue.Count -gt 0) {
            if (-not $QuietPass) {
                Write-Host ("Parallel mode: MaxWorkers={0}, MaxBrowserWorkers={1}, Suites={2}" -f $effMaxWorkers, $effMaxBrowserWorkers, $parallelQueue.Count) -ForegroundColor Cyan
            }
            $stopScheduling = $false
            $activeBrowserWorkers = 0
            $isDynamicMemory = if (Get-Command 'Get-VmDynamicMemoryEnabled' -ErrorAction SilentlyContinue) {
                [bool](Get-VmDynamicMemoryEnabled)
            }
            else {
                $false
            }
            $hasSnapCmd = $null -ne (Get-Command 'Get-VmMemorySnapshot' -ErrorAction SilentlyContinue)
            $hasWarmupCmd = $null -ne (Get-Command 'Invoke-VmMemoryWarmup' -ErrorAction SilentlyContinue)

            while ($runningWorkers.Count -gt 0 -or ((-not $stopScheduling) -and $parallelQueue.Count -gt 0)) {
                while ((-not $stopScheduling) -and $availableSlots.Count -gt 0 -and $parallelQueue.Count -gt 0) {
                    if ($runningWorkers.Count -eq 0 -and $isDynamicMemory -and $hasSnapCmd -and $hasWarmupCmd) {
                        $idleSnap = Get-VmMemorySnapshot
                        if ($null -ne $idleSnap -and [int64]$idleSnap.FreeCommitMB -lt 512) {
                            $null = Invoke-VmMemoryWarmup -TargetMB 1024 -Quiet:$QuietPass
                        }
                    }

                    $liveSnap = $null
                    if ($isDynamicMemory -and $runningWorkers.Count -gt 0 -and $hasSnapCmd) {
                        $liveSnap = Get-VmMemorySnapshot
                    }

                    $pickedIndex = -1
                    $sawDriveQuotaFit = $false
                    for ($i = 0; $i -lt $parallelQueue.Count; $i++) {
                        $cand = $parallelQueue[$i]
                        $dq = [int](Get-OrderCasePropertyValue $cand 'DriveQuota' 0)
                        if ($dq -gt $freeDrives.Count) {
                            continue
                        }
                        $sawDriveQuotaFit = $true

                        $candBrowser = [bool](Get-OrderCasePropertyValue $cand 'RequiresBrowser' $false)
                        if ($candBrowser -and ($activeBrowserWorkers -ge $effMaxBrowserWorkers)) {
                            continue
                        }

                        if ($isDynamicMemory -and $runningWorkers.Count -gt 0 -and $null -ne $liveSnap) {
                            $reqCommitMB = if ($candBrowser) { 768 } else { 512 }
                            if ([int64]$liveSnap.FreeCommitMB -lt $reqCommitMB) {
                                continue
                            }
                        }

                        $pickedIndex = $i
                        break
                    }
                    if ($pickedIndex -lt 0) {
                        if ($runningWorkers.Count -eq 0 -and (-not $sawDriveQuotaFit)) {
                            $needQuota = [int](Get-OrderCasePropertyValue $parallelQueue[0] 'DriveQuota' 0)
                            throw "Insufficient drives ($($freeDrives.Count) available) for suite '$(Get-OrderCasePropertyValue $parallelQueue[0] 'Name' '')' (DriveQuota $needQuota)."
                        }
                        break
                    }

                    $suite = $parallelQueue[$pickedIndex]
                    $parallelQueue.RemoveAt($pickedIndex)

                    $spec = Resolve-DefaultSuiteLaunchSpec -Suite $suite -RepoRoot $RepoRoot -CiOnly:$CiOnly -CustomResolver $ResolveSuiteCommand -Context $context
                    $skipReason = [string](Get-OrderCasePropertyValue $spec 'SkipReason' '')
                    if (-not [string]::IsNullOrWhiteSpace($skipReason)) {
                        $null = & $recordCompletion $suite 0 0.0 '' '' $skipReason
                        continue
                    }

                    $suiteRequiresBrowser = [bool](Get-OrderCasePropertyValue $suite 'RequiresBrowser' $false)
                    $slotId = $availableSlots[0]
                    $availableSlots.RemoveAt(0)

                    $dq = [int](Get-OrderCasePropertyValue $suite 'DriveQuota' 0)
                    $leasedDrives = @()
                    if ($dq -gt 0) {
                        $leasedDrives = [string[]]@($freeDrives.GetRange(0, $dq))
                        $freeDrives.RemoveRange(0, $dq)
                    }

                    $procEnv = @{
                        AGY_TEST_ORDER = $orderCfg.Mode
                        AGY_TEST_SEED  = [string]$orderCfg.Seed
                    }
                    if ($slotId -lt $slotCacheDirs.Count) {
                        $procEnv['PSModuleAnalysisCachePath'] = $slotCacheDirs[$slotId]
                    }
                    if (-not [string]::IsNullOrWhiteSpace($DrivePoolEnvVar)) {
                        $procEnv[$DrivePoolEnvVar] = if ($leasedDrives.Count -gt 0) { $leasedDrives -join ',' } else { $null }
                    }
                    $specEnv = Get-OrderCasePropertyValue $spec 'Environment' $null
                    if ($specEnv -is [System.Collections.IDictionary]) {
                        foreach ($ek in $specEnv.Keys) {
                            $procEnv[[string]$ek] = $specEnv[$ek]
                        }
                    }

                    $isPersistentPs1 = $useParallel -and
                        ($null -eq $ResolveSuiteCommand) -and
                        ([bool](Get-OrderCasePropertyValue $spec 'IsPs1File' $false)) -and
                        (-not [bool](Get-OrderCasePropertyValue $suite 'IsolatedProcess' $false))

                    if ($suiteRequiresBrowser) {
                        $activeBrowserWorkers++
                    }

                    if ($isPersistentPs1) {
                        if ([string]::IsNullOrWhiteSpace($workerScriptPath)) {
                            $hostDllPath = Get-AgyWorkerPSHostAssemblyPath -CacheDir $tempRoot
                            $workerScriptPath = Join-Path $tempRoot ("agy_ps_worker_{0}.ps1" -f $runId)
                            New-AgyPs1WorkerScript -Path $workerScriptPath -HostAssemblyPath $hostDllPath
                        }
                        $worker = if ($persistentWorkers.ContainsKey($slotId)) { $persistentWorkers[$slotId] } else { $null }
                        if ($null -eq $worker -or $worker.Process.HasExited) {
                            if ($null -ne $worker) {
                                try { $worker.Process.Dispose() } catch {}
                                $persistentWorkers.Remove($slotId)
                            }
                            $modCacheForSlot = if ($slotId -lt $slotCacheDirs.Count) { $slotCacheDirs[$slotId] } else { '' }
                            try {
                                $worker = Start-AgyPersistentPs1Worker `
                                    -WorkerScriptPath $workerScriptPath `
                                    -WorkingDirectory $RepoRoot `
                                    -SlotId $slotId `
                                    -ModuleCachePath $modCacheForSlot
                                $persistentWorkers[$slotId] = $worker
                            }
                            catch {
                                if ($suiteRequiresBrowser -and $activeBrowserWorkers -gt 0) { $activeBrowserWorkers-- }
                                foreach ($ld in $leasedDrives) { $freeDrives.Add($ld) }
                                $availableSlots.Add($slotId)
                                throw
                            }
                        }

                        $jobId = [Guid]::NewGuid().ToString('N').Substring(0, 12)
                        $jobPayload = ([ordered]@{
                            cmd              = 'run'
                            jobId            = $jobId
                            suitePath        = [string]$spec.SuitePath
                            workingDirectory = [string](Get-OrderCasePropertyValue $spec 'WorkingDirectory' $RepoRoot)
                            arguments        = @([string[]]@(Get-OrderCasePropertyValue $spec 'Ps1Arguments' @()))
                            environment      = $procEnv
                        }) | ConvertTo-Json -Depth 4 -Compress

                        $jobSw = [System.Diagnostics.Stopwatch]::StartNew()
                        try {
                            $worker.IO.BeginJob($jobId)
                            $jobBytes = (New-Object System.Text.UTF8Encoding($false)).GetBytes($jobPayload + "`n")
                            $worker.Process.StandardInput.BaseStream.Write($jobBytes, 0, $jobBytes.Length)
                            $worker.Process.StandardInput.BaseStream.Flush()
                        }
                        catch {
                            if ($suiteRequiresBrowser -and $activeBrowserWorkers -gt 0) { $activeBrowserWorkers-- }
                            Stop-ProcessTreeForce -Process $worker.Process
                            try { $worker.Process.Dispose() } catch {}
                            $persistentWorkers.Remove($slotId)
                            foreach ($ld in $leasedDrives) { $freeDrives.Add($ld) }
                            $availableSlots.Add($slotId)
                            $availableSlots.Sort()
                            $row = & $recordCompletion $suite 1 $jobSw.Elapsed.TotalSeconds '' "Persistent worker dispatch failed: $($_.Exception.Message)" ''
                            if ($FailFast -and $row.Status -eq 'FAIL') {
                                $stopScheduling = $true
                            }
                            continue
                        }

                        $runningWorkers.Add([pscustomobject]@{
                            IsPersistent    = $true
                            Suite           = $suite
                            RequiresBrowser = $suiteRequiresBrowser
                            Worker          = $worker
                            JobId           = $jobId
                            SlotId          = $slotId
                            LeasedDrives    = $leasedDrives
                            TimeoutMs       = [int](Get-OrderCasePropertyValue $spec 'TimeoutMs' 240000)
                            Stopwatch       = $jobSw
                        })
                    }
                    else {
                        $psi = New-AgyProcessStartInfo `
                            -FilePath ([string]$spec.FilePath) `
                            -Arguments ([string[]]@(Get-OrderCasePropertyValue $spec 'Arguments' @())) `
                            -RawArguments ([string](Get-OrderCasePropertyValue $spec 'RawArguments' '')) `
                            -WorkingDirectory ([string](Get-OrderCasePropertyValue $spec 'WorkingDirectory' $RepoRoot)) `
                            -Environment $procEnv

                        $proc = New-Object System.Diagnostics.Process
                        $proc.StartInfo = $psi
                        $started = $false
                        try {
                            $started = $proc.Start()
                            if (-not $started) { throw "Failed starting worker process for '$(Get-OrderCasePropertyValue $suite 'Name' '')'." }
                        }
                        catch {
                            if ($suiteRequiresBrowser -and $activeBrowserWorkers -gt 0) { $activeBrowserWorkers-- }
                            try { $proc.Dispose() } catch {}
                            foreach ($ld in $leasedDrives) { $freeDrives.Add($ld) }
                            $availableSlots.Add($slotId)
                            throw
                        }

                        $runningWorkers.Add([pscustomobject]@{
                            IsPersistent    = $false
                            Suite           = $suite
                            RequiresBrowser = $suiteRequiresBrowser
                            Process         = $proc
                            OutTask         = $proc.StandardOutput.ReadToEndAsync()
                            ErrTask         = $proc.StandardError.ReadToEndAsync()
                            SlotId          = $slotId
                            LeasedDrives    = $leasedDrives
                            TimeoutMs       = [int](Get-OrderCasePropertyValue $spec 'TimeoutMs' 240000)
                            Stopwatch       = [System.Diagnostics.Stopwatch]::StartNew()
                        })
                    }
                }

                if ($runningWorkers.Count -gt 0) {
                    $doneAny = $false
                    for ($i = $runningWorkers.Count - 1; $i -ge 0; $i--) {
                        $w = $runningWorkers[$i]
                        $timedOut = ($w.TimeoutMs -gt 0) -and ($w.Stopwatch.ElapsedMilliseconds -gt $w.TimeoutMs)
                        if ($w.IsPersistent) {
                            $crashed = $w.Worker.Process.HasExited
                            $jobDone = $w.Worker.IO.IsJobDone
                            if ($jobDone -or $timedOut -or $crashed) {
                                $w.Stopwatch.Stop()
                                $sawMarkers = $w.Worker.IO.SawEndMarkers
                                if ($timedOut) {
                                    Stop-ProcessTreeForce -Process $w.Worker.Process
                                    $exitCode = 124
                                    $stdoutText = $w.Worker.IO.TakeStdout()
                                    $stderrText = $w.Worker.IO.TakeStderr()
                                    $stderrText = "$stderrText`nTimed out after $($w.TimeoutMs) ms"
                                    try { $w.Worker.Process.Dispose() } catch {}
                                    $persistentWorkers.Remove($w.SlotId)
                                }
                                elseif (-not $sawMarkers) {
                                    $procExit = 1
                                    try {
                                        [void]$w.Worker.Process.WaitForExit(500)
                                        if ($w.Worker.Process.HasExited -and [int]$w.Worker.Process.ExitCode -ne 0) {
                                            $procExit = [int]$w.Worker.Process.ExitCode
                                        }
                                    }
                                    catch {}
                                    Stop-ProcessTreeForce -Process $w.Worker.Process
                                    $stdoutText = $w.Worker.IO.TakeStdout()
                                    $stderrText = $w.Worker.IO.TakeStderr()
                                    $stderrText = "$stderrText`nPersistent worker exited unexpectedly without job-end markers (exit $procExit)"
                                    $exitCode = $procExit
                                    try { $w.Worker.Process.Dispose() } catch {}
                                    $persistentWorkers.Remove($w.SlotId)
                                }
                                else {
                                    $exitCode = [int]$w.Worker.IO.JobExitCode
                                    $stdoutText = $w.Worker.IO.TakeStdout()
                                    $stderrText = $w.Worker.IO.TakeStderr()
                                    if ($crashed) {
                                        try { $w.Worker.Process.Dispose() } catch {}
                                        $persistentWorkers.Remove($w.SlotId)
                                    }
                                }
                                $runningWorkers.RemoveAt($i)
                                if ($w.RequiresBrowser -and $activeBrowserWorkers -gt 0) { $activeBrowserWorkers-- }
                                foreach ($ld in $w.LeasedDrives) { $freeDrives.Add($ld) }
                                $availableSlots.Add($w.SlotId)
                                $availableSlots.Sort()

                                $row = & $recordCompletion $w.Suite $exitCode $w.Stopwatch.Elapsed.TotalSeconds $stdoutText $stderrText ''
                                if ($FailFast -and $row.Status -eq 'FAIL') {
                                    $stopScheduling = $true
                                }
                                $doneAny = $true
                            }
                        }
                        elseif ($w.Process.HasExited -or $timedOut) {
                            if ($timedOut) {
                                Stop-ProcessTreeForce -Process $w.Process
                            }
                            else {
                                $w.Process.WaitForExit()
                            }
                            $w.Stopwatch.Stop()
                            $exitCode = if ($timedOut) { 124 } else { [int]$w.Process.ExitCode }
                            $stdoutText = if ($w.OutTask.Wait(2000)) { $w.OutTask.Result } else { '' }
                            $stderrText = if ($w.ErrTask.Wait(2000)) { $w.ErrTask.Result } else { '' }
                            if ($timedOut) {
                                $stderrText = "$stderrText`nTimed out after $($w.TimeoutMs) ms"
                            }
                            try { $w.Process.Dispose() } catch {}
                            $runningWorkers.RemoveAt($i)
                            if ($w.RequiresBrowser -and $activeBrowserWorkers -gt 0) { $activeBrowserWorkers-- }
                            foreach ($ld in $w.LeasedDrives) { $freeDrives.Add($ld) }
                            $availableSlots.Add($w.SlotId)
                            $availableSlots.Sort()

                            $row = & $recordCompletion $w.Suite $exitCode $w.Stopwatch.Elapsed.TotalSeconds $stdoutText $stderrText ''
                            if ($FailFast -and $row.Status -eq 'FAIL') {
                                $stopScheduling = $true
                            }
                            $doneAny = $true
                        }
                    }
                    if (-not $doneAny -and $runningWorkers.Count -gt 0) {
                        Start-Sleep -Milliseconds 30
                    }
                }
            }
            Stop-AgyPersistentPs1Pool -Workers $persistentWorkers
        }

        $hadFail = (@($results | Where-Object { $_.Status -eq 'FAIL' })).Count -gt 0
        if ((-not ($FailFast -and $hadFail)) -and $serialQueue.Count -gt 0) {
            foreach ($suite in $serialQueue) {
                $spec = Resolve-DefaultSuiteLaunchSpec -Suite $suite -RepoRoot $RepoRoot -CiOnly:$CiOnly -CustomResolver $ResolveSuiteCommand -Context $context
                $skipReason = [string](Get-OrderCasePropertyValue $spec 'SkipReason' '')
                if (-not [string]::IsNullOrWhiteSpace($skipReason)) {
                    $null = & $recordCompletion $suite 0 0.0 '' '' $skipReason
                    continue
                }

                $dq = [int](Get-OrderCasePropertyValue $suite 'DriveQuota' 0)
                $leasedDrives = @()
                if ($dq -gt 0) {
                    if ($freeDrives.Count -lt $dq) {
                        throw "Insufficient drives ($($freeDrives.Count) available) for suite '$(Get-OrderCasePropertyValue $suite 'Name' '')' (DriveQuota $dq)."
                    }
                    $leasedDrives = [string[]]@($freeDrives.GetRange(0, $dq))
                    $freeDrives.RemoveRange(0, $dq)
                }

                try {
                    $procEnv = @{
                        AGY_TEST_ORDER = $orderCfg.Mode
                        AGY_TEST_SEED  = [string]$orderCfg.Seed
                    }
                    if ($slotCacheDirs.Count -gt 0) {
                        $procEnv['PSModuleAnalysisCachePath'] = $slotCacheDirs[0]
                    }
                    if (-not [string]::IsNullOrWhiteSpace($DrivePoolEnvVar)) {
                        $procEnv[$DrivePoolEnvVar] = if ($leasedDrives.Count -gt 0) { $leasedDrives -join ',' } else { $null }
                    }
                    $specEnv = Get-OrderCasePropertyValue $spec 'Environment' $null
                    if ($specEnv -is [System.Collections.IDictionary]) {
                        foreach ($ek in $specEnv.Keys) {
                            $procEnv[[string]$ek] = $specEnv[$ek]
                        }
                    }

                    $res = Invoke-AgyCapturedProcess `
                        -FilePath ([string]$spec.FilePath) `
                        -Arguments ([string[]]@(Get-OrderCasePropertyValue $spec 'Arguments' @())) `
                        -RawArguments ([string](Get-OrderCasePropertyValue $spec 'RawArguments' '')) `
                        -WorkingDirectory ([string](Get-OrderCasePropertyValue $spec 'WorkingDirectory' $RepoRoot)) `
                        -Environment $procEnv `
                        -TimeoutMs ([int](Get-OrderCasePropertyValue $spec 'TimeoutMs' 240000))

                    $row = & $recordCompletion $suite $res.ExitCode ($res.ElapsedMs / 1000.0) $res.Stdout $res.Stderr ''
                    if ($FailFast -and $row.Status -eq 'FAIL') {
                        break
                    }
                }
                finally {
                    foreach ($ld in $leasedDrives) { $freeDrives.Add($ld) }
                }
            }
        }
        $tryCompleted = $true
    }
    finally {
        if ($null -ne $overallSw) {
            $overallSw.Stop()
        }
        foreach ($w in $runningWorkers) {
            if ($w.IsPersistent) {
                Stop-ProcessTreeForce -Process $w.Worker.Process
                try { $w.Worker.Process.Dispose() } catch {}
            }
            else {
                Stop-ProcessTreeForce -Process $w.Process
                try { $w.Process.Dispose() } catch {}
            }
        }
        Stop-AgyPersistentPs1Pool -Workers $persistentWorkers
        if (-not [string]::IsNullOrWhiteSpace($workerScriptPath) -and [System.IO.File]::Exists($workerScriptPath)) {
            try { [System.IO.File]::Delete($workerScriptPath) } catch {}
        }
        foreach ($cDir in $slotCacheDirs) {
            if ([System.IO.File]::Exists($cDir)) {
                try { [System.IO.File]::Delete($cDir) } catch {}
            }
            elseif ([System.IO.Directory]::Exists($cDir)) {
                if (Get-Command 'Remove-DirectoryReparseSafe' -ErrorAction SilentlyContinue) {
                    try { Remove-DirectoryReparseSafe -Path $cDir } catch {}
                }
                else {
                    try { [System.IO.Directory]::Delete($cDir, $true) } catch {}
                }
            }
        }
        if (-not $tryCompleted) {
            $runState.Failed = $true
            if ($null -eq $runState.FirstFailExitCode) {
                $runState.FirstFailExitCode = 1
            }
        }
        if ($null -ne $ramScratch -and (Get-Command 'Exit-TestRamScratch' -ErrorAction SilentlyContinue)) {
            $effAlwaysClean = [bool]$AlwaysClean -or ([System.Environment]::GetEnvironmentVariable('AGY_TEST_ALWAYS_CLEAN', 'Process') -eq '1')
            $exitCmd = Get-Command 'Exit-TestRamScratch' -ErrorAction SilentlyContinue
            $exitParams = @{
                Handle = $ramScratch
            }
            if ($null -ne $exitCmd) {
                if ($exitCmd.Parameters.ContainsKey('Quiet')) {
                    $exitParams['Quiet'] = ($QuietPass -and (-not $runState.Failed))
                }
                if ($exitCmd.Parameters.ContainsKey('Failed')) {
                    $exitParams['Failed'] = [bool]$runState.Failed
                }
                if ($exitCmd.Parameters.ContainsKey('ExitCode')) {
                    $exitParams['ExitCode'] = $runState.FirstFailExitCode
                }
                if ($exitCmd.Parameters.ContainsKey('AlwaysClean')) {
                    $exitParams['AlwaysClean'] = [bool]$effAlwaysClean
                }
            }
            Exit-TestRamScratch @exitParams
        }
        [System.Environment]::SetEnvironmentVariable('AGY_TEST_ORDER', $savedOrder, 'Process')
        [System.Environment]::SetEnvironmentVariable('AGY_TEST_SEED', $savedSeed, 'Process')
        [System.Environment]::SetEnvironmentVariable('PSModuleAnalysisCachePath', $savedModCache, 'Process')
        if (-not [string]::IsNullOrWhiteSpace($DrivePoolEnvVar)) {
            [System.Environment]::SetEnvironmentVariable($DrivePoolEnvVar, $savedDrivePool, 'Process')
        }
        [System.Environment]::SetEnvironmentVariable('ANTIGRAVITY_TEST_BROWSER', $savedBrowser, 'Process')
        [System.Environment]::SetEnvironmentVariable('AGY_NODE_PATH', $savedNodePath, 'Process')
        [System.Environment]::SetEnvironmentVariable('SIDECAR_SDK_LOADER', $savedSidecarLoader, 'Process')
        [System.Environment]::SetEnvironmentVariable('AGY_TEST_QUEUE_HELD', $savedQueueHeld, 'Process')
        Exit-AgyTestRunQueue -Handle $queueHandle
    }

    $effOrderMode = if ($null -ne $orderCfg) { $orderCfg.Mode } else { $Order.ToLowerInvariant() }
    $effOrderSeed = if ($null -ne $orderCfg) { $orderCfg.Seed } else { $OrderSeed }
    $totalElapsedSeconds = if ($null -ne $overallSw) { $overallSw.Elapsed.TotalSeconds } else { 0.0 }
    $summary = Write-PerfBudgetSummary `
        -Results @($results.ToArray()) `
        -TotalBudgetSeconds $TotalBudgetSeconds `
        -SuiteBudgetSeconds $SuiteBudgetSeconds `
        -TotalElapsedSeconds $totalElapsedSeconds `
        -ParallelWorkers $parallelWorkersUsed `
        -MinParallelUtilization $MinParallelUtilization `
        -JsonReport $JsonReport `
        -OrderMode $effOrderMode `
        -OrderSeed $effOrderSeed `
        -QuietPass:$QuietPass

    return [pscustomobject]@{
        Summary          = $summary
        Results          = @($results.ToArray())
        QueueWaitSeconds = [math]::Round($queueWaitSeconds, 3)
        VmWarmupSeconds  = [math]::Round($vmWarmupSeconds, 3)
    }
}
