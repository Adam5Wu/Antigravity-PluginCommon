#Requires -Version 5.1
<#
.SYNOPSIS
    Win32 OpenProcess / GetProcessTimes process identity and fail-closed liveness helpers.
#>

Set-StrictMode -Version Latest

if (-not ([System.Management.Automation.PSTypeName]'AgyNativeProc').Type) {
    Add-Type -TypeDefinition @'
using System;
using System.Globalization;
using System.Runtime.InteropServices;

public static class AgyNativeProc {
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

function Get-AgyProcessLiveness {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [int]$ProcessId
    )

    return [AgyNativeProc]::QueryProcess($ProcessId)
}

function Get-AgyProcessStartFileTimeUtc {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [int]$ProcessId
    )

    $info = Get-AgyProcessLiveness -ProcessId $ProcessId
    if ($info.Alive -and (-not $info.Unverified) -and (-not [string]::IsNullOrWhiteSpace($info.StartFileTimeUtc))) {
        return [string]$info.StartFileTimeUtc
    }
    return $null
}
