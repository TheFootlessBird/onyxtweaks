# ONYX Optimiser - monitor refresh-rate helper.
#   apply  : switch every active monitor to the highest refresh rate the driver offers
#            at its current resolution and colour depth. Each change is tested first
#            (CDS_TEST); the old rate is saved under HKCU:\Software\ONYX-Optimiser\DisplayRefresh,
#            keyed by the monitor itself so a re-plugged screen that gets a new \\.\DISPLAYn
#            number is still matched. Monitors with HDR on, mirror/remote display drivers and
#            Remote Desktop sessions are left alone.
#   revert : restore the rates saved by 'apply' for monitors that are connected now. A monitor
#            that is unplugged keeps its saved rate for the next revert; running it twice is harmless.
#   list   : read-only; print each monitor's current and highest available refresh rate.
# Never throws: each monitor is handled on its own, problems are printed, the exit code is 0.
param([ValidateSet('apply', 'revert', 'list')][string]$Mode = 'list', [string]$StateKey = 'HKCU:\Software\ONYX-Optimiser\DisplayRefresh')

$ErrorActionPreference = 'Stop'
function Say([string]$s) { Write-Output $s }

try {
    if (-not ('OnyxRefresh.DisplayV2' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;

namespace OnyxRefresh {
    public class Monitor {
        public string Device = "";       // \\.\DISPLAYn
        public string Adapter = "";      // adapter description
        public string MonitorId = "";    // device interface path of the monitor ("" when the driver gives none)
        public string MonitorName = "";
        public bool Mirror;
        public bool Remote;
    }

    public static class DisplayV2 {
        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        public struct DEVMODE {
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string dmDeviceName;
            public short dmSpecVersion; public short dmDriverVersion; public short dmSize; public short dmDriverExtra;
            public int dmFields;
            public int dmPositionX; public int dmPositionY; public int dmDisplayOrientation; public int dmDisplayFixedOutput;
            public short dmColor; public short dmDuplex; public short dmYResolution; public short dmTTOption; public short dmCollate;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string dmFormName;
            public short dmLogPixels; public int dmBitsPerPel; public int dmPelsWidth; public int dmPelsHeight;
            public int dmDisplayFlags; public int dmDisplayFrequency;
            public int dmICMMethod; public int dmICMIntent; public int dmMediaType; public int dmDitherType;
            public int dmReserved1; public int dmReserved2; public int dmPanningWidth; public int dmPanningHeight;
        }

        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        public struct DISPLAY_DEVICE {
            public int cb;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string DeviceName;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string DeviceString;
            public int StateFlags;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string DeviceID;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string DeviceKey;
        }

        // DisplayConfig structures (only what is needed to read the HDR / advanced colour state)
        [StructLayout(LayoutKind.Sequential)] public struct LUID { public uint LowPart; public int HighPart; }
        [StructLayout(LayoutKind.Sequential)] public struct PATH_SOURCE { public LUID adapterId; public uint id; public uint modeInfoIdx; public uint statusFlags; }
        [StructLayout(LayoutKind.Sequential)] public struct RATIONAL { public uint Numerator; public uint Denominator; }
        [StructLayout(LayoutKind.Sequential)] public struct PATH_TARGET {
            public LUID adapterId; public uint id; public uint modeInfoIdx; public uint outputTechnology; public uint rotation;
            public uint scaling; public RATIONAL refreshRate; public uint scanLineOrdering; public int targetAvailable; public uint statusFlags;
        }
        [StructLayout(LayoutKind.Sequential)] public struct PATH_INFO { public PATH_SOURCE sourceInfo; public PATH_TARGET targetInfo; public uint flags; }
        [StructLayout(LayoutKind.Sequential, Size = 64)] public struct MODE_INFO { public uint infoType; public uint id; public LUID adapterId; }
        [StructLayout(LayoutKind.Sequential)] public struct INFO_HEADER { public uint type; public uint size; public LUID adapterId; public uint id; }
        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)] public struct SOURCE_NAME {
            public INFO_HEADER header;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string viewGdiDeviceName;
        }
        [StructLayout(LayoutKind.Sequential)] public struct ADVANCED_COLOR { public INFO_HEADER header; public uint value; public uint colorEncoding; public uint bitsPerColorChannel; }

        const int ENUM_CURRENT_SETTINGS = -1;
        const int DISPLAY_DEVICE_ATTACHED_TO_DESKTOP = 0x1;
        const int DISPLAY_DEVICE_MIRRORING_DRIVER = 0x8;
        const int DISPLAY_DEVICE_REMOTE = 0x4000000;
        const uint EDD_GET_DEVICE_INTERFACE_NAME = 0x1;
        const int DM_INTERLACED = 0x2;
        const int DM_DISPLAYFREQUENCY = 0x400000;
        const uint CDS_UPDATEREGISTRY = 0x1;
        const uint CDS_TEST = 0x2;
        const int DISP_CHANGE_SUCCESSFUL = 0;
        const int DISP_CHANGE_RESTART = 1;
        const uint QDC_ONLY_ACTIVE_PATHS = 0x2;
        const int SM_REMOTESESSION = 0x1000;

        [DllImport("user32.dll", CharSet = CharSet.Unicode)]
        static extern bool EnumDisplayDevices(string lpDevice, uint iDevNum, ref DISPLAY_DEVICE lpDisplayDevice, uint dwFlags);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)]
        static extern bool EnumDisplaySettings(string lpszDeviceName, int iModeNum, ref DEVMODE lpDevMode);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)]
        static extern int ChangeDisplaySettingsEx(string lpszDeviceName, ref DEVMODE lpDevMode, IntPtr hwnd, uint dwflags, IntPtr lParam);
        [DllImport("user32.dll")] static extern int GetSystemMetrics(int nIndex);
        [DllImport("user32.dll")] static extern int GetDisplayConfigBufferSizes(uint flags, out uint numPaths, out uint numModes);
        [DllImport("user32.dll")] static extern int QueryDisplayConfig(uint flags, ref uint numPaths, [Out] PATH_INFO[] paths, ref uint numModes, [Out] MODE_INFO[] modes, IntPtr topologyId);
        [DllImport("user32.dll")] static extern int DisplayConfigGetDeviceInfo(ref SOURCE_NAME request);
        [DllImport("user32.dll")] static extern int DisplayConfigGetDeviceInfo(ref ADVANCED_COLOR request);

        static DEVMODE NewMode() {
            DEVMODE m = new DEVMODE();
            m.dmDeviceName = ""; m.dmFormName = "";
            m.dmSize = (short)Marshal.SizeOf(typeof(DEVMODE));
            return m;
        }

        public static bool IsRemoteSession() { return GetSystemMetrics(SM_REMOTESESSION) != 0; }

        // Monitors that are part of the desktop, with the identity of the screen behind each one.
        public static List<Monitor> ActiveDisplays() {
            List<Monitor> list = new List<Monitor>();
            for (uint i = 0; i < 64; i++) {
                DISPLAY_DEVICE d = new DISPLAY_DEVICE();
                d.cb = Marshal.SizeOf(typeof(DISPLAY_DEVICE));
                if (!EnumDisplayDevices(null, i, ref d, 0)) break;
                if ((d.StateFlags & DISPLAY_DEVICE_ATTACHED_TO_DESKTOP) == 0) continue;
                Monitor m = new Monitor();
                m.Device = d.DeviceName ?? ""; m.Adapter = d.DeviceString ?? "";
                m.Mirror = (d.StateFlags & DISPLAY_DEVICE_MIRRORING_DRIVER) != 0;
                m.Remote = (d.StateFlags & DISPLAY_DEVICE_REMOTE) != 0;
                DISPLAY_DEVICE mon = new DISPLAY_DEVICE();
                mon.cb = Marshal.SizeOf(typeof(DISPLAY_DEVICE));
                if (EnumDisplayDevices(d.DeviceName, 0, ref mon, EDD_GET_DEVICE_INTERFACE_NAME)) { m.MonitorId = mon.DeviceID ?? ""; m.MonitorName = mon.DeviceString ?? ""; }
                list.Add(m);
            }
            return list;
        }

        public static int CurrentHz(string device) {
            DEVMODE c = NewMode();
            return EnumDisplaySettings(device, ENUM_CURRENT_SETTINGS, ref c) ? c.dmDisplayFrequency : 0;
        }

        // Highest non-interlaced rate offered at the current resolution and colour depth.
        public static int BestHz(string device) {
            DEVMODE c = NewMode();
            if (!EnumDisplaySettings(device, ENUM_CURRENT_SETTINGS, ref c)) return 0;
            int best = c.dmDisplayFrequency;
            for (int j = 0; j < 4000; j++) {
                DEVMODE m = NewMode();
                if (!EnumDisplaySettings(device, j, ref m)) break;
                if (m.dmPelsWidth == c.dmPelsWidth && m.dmPelsHeight == c.dmPelsHeight &&
                    m.dmBitsPerPel == c.dmBitsPerPel && (m.dmDisplayFlags & DM_INTERLACED) == 0 &&
                    m.dmDisplayFrequency > best && m.dmDisplayFrequency <= 1000) {
                    best = m.dmDisplayFrequency;
                }
            }
            return best;
        }

        // GDI device name -> 2 HDR on, 1 HDR capable but off, 0 no HDR / unknown.
        public static Dictionary<string, int> AdvancedColor() {
            Dictionary<string, int> res = new Dictionary<string, int>(StringComparer.OrdinalIgnoreCase);
            try {
                uint np, nm;
                if (GetDisplayConfigBufferSizes(QDC_ONLY_ACTIVE_PATHS, out np, out nm) != 0 || np == 0) return res;
                PATH_INFO[] paths = new PATH_INFO[np]; MODE_INFO[] modes = new MODE_INFO[nm];
                if (QueryDisplayConfig(QDC_ONLY_ACTIVE_PATHS, ref np, paths, ref nm, modes, IntPtr.Zero) != 0) return res;
                for (int i = 0; i < np; i++) {
                    SOURCE_NAME src = new SOURCE_NAME();
                    src.header.type = 1; src.header.size = (uint)Marshal.SizeOf(typeof(SOURCE_NAME));
                    src.header.adapterId = paths[i].sourceInfo.adapterId; src.header.id = paths[i].sourceInfo.id;
                    if (DisplayConfigGetDeviceInfo(ref src) != 0 || string.IsNullOrEmpty(src.viewGdiDeviceName)) continue;
                    ADVANCED_COLOR ac = new ADVANCED_COLOR();
                    ac.header.type = 9; ac.header.size = (uint)Marshal.SizeOf(typeof(ADVANCED_COLOR));
                    ac.header.adapterId = paths[i].targetInfo.adapterId; ac.header.id = paths[i].targetInfo.id;
                    int st = 0;
                    if (DisplayConfigGetDeviceInfo(ref ac) == 0) { if ((ac.value & 0x2) != 0) st = 2; else if ((ac.value & 0x1) != 0) st = 1; }
                    int prev;
                    if (!res.TryGetValue(src.viewGdiDeviceName, out prev) || st > prev) res[src.viewGdiDeviceName] = st;
                }
            } catch { }
            return res;
        }

        // Changes only the refresh rate; the mode is tested before it is applied.
        // Returns "ok", "restart" (saved, takes effect after a restart), "gone", "rejected:<code>" or "failed:<code>".
        public static string SetHz(string device, int hz) {
            DEVMODE c = NewMode();
            if (!EnumDisplaySettings(device, ENUM_CURRENT_SETTINGS, ref c)) return "gone";
            if (c.dmDisplayFrequency == hz) return "ok";
            c.dmDisplayFrequency = hz;
            c.dmFields = DM_DISPLAYFREQUENCY;
            int t = ChangeDisplaySettingsEx(device, ref c, IntPtr.Zero, CDS_TEST, IntPtr.Zero);
            if (t != DISP_CHANGE_SUCCESSFUL) return "rejected:" + t;
            int r = ChangeDisplaySettingsEx(device, ref c, IntPtr.Zero, CDS_UPDATEREGISTRY, IntPtr.Zero);
            if (r == DISP_CHANGE_SUCCESSFUL) return "ok";
            if (r == DISP_CHANGE_RESTART) return "restart";
            return "failed:" + r;
        }
    }
}
'@
    }
} catch {
    Say ('Refresh helper unavailable on this PC (' + $_.Exception.Message + ') - nothing changed.')
    exit 0
}

# Value names must not hold wildcard characters (\\?\DISPLAY#... has a '?'), so the id is reduced to safe characters.
function Get-SafeId([string]$id) { return ($id -replace '[^A-Za-z0-9#&_.{}-]', '_') }
function Get-SavedName($m) { if ($m.MonitorId) { return 'mon:' + (Get-SafeId $m.MonitorId) } else { return $m.Device } }
function Get-SavedEntries {
    try {
        $p = Get-ItemProperty -Path $StateKey -ErrorAction Stop
        return @($p.PSObject.Properties | Where-Object { ([string]$_.Name).StartsWith('mon:') -or ([string]$_.Name).StartsWith('\\.\DISPLAY') })
    } catch { return @() }
}
# The key is removed only when nothing is left in it (a key with subkeys would make Remove-Item prompt in a hidden window).
function Remove-StateKeyIfEmpty {
    try {
        $k = Get-Item -LiteralPath $StateKey -ErrorAction Stop
        if ($k.ValueCount -eq 0 -and $k.SubKeyCount -eq 0) { Remove-Item -LiteralPath $StateKey -Force -Confirm:$false -ErrorAction SilentlyContinue }
    } catch { }
}
function Get-Label($m) { if ($m.MonitorName -and $m.MonitorName -ne 'Generic PnP Monitor') { return ('{0} ({1})' -f $m.Device, $m.MonitorName) }; return $m.Device }

# One instance at a time: a double-clicked tweak must not save the already-raised rate as "original".
$mutex = $null; $owned = $false
try { $mutex = New-Object System.Threading.Mutex($false, 'Local\ONYX-Optimiser-SetRefresh'); try { $owned = $mutex.WaitOne(30000) } catch [System.Threading.AbandonedMutexException] { $owned = $true } } catch { }
try {
    $remote = $false; try { $remote = [OnyxRefresh.DisplayV2]::IsRemoteSession() } catch { }
    $mons = @(); try { $mons = @([OnyxRefresh.DisplayV2]::ActiveDisplays()) } catch { Say ('Could not list displays: ' + $_.Exception.Message) }
    switch ($Mode) {
        'list' {
            if ($remote) { Say 'Remote Desktop session: these are the remote session''s displays, not the physical screens.' }
            $hdr = @{}; try { $hdr = [OnyxRefresh.DisplayV2]::AdvancedColor() } catch { }
            if ($mons.Count -eq 0) { Say 'No active display found.' }
            foreach ($m in $mons) {
                try {
                    $h = 0; if ($hdr.ContainsKey($m.Device)) { $h = $hdr[$m.Device] }
                    $tags = @(); if ($h -eq 2) { $tags += 'HDR on' }; if ($m.Mirror) { $tags += 'mirror driver' }; if ($m.Remote) { $tags += 'remote' }
                    Say ('{0}: current {1} Hz, highest available {2} Hz{3}' -f (Get-Label $m), [OnyxRefresh.DisplayV2]::CurrentHz($m.Device), [OnyxRefresh.DisplayV2]::BestHz($m.Device), $(if ($tags.Count) { ' [' + ($tags -join ', ') + ']' } else { '' }))
                } catch { Say ('{0}: could not be read ({1})' -f $m.Device, $_.Exception.Message) }
            }
            $saved = @(Get-SavedEntries)
            if ($saved.Count) { Say ('Saved original rates: {0}' -f (@($saved | ForEach-Object { '{0} Hz' -f $_.Value }) -join ', ')) }
        }
        'apply' {
            if ($remote) { Say 'Remote Desktop session: no physical display here, nothing changed.'; break }
            if ($mons.Count -eq 0) { Say 'No active display found - nothing changed.'; break }
            $hdr = @{}; try { $hdr = [OnyxRefresh.DisplayV2]::AdvancedColor() } catch { }
            foreach ($m in $mons) {
                try {
                    if ($m.Mirror -or $m.Remote) { Say ('{0}: skipped (mirror or remote display driver)' -f $m.Device); continue }
                    $cur = [OnyxRefresh.DisplayV2]::CurrentHz($m.Device)
                    $best = [OnyxRefresh.DisplayV2]::BestHz($m.Device)
                    if ($cur -le 1 -or $best -le $cur) { Say ('{0}: already at its highest rate ({1} Hz)' -f (Get-Label $m), $cur); continue }
                    # The legacy mode-change API is not HDR-aware; leave HDR screens to Windows Settings.
                    if ($hdr.ContainsKey($m.Device) -and $hdr[$m.Device] -eq 2) { Say ('{0}: HDR is on, left at {1} Hz - pick {2} Hz in Settings > Display > Advanced display' -f (Get-Label $m), $cur, $best); continue }
                    # Save the original BEFORE changing anything (a "restart required" result already wrote the new mode).
                    $name = Get-SavedName $m; $created = $false
                    try {
                        if (-not (Test-Path -LiteralPath $StateKey)) { New-Item -Path $StateKey -Force | Out-Null }
                        if ($null -eq (Get-ItemProperty -LiteralPath $StateKey -Name $name -ErrorAction SilentlyContinue)) { New-ItemProperty -LiteralPath $StateKey -Name $name -Value $cur -PropertyType DWord -Force | Out-Null; $created = $true }
                    } catch { Say ('{0}: could not save the current rate ({1}) - nothing changed.' -f (Get-Label $m), $_.Exception.Message); continue }
                    $r = [OnyxRefresh.DisplayV2]::SetHz($m.Device, $best)
                    if ($r -eq 'ok') {
                        $now = [OnyxRefresh.DisplayV2]::CurrentHz($m.Device)
                        Say ('{0}: {1} -> {2} Hz' -f (Get-Label $m), $cur, $now)
                    } elseif ($r -eq 'restart') {
                        Say ('{0}: {1} Hz takes effect after a restart' -f (Get-Label $m), $best)
                    } else {
                        if ($created) { try { Remove-ItemProperty -LiteralPath $StateKey -Name $name -Force -ErrorAction SilentlyContinue } catch { } }
                        Say ('{0}: kept {1} Hz ({2} Hz was {3})' -f (Get-Label $m), $cur, $best, $(if ($r -eq 'gone') { 'not possible - display disconnected' } elseif ($r -like 'rejected*') { 'rejected by the driver' } else { 'refused (' + $r + ')' }))
                    }
                } catch { Say ('{0}: skipped - {1}' -f $m.Device, $_.Exception.Message) }
            }
        }
        'revert' {
            if ($remote) { Say 'Remote Desktop session: nothing restored now; the saved rates stay for the next revert on this PC.'; break }
            $entries = @(Get-SavedEntries)
            if ($entries.Count -eq 0) { Say 'Nothing to restore (no saved refresh rates).'; Remove-StateKeyIfEmpty; break }
            foreach ($p in $entries) {
                try {
                    $hz = 0; try { $hz = [int]$p.Value } catch { }
                    if ($hz -le 1 -or $hz -gt 1000) { Remove-ItemProperty -LiteralPath $StateKey -Name $p.Name -Force -ErrorAction SilentlyContinue; Say ('Saved value {0} was not a valid rate - cleared.' -f $p.Value); continue }
                    $m = $null
                    if (([string]$p.Name).StartsWith('mon:')) { $id = ([string]$p.Name).Substring(4); $m = @($mons | Where-Object { $_.MonitorId -and (Get-SafeId $_.MonitorId) -eq $id }) | Select-Object -First 1 }
                    else { $m = @($mons | Where-Object { $_.Device -eq [string]$p.Name }) | Select-Object -First 1 }
                    if (-not $m) { Say ('A monitor saved at {0} Hz is not connected - its rate stays saved for the next revert.' -f $hz); continue }
                    $r = [OnyxRefresh.DisplayV2]::SetHz($m.Device, $hz)
                    if ($r -eq 'ok' -or $r -eq 'restart') {
                        Remove-ItemProperty -LiteralPath $StateKey -Name $p.Name -Force -ErrorAction SilentlyContinue
                        Say ('{0}: restored {1} Hz{2}' -f (Get-Label $m), $hz, $(if ($r -eq 'restart') { ' (after a restart)' } else { '' }))
                    } else { Say ('{0}: could not restore {1} Hz ({2}) - saved value kept' -f (Get-Label $m), $hz, $r) }
                } catch { Say ('{0}: skipped - {1}' -f $p.Name, $_.Exception.Message) }
            }
            Remove-StateKeyIfEmpty
        }
    }
} catch {
    Say ('Refresh helper error: ' + $_.Exception.Message)
} finally {
    if ($mutex) { try { if ($owned) { $mutex.ReleaseMutex() } } catch { }; try { $mutex.Dispose() } catch { } }
}
exit 0
