# memclean.ps1 - ONYX native memory cleaner
# Standby list purge / working-set trim / system file cache / modified page flush.
# Techniques in the spirit of WinMemoryCleaner (Igor Mundstein, GPL) - reimplemented natively.
# Every step reports whether Windows really did it: without the needed privilege (not elevated,
# or stripped by policy) the step is listed as skipped instead of pretending to succeed.
$script:MemCleanReady = $false
if (-not ([System.Management.Automation.PSTypeName]'OnyxMemClean2').Type) {
    try {
        Add-Type -TypeDefinition @"
using System;
using System.Diagnostics;
using System.Runtime.InteropServices;
public static class OnyxMemClean2
{
    [DllImport("psapi.dll", SetLastError = true)]
    static extern bool EmptyWorkingSet(IntPtr hProcess);
    [DllImport("ntdll.dll")]
    static extern int NtSetSystemInformation(int infoClass, ref int info, int length);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool SetSystemFileCacheSize(IntPtr minSize, IntPtr maxSize, int flags);
    [DllImport("kernel32.dll")]
    static extern bool GlobalMemoryStatusEx(ref MEMORYSTATUSEX buffer);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern IntPtr OpenProcess(uint access, bool inherit, int pid);
    [DllImport("advapi32.dll", SetLastError = true)]
    static extern bool OpenProcessToken(IntPtr proc, uint access, out IntPtr token);
    [DllImport("advapi32.dll", SetLastError = true)]
    static extern bool LookupPrivilegeValue(string system, string name, out LUID luid);
    [DllImport("advapi32.dll", SetLastError = true)]
    static extern bool AdjustTokenPrivileges(IntPtr token, bool disableAll, ref TOKEN_PRIVILEGES state, int len, IntPtr prev, IntPtr retLen);
    [DllImport("kernel32.dll")]
    static extern IntPtr GetCurrentProcess();
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool CloseHandle(IntPtr h);
    [StructLayout(LayoutKind.Sequential)]
    public struct MEMORYSTATUSEX { public uint dwLength; public uint dwMemoryLoad; public ulong ullTotalPhys; public ulong ullAvailPhys; public ulong ullTotalPageFile; public ulong ullAvailPageFile; public ulong ullTotalVirtual; public ulong ullAvailVirtual; public ulong ullAvailExtendedVirtual; }
    [StructLayout(LayoutKind.Sequential)]
    struct LUID { public uint LowPart; public int HighPart; }
    [StructLayout(LayoutKind.Sequential)]
    struct LUID_AND_ATTRIBUTES { public LUID Luid; public uint Attributes; }
    [StructLayout(LayoutKind.Sequential)]
    struct TOKEN_PRIVILEGES { public uint PrivilegeCount; public LUID_AND_ATTRIBUTES Privileges; }
    static bool Fill(out MEMORYSTATUSEX m)
    {
        m = new MEMORYSTATUSEX();
        m.dwLength = (uint)Marshal.SizeOf(typeof(MEMORYSTATUSEX));
        return GlobalMemoryStatusEx(ref m);
    }
    public static ulong AvailMB() { MEMORYSTATUSEX m; if (!Fill(out m)) return 0; return m.ullAvailPhys / 1048576UL; }
    public static ulong TotalMB() { MEMORYSTATUSEX m; if (!Fill(out m)) return 0; return m.ullTotalPhys / 1048576UL; }
    public static uint LoadPct() { MEMORYSTATUSEX m; if (!Fill(out m)) return 0; return m.dwMemoryLoad; }
    // true only when the privilege is really enabled: AdjustTokenPrivileges also returns true with
    // ERROR_NOT_ALL_ASSIGNED (1300) when the token does not hold it (not elevated / removed by policy)
    public static bool EnablePrivilege(string name)
    {
        IntPtr token;
        if (!OpenProcessToken(GetCurrentProcess(), 0x28, out token)) return false;
        try {
            LUID luid;
            if (!LookupPrivilegeValue(null, name, out luid)) return false;
            TOKEN_PRIVILEGES tp = new TOKEN_PRIVILEGES();
            tp.PrivilegeCount = 1;
            tp.Privileges.Luid = luid;
            tp.Privileges.Attributes = 2;
            if (!AdjustTokenPrivileges(token, false, ref tp, 0, IntPtr.Zero, IntPtr.Zero)) return false;
            return Marshal.GetLastWin32Error() != 1300;
        } finally { CloseHandle(token); }
    }
    // NTSTATUS: 0 = success, 0xC0000061 = privilege not held
    public static int MemoryListCommand(int command) { int c = command; return NtSetSystemInformation(80, ref c, 4); }
    public static bool FlushFileCache() { return SetSystemFileCacheSize(new IntPtr(-1), new IntPtr(-1), 0); }
    // trims every process it is allowed to open; handles are always closed, protected processes are skipped
    public static int TrimAll(int skipPid)
    {
        int n = 0;
        Process[] all;
        try { all = Process.GetProcesses(); } catch { return 0; }
        foreach (Process p in all)
        {
            try {
                int id = p.Id;
                if (id <= 4 || id == skipPid) continue;
                IntPtr h = OpenProcess(0x1100, false, id);
                if (h == IntPtr.Zero) continue;
                try { if (EmptyWorkingSet(h)) n++; } finally { CloseHandle(h); }
            } catch { } finally { p.Dispose(); }
        }
        return n;
    }
}
"@
        $script:MemCleanReady = $true
    } catch { $script:MemCleanReady = $false }
} else { $script:MemCleanReady = $true }

function Invoke-MemClean {
    param([string[]]$Modes = @('WorkingSet','Standby','FileCache','Modified'))
    if (-not $script:MemCleanReady) { return @{ Ok = $false; FreedMB = 0; AvailMB = 0; Note = 'engine unavailable' } }
    $done = @(); $skipped = @()
    $before = [int64][OnyxMemClean2]::AvailMB()
    if ($Modes -contains 'FileCache') {
        try {
            if (-not [OnyxMemClean2]::EnablePrivilege('SeIncreaseQuotaPrivilege')) { $skipped += 'file cache' }
            elseif ([OnyxMemClean2]::FlushFileCache()) { $done += 'file cache' } else { $skipped += 'file cache' }
        } catch { $skipped += 'file cache' }
    }
    $prof = $false
    if ($Modes -contains 'Modified' -or $Modes -contains 'Standby') {
        try { $prof = [OnyxMemClean2]::EnablePrivilege('SeProfileSingleProcessPrivilege') } catch { $prof = $false }
    }
    if ($Modes -contains 'Modified') {
        try { if ($prof -and [OnyxMemClean2]::MemoryListCommand(3) -eq 0) { $done += 'modified list' } else { $skipped += 'modified list' } } catch { $skipped += 'modified list' }
    }
    if ($Modes -contains 'Standby') {
        try {
            $st = $(if ($prof) { [OnyxMemClean2]::MemoryListCommand(4) } else { -1 })
            if ($prof) { [void][OnyxMemClean2]::MemoryListCommand(5) }
            if ($st -eq 0) { $done += 'standby list' } else { $skipped += 'standby list' }
        } catch { $skipped += 'standby list' }
    }
    if ($Modes -contains 'WorkingSet') {
        try { $n = [OnyxMemClean2]::TrimAll($PID); if ($n -gt 0) { $done += ('working sets (' + $n + ' apps)') } else { $skipped += 'working sets' } } catch { $skipped += 'working sets' }
    }
    Start-Sleep -Milliseconds 300
    $after = [int64][OnyxMemClean2]::AvailMB()
    $note = ''
    if ($skipped.Count) { $note = 'skipped: ' + ($skipped -join ', ') + ' (needs administrator rights)' }
    return @{ Ok = ($done.Count -gt 0); FreedMB = ($after - $before); AvailMB = $after; Note = $note; Done = $done; Skipped = $skipped }
}

function Get-MemSnapshot {
    if (-not $script:MemCleanReady) { return $null }
    try { return @{ Total = [int64][OnyxMemClean2]::TotalMB(); Avail = [int64][OnyxMemClean2]::AvailMB(); Pct = [int][OnyxMemClean2]::LoadPct() } } catch { return $null }
}
