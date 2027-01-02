#Requires -Version 5.1
<#
.SYNOPSIS
    Win32 handle-based, reparse-safe file and directory deletion helpers.

.DESCRIPTION
    Uses CreateFileW with FILE_FLAG_OPEN_REPARSE_POINT | FILE_FLAG_BACKUP_SEMANTICS,
    GetFileInformationByHandle, FindFirstFileW / FindNextFileW, and
    SetFileInformationByHandle (FileBasicInfo + FileDispositionInfo) so NTFS
    junctions and symlinks are unlinked directly without traversal or TOCTOU races.
#>

Set-StrictMode -Version Latest

# SYNC-INVARIANT [SYNC-EE-RUNNER-SAFEDELETE]: Mirror of EE/runner/Invoke-ElevatedRunner.ps1 (Remove-DirectoryTreeNoFollow, Test-PathSegmentChainNoReparsePoint). Keep both implementations in sync.
function Initialize-AgySafeDeleteType {
    [CmdletBinding()]
    param()

    if (-not ('AntigravityPluginCommon.SafeDeleteNative' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.IO;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;

namespace AntigravityPluginCommon
{
    public static class SafeDeleteNative
    {
        private const uint DELETE = 0x00010000;
        private const uint FILE_READ_ATTRIBUTES = 0x0080;
        private const uint FILE_WRITE_ATTRIBUTES = 0x0100;
        private const uint SYNCHRONIZE = 0x00100000;

        private const uint FILE_SHARE_READ = 0x00000001;
        private const uint FILE_SHARE_WRITE = 0x00000002;
        private const uint FILE_SHARE_DELETE = 0x00000004;
        private const uint OPEN_EXISTING = 3;

        private const uint FILE_FLAG_BACKUP_SEMANTICS = 0x02000000;
        private const uint FILE_FLAG_OPEN_REPARSE_POINT = 0x00200000;

        private const uint FILE_ATTRIBUTE_READONLY = 0x00000001;
        private const uint FILE_ATTRIBUTE_HIDDEN = 0x00000002;
        private const uint FILE_ATTRIBUTE_SYSTEM = 0x00000004;
        private const uint FILE_ATTRIBUTE_DIRECTORY = 0x00000010;
        private const uint FILE_ATTRIBUTE_NORMAL = 0x00000080;
        private const uint FILE_ATTRIBUTE_REPARSE_POINT = 0x00000400;

        private const int FileBasicInfoClass = 0;
        private const int FileDispositionInfoClass = 4;

        private const int ERROR_FILE_NOT_FOUND = 2;
        private const int ERROR_PATH_NOT_FOUND = 3;
        private const int ERROR_ACCESS_DENIED = 5;
        private const int ERROR_NO_MORE_FILES = 18;
        private const int ERROR_SHARING_VIOLATION = 32;
        private const int ERROR_DIR_NOT_EMPTY = 145;

        [StructLayout(LayoutKind.Sequential)]
        private struct FILETIME
        {
            public uint dwLowDateTime;
            public uint dwHighDateTime;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct BY_HANDLE_FILE_INFORMATION
        {
            public uint dwFileAttributes;
            public FILETIME ftCreationTime;
            public FILETIME ftLastAccessTime;
            public FILETIME ftLastWriteTime;
            public uint dwVolumeSerialNumber;
            public uint nFileSizeHigh;
            public uint nFileSizeLow;
            public uint nNumberOfLinks;
            public uint nFileIndexHigh;
            public uint nFileIndexLow;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct FILE_BASIC_INFO
        {
            public long CreationTime;
            public long LastAccessTime;
            public long LastWriteTime;
            public long ChangeTime;
            public uint FileAttributes;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct FILE_DISPOSITION_INFO
        {
            [MarshalAs(UnmanagedType.U1)]
            public bool DeleteFile;
        }

        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        private struct WIN32_FIND_DATAW
        {
            public uint dwFileAttributes;
            public FILETIME ftCreationTime;
            public FILETIME ftLastAccessTime;
            public FILETIME ftLastWriteTime;
            public uint nFileSizeHigh;
            public uint nFileSizeLow;
            public uint dwReserved0;
            public uint dwReserved1;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 260)]
            public string cFileName;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 14)]
            public string cAlternateFileName;
        }

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern SafeFileHandle CreateFileW(
            string lpFileName,
            uint dwDesiredAccess,
            uint dwShareMode,
            IntPtr lpSecurityAttributes,
            uint dwCreationDisposition,
            uint dwFlagsAndAttributes,
            IntPtr hTemplateFile);

        [DllImport("kernel32.dll", SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool GetFileInformationByHandle(
            SafeFileHandle hFile,
            out BY_HANDLE_FILE_INFORMATION lpFileInformation);

        [DllImport("kernel32.dll", SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool SetFileInformationByHandle(
            SafeFileHandle hFile,
            int FileInformationClass,
            IntPtr lpFileInformation,
            uint dwBufferSize);

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern IntPtr FindFirstFileW(
            string lpFileName,
            out WIN32_FIND_DATAW lpFindFileData);

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool FindNextFileW(
            IntPtr hFindFile,
            out WIN32_FIND_DATAW lpFindFileData);

        [DllImport("kernel32.dll", SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool FindClose(IntPtr hFindFile);

        private static string CollapseInternalBackslashes(string value)
        {
            if (string.IsNullOrEmpty(value))
            {
                return string.Empty;
            }
            System.Text.StringBuilder sb = new System.Text.StringBuilder(value.Length);
            bool prevSlash = false;
            for (int i = 0; i < value.Length; i++)
            {
                char ch = value[i];
                if (ch == '\\')
                {
                    if (!prevSlash)
                    {
                        sb.Append(ch);
                        prevSlash = true;
                    }
                }
                else
                {
                    sb.Append(ch);
                    prevSlash = false;
                }
            }
            return sb.ToString();
        }

        private static void ValidateNoDotSegments(string relativeSubPath, string originalPath)
        {
            if (string.IsNullOrEmpty(relativeSubPath))
            {
                return;
            }
            string[] parts = relativeSubPath.Split('\\');
            for (int i = 0; i < parts.Length; i++)
            {
                string seg = parts[i];
                if (seg == "." || seg == "..")
                {
                    throw new ArgumentException("Relative '.' and '..' path segments are not allowed: '" + originalPath + "'.", "path");
                }
            }
        }

        private static string ToExtendedPath(string path)
        {
            string trimmed = path.Trim();
            string norm = trimmed.Replace('/', '\\');

            if (norm == @"\\." || norm.StartsWith(@"\\.\"))
            {
                throw new ArgumentException("Device namespace paths are not supported: '" + path + "'.", "path");
            }

            if (norm.StartsWith(@"\\?\UNC\", StringComparison.OrdinalIgnoreCase))
            {
                string rest = CollapseInternalBackslashes(norm.Substring(8)).TrimEnd('\\');
                string[] parts = rest.Split('\\');
                if (parts.Length < 2 || string.IsNullOrEmpty(parts[0]) || string.IsNullOrEmpty(parts[1]))
                {
                    throw new ArgumentException("Invalid extended UNC path: '" + path + "'.", "path");
                }
                ValidateNoDotSegments(rest, path);
                return @"\\?\UNC\" + rest;
            }

            if (norm.StartsWith(@"\\?\"))
            {
                string rest = CollapseInternalBackslashes(norm.Substring(4));
                if (rest.Length < 3 || !char.IsLetter(rest[0]) || rest[1] != ':' || rest[2] != '\\')
                {
                    throw new ArgumentException("Invalid extended drive path: '" + path + "'.", "path");
                }
                if (rest.Length > 3)
                {
                    rest = rest.TrimEnd('\\');
                }
                ValidateNoDotSegments(rest.Length > 3 ? rest.Substring(3) : string.Empty, path);
                return @"\\?\" + rest;
            }

            if (norm.StartsWith(@"\\"))
            {
                string rest = CollapseInternalBackslashes(norm.Substring(2)).TrimEnd('\\');
                string[] parts = rest.Split('\\');
                if (parts.Length < 2 || string.IsNullOrEmpty(parts[0]) || string.IsNullOrEmpty(parts[1]))
                {
                    throw new ArgumentException("Invalid UNC path: '" + path + "'.", "path");
                }
                ValidateNoDotSegments(rest, path);
                if (norm.Length >= 248)
                {
                    return @"\\?\UNC\" + rest;
                }
                string fullUnc = Path.GetFullPath(@"\\" + rest);
                if (fullUnc.Length > 3)
                {
                    fullUnc = fullUnc.TrimEnd('\\', '/');
                }
                return fullUnc.StartsWith(@"\\") ? @"\\?\UNC\" + fullUnc.Substring(2) : @"\\?\" + fullUnc;
            }

            string collapsed = CollapseInternalBackslashes(norm);
            if (collapsed.Length > 3)
            {
                collapsed = collapsed.TrimEnd('\\');
            }
            bool isDriveRooted = collapsed.Length >= 3 && char.IsLetter(collapsed[0]) && collapsed[1] == ':' && collapsed[2] == '\\';
            if (isDriveRooted)
            {
                ValidateNoDotSegments(collapsed.Length > 3 ? collapsed.Substring(3) : string.Empty, path);
            }
            else
            {
                ValidateNoDotSegments(collapsed, path);
                if (norm.Length >= 248)
                {
                    throw new ArgumentException("Relative paths of 248 characters or more are not supported: '" + path + "'.", "path");
                }
            }

            if (norm.Length >= 248)
            {
                return @"\\?\" + collapsed;
            }

            string full = Path.GetFullPath(trimmed);
            if (full.Length > 3)
            {
                full = full.TrimEnd('\\', '/');
            }
            if (full.StartsWith(@"\\?\"))
            {
                return full;
            }
            if (full.StartsWith(@"\\"))
            {
                return @"\\?\UNC\" + full.Substring(2);
            }
            return @"\\?\" + full;
        }

        private static bool IsNotFoundError(int err)
        {
            return err == ERROR_FILE_NOT_FOUND || err == ERROR_PATH_NOT_FOUND;
        }

        private static SafeFileHandle OpenNoFollowHandle(string extPath, uint access, out int lastError)
        {
            SafeFileHandle handle = CreateFileW(
                extPath,
                access,
                FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                IntPtr.Zero,
                OPEN_EXISTING,
                FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT,
                IntPtr.Zero);
            lastError = handle.IsInvalid ? Marshal.GetLastWin32Error() : 0;
            return handle;
        }

        private static void ClearReadOnlyAttributesByHandle(SafeFileHandle handle, uint currentAttrs)
        {
            uint cleared = currentAttrs & ~(FILE_ATTRIBUTE_READONLY | FILE_ATTRIBUTE_HIDDEN | FILE_ATTRIBUTE_SYSTEM);
            if (cleared == 0)
            {
                cleared = FILE_ATTRIBUTE_NORMAL;
            }
            FILE_BASIC_INFO basic = new FILE_BASIC_INFO();
            basic.FileAttributes = cleared;
            int size = Marshal.SizeOf(typeof(FILE_BASIC_INFO));
            IntPtr ptr = Marshal.AllocHGlobal(size);
            try
            {
                Marshal.StructureToPtr(basic, ptr, false);
                SetFileInformationByHandle(handle, FileBasicInfoClass, ptr, (uint)size);
            }
            finally
            {
                Marshal.FreeHGlobal(ptr);
            }
        }

        private static void DisposePathThroughHandle(SafeFileHandle handle, uint attrs, string displayPath)
        {
            if ((attrs & (FILE_ATTRIBUTE_READONLY | FILE_ATTRIBUTE_HIDDEN | FILE_ATTRIBUTE_SYSTEM)) != 0)
            {
                ClearReadOnlyAttributesByHandle(handle, attrs);
            }

            FILE_DISPOSITION_INFO disp = new FILE_DISPOSITION_INFO();
            disp.DeleteFile = true;
            int size = Marshal.SizeOf(typeof(FILE_DISPOSITION_INFO));
            IntPtr ptr = Marshal.AllocHGlobal(size);
            try
            {
                Marshal.StructureToPtr(disp, ptr, false);
                if (!SetFileInformationByHandle(handle, FileDispositionInfoClass, ptr, (uint)size))
                {
                    int err = Marshal.GetLastWin32Error();
                    if (IsNotFoundError(err))
                    {
                        return;
                    }
                    throw new Win32Exception(err, "Failed deleting '" + displayPath + "' through Win32 handle.");
                }
            }
            finally
            {
                Marshal.FreeHGlobal(ptr);
            }
        }

        private static void DeleteExtendedWithRetries(string extPath, string displayPath, int retries, int retryDelayMs)
        {
            Exception lastEx = null;
            int attempts = Math.Max(1, retries);

            for (int attempt = 1; attempt <= attempts; attempt++)
            {
                try
                {
                    DeleteRecursiveInternal(extPath, displayPath);
                    return;
                }
                catch (Win32Exception ex)
                {
                    lastEx = ex;
                    int code = ex.NativeErrorCode;
                    if ((code == ERROR_SHARING_VIOLATION || code == ERROR_ACCESS_DENIED || code == ERROR_DIR_NOT_EMPTY) && attempt < attempts)
                    {
                        System.Threading.Thread.Sleep(retryDelayMs * attempt);
                        continue;
                    }
                    throw;
                }
            }

            if (lastEx != null)
            {
                throw lastEx;
            }
        }

        public static void DeleteReparseSafe(string path, int retries, int retryDelayMs)
        {
            if (string.IsNullOrWhiteSpace(path))
            {
                throw new ArgumentException("Path must not be empty.", "path");
            }

            string extPath = ToExtendedPath(path);
            DeleteExtendedWithRetries(extPath, path, retries, retryDelayMs);
        }

        public static void ClearDirectoryContentsReparseSafe(string path, string[] excludeNames, int retries, int retryDelayMs)
        {
            if (string.IsNullOrWhiteSpace(path))
            {
                throw new ArgumentException("Path must not be empty.", "path");
            }

            string extPath = ToExtendedPath(path);
            int openErr;
            using (SafeFileHandle handle = OpenNoFollowHandle(extPath, FILE_READ_ATTRIBUTES | SYNCHRONIZE, out openErr))
            {
                if (handle.IsInvalid)
                {
                    if (IsNotFoundError(openErr))
                    {
                        return;
                    }
                    throw new Win32Exception(openErr, "Failed opening directory '" + path + "' without following reparse points.");
                }

                BY_HANDLE_FILE_INFORMATION info;
                if (!GetFileInformationByHandle(handle, out info))
                {
                    throw new Win32Exception(Marshal.GetLastWin32Error(), "GetFileInformationByHandle failed for '" + path + "'.");
                }
                if ((info.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) != 0)
                {
                    throw new InvalidOperationException("Refusing to clear contents of reparse point '" + path + "'.");
                }
                if ((info.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) == 0)
                {
                    throw new InvalidOperationException("Expected directory at '" + path + "', found regular file.");
                }
            }

            ClearChildrenInternal(extPath, path, excludeNames, retries, retryDelayMs);
        }

        private static bool IsExcludedName(string name, string[] excludeNames)
        {
            if (excludeNames == null || excludeNames.Length == 0)
            {
                return false;
            }
            for (int i = 0; i < excludeNames.Length; i++)
            {
                if (!string.IsNullOrEmpty(excludeNames[i]) && string.Equals(name, excludeNames[i], StringComparison.OrdinalIgnoreCase))
                {
                    return true;
                }
            }
            return false;
        }

        private static void ClearChildrenInternal(string extDirPath, string displayDirPath, string[] excludeNames, int retries, int retryDelayMs)
        {
            string searchPattern = extDirPath.EndsWith(@"\") ? extDirPath + "*" : extDirPath + @"\*";
            WIN32_FIND_DATAW findData;
            IntPtr findHandle = FindFirstFileW(searchPattern, out findData);
            if (findHandle == new IntPtr(-1))
            {
                int err = Marshal.GetLastWin32Error();
                if (IsNotFoundError(err) || err == ERROR_NO_MORE_FILES)
                {
                    return;
                }
                throw new Win32Exception(err, "FindFirstFileW failed for '" + displayDirPath + "'.");
            }

            try
            {
                do
                {
                    string name = findData.cFileName;
                    if (name == "." || name == "..")
                    {
                        continue;
                    }
                    if (IsExcludedName(name, excludeNames))
                    {
                        continue;
                    }

                    string childExt = extDirPath.EndsWith(@"\") ? extDirPath + name : extDirPath + @"\" + name;
                    string childDisplay = displayDirPath.EndsWith(@"\") ? displayDirPath + name : displayDirPath + @"\" + name;
                    DeleteExtendedWithRetries(childExt, childDisplay, retries, retryDelayMs);
                } while (FindNextFileW(findHandle, out findData));

                int nextErr = Marshal.GetLastWin32Error();
                if (nextErr != 0 && nextErr != ERROR_NO_MORE_FILES)
                {
                    throw new Win32Exception(nextErr, "FindNextFileW failed for '" + displayDirPath + "'.");
                }
            }
            finally
            {
                FindClose(findHandle);
            }
        }

        private static void DeleteRecursiveInternal(string extPath, string displayPath)
        {
            int openErr;
            uint attrs;
            using (SafeFileHandle handle = OpenNoFollowHandle(extPath, DELETE | FILE_READ_ATTRIBUTES | FILE_WRITE_ATTRIBUTES | SYNCHRONIZE, out openErr))
            {
                if (handle.IsInvalid)
                {
                    if (IsNotFoundError(openErr))
                    {
                        return;
                    }
                    throw new Win32Exception(openErr, "Failed opening '" + displayPath + "' without following reparse points.");
                }

                BY_HANDLE_FILE_INFORMATION info;
                if (!GetFileInformationByHandle(handle, out info))
                {
                    throw new Win32Exception(Marshal.GetLastWin32Error(), "GetFileInformationByHandle failed for '" + displayPath + "'.");
                }

                attrs = info.dwFileAttributes;

                // Never traverse reparse points (junctions, symlinks, mount points) or regular files.
                if ((attrs & FILE_ATTRIBUTE_REPARSE_POINT) != 0 || (attrs & FILE_ATTRIBUTE_DIRECTORY) == 0)
                {
                    DisposePathThroughHandle(handle, attrs, displayPath);
                    return;
                }
            }

            // Real non-reparse directory: delete children first, then re-open without following reparse points and verify again.
            ClearChildrenInternal(extPath, displayPath, null, 1, 0);

            using (SafeFileHandle dirHandle = OpenNoFollowHandle(extPath, DELETE | FILE_READ_ATTRIBUTES | FILE_WRITE_ATTRIBUTES | SYNCHRONIZE, out openErr))
            {
                if (dirHandle.IsInvalid)
                {
                    if (IsNotFoundError(openErr))
                    {
                        return;
                    }
                    throw new Win32Exception(openErr, "Failed reopening directory '" + displayPath + "' for deletion.");
                }

                BY_HANDLE_FILE_INFORMATION dirInfo;
                if (!GetFileInformationByHandle(dirHandle, out dirInfo))
                {
                    throw new Win32Exception(Marshal.GetLastWin32Error(), "GetFileInformationByHandle failed for '" + displayPath + "'.");
                }

                DisposePathThroughHandle(dirHandle, dirInfo.dwFileAttributes, displayPath);
            }
        }
    }
}
'@ -ErrorAction Stop
    }
}

function Assert-SafeDeleteTargetPath {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path
    )

    if ([string]::IsNullOrWhiteSpace($Path)) {
        throw 'Target path for deletion must not be empty or whitespace.'
    }

    $trimmed = $Path.Trim()
    $norm = $trimmed -replace '/', '\'

    if ($norm -eq '\\.' -or $norm.StartsWith('\\.\')) {
        throw "Refusing to delete device namespace path '$Path'."
    }

    if ($norm -match '^\\\\[?.](?:\\UNC)?$' -or $norm -match '^\\\\[?.]\\Volume\{[^}]+\}$') {
        throw "Refusing to delete device or volume root '$Path'."
    }

    $isExtended = $false
    $isExtendedUnc = $false
    if ($norm -match '^(?i)\\\\\?\\UNC\\(.*)$') {
        $isExtended = $true
        $isExtendedUnc = $true
        $rest = [regex]::Replace($Matches[1], '\\+', '\').TrimEnd('\')
        $norm = "\\?\UNC\$rest"
    }
    elseif ($norm -match '^\\\\\?\\(.*)$') {
        $isExtended = $true
        $rest = [regex]::Replace($Matches[1], '\\+', '\')
        if ($rest.Length -gt 3) {
            $rest = $rest.TrimEnd('\')
        }
        $norm = "\\?\$rest"
    }
    elseif ($norm -match '^\\\\(.*)$') {
        $rest = [regex]::Replace($Matches[1], '\\+', '\').TrimEnd('\')
        $norm = "\\$rest"
    }
    else {
        $collapsed = [regex]::Replace($norm, '\\+', '\')
        if ($collapsed.Length -gt 3 -or ($collapsed.Length -eq 3 -and $collapsed -notmatch '^[A-Za-z]:\\$')) {
            $collapsed = $collapsed.TrimEnd('\')
        }
        $norm = $collapsed
    }

    if ($norm -match '^(?i)\\\\\?\\UNC\\[^\\]+(?:\\[^\\]+)?$' -or $norm -match '^\\\\[^\\]+(?:\\[^\\]+)?$') {
        throw "Refusing to delete drive root or UNC share root '$Path'."
    }

    $withoutDevice = if ($isExtendedUnc) {
        $norm.Substring(8)
    }
    elseif ($isExtended) {
        $norm.Substring(4)
    }
    elseif ($norm.StartsWith('\\')) {
        $norm.Substring(2)
    }
    else {
        $norm
    }

    if ([string]::IsNullOrWhiteSpace($withoutDevice)) {
        throw "Refusing to delete unsafe path '$Path'."
    }
    if ($withoutDevice -match '^[A-Za-z]:\\?$') {
        throw "Refusing to delete drive root or UNC share root '$Path'."
    }

    foreach ($seg in ($withoutDevice.TrimEnd('\') -split '\\')) {
        if ($seg -eq '.' -or $seg -eq '..') {
            throw "Refusing to delete unsafe path '$Path'."
        }
    }

    if ($isExtended) {
        if ($isExtendedUnc) {
            if ($norm -notmatch '^(?i)\\\\\?\\UNC\\[^\\]+\\[^\\]+\\.+$') {
                throw "Refusing to delete unsafe extended UNC path '$Path'."
            }
        }
        elseif ($norm -notmatch '^\\\\\?\\[A-Za-z]:\\.+$') {
            throw "Refusing to delete unsafe extended path '$Path'."
        }
        return
    }

    if ($norm.Length -ge 248) {
        if ($norm -notmatch '^(?:[A-Za-z]:\\.+$|\\\\[^\\]+\\[^\\]+\\.+$)') {
            throw "Refusing to delete non-rooted long path '$Path'."
        }
        return
    }

    $full = [System.IO.Path]::GetFullPath($trimmed)
    $root = [System.IO.Path]::GetPathRoot($full)
    if (-not [string]::IsNullOrWhiteSpace($root)) {
        if ($full.TrimEnd('\', '/').Equals($root.TrimEnd('\', '/'), [System.StringComparison]::OrdinalIgnoreCase)) {
            throw "Refusing to delete filesystem root '$Path'."
        }
    }
}

function Remove-DirectoryReparseSafe {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path,

        [Parameter(Mandatory = $false)]
        [ValidateRange(1, 20)]
        [int]$Retries = 3,

        [Parameter(Mandatory = $false)]
        [ValidateRange(0, 5000)]
        [int]$RetryDelayMs = 150
    )

    Assert-SafeDeleteTargetPath -Path $Path
    Initialize-AgySafeDeleteType
    [AntigravityPluginCommon.SafeDeleteNative]::DeleteReparseSafe($Path, $Retries, $RetryDelayMs)
}

function Clear-DirectoryContentsReparseSafe {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path,

        [Parameter(Mandatory = $false)]
        [string[]]$ExcludeNames = @(),

        [Parameter(Mandatory = $false)]
        [ValidateRange(1, 20)]
        [int]$Retries = 3,

        [Parameter(Mandatory = $false)]
        [ValidateRange(0, 5000)]
        [int]$RetryDelayMs = 150
    )

    Assert-SafeDeleteTargetPath -Path $Path
    Initialize-AgySafeDeleteType
    [AntigravityPluginCommon.SafeDeleteNative]::ClearDirectoryContentsReparseSafe($Path, $ExcludeNames, $Retries, $RetryDelayMs)
}
# END SYNC-INVARIANT [SYNC-EE-RUNNER-SAFEDELETE]
