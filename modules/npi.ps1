# NVIDIA DRIVER PROFILES (NVIDIA Profile Inspector 3.0.2.1, bundled in tools\npi)
# - 3 GLOBAL tiers (Base Profile, every game inherits): npi-tier-normal / -medium / -aggressive
# - game profiles that attach to the driver's OWN profile for the game exe: npi-game-<slug>
# - exact revert: before any write the current state of every touched key is saved to
#   npi-backup\<profile>-<hash>.json under the writable state folder; revert re-imports the old values and deletes keys that were unset.
#
# Apply (UI thread, typically 2-5 s):
#   1. a small NVAPI helper (Add-Type, compiled once per session) resolves the profile that owns the game exe
#      (NvAPI_DRS_FindApplicationByName) and reads the current value of every key ONYX may touch;
#   2. the backup is written (atomically) BEFORE anything changes;
#   3. a temp .nip with that exact ProfileName is imported with
#      'nvidiaProfileInspector.exe -silentImport -mergeImport' (merge = only the listed keys change, the
#      profile's other settings and its program list stay untouched);
#   4. keys that must go back to "not set" (revert / tier switch) are removed with
#      NvAPI_DRS_DeleteProfileSetting - the call NPI's own "reset setting" uses;
#   5. every key is re-read and verified; a failed first apply is rolled back.
# Verified facts (NPI 3.0.2.1 IL + read-only NVAPI on an RTX 3050, 2026-11):
#   - plain -silentImport = REPLACE mode (profile reset, user settings not in the .nip deleted, programs not
#     in the .nip removed); -mergeImport only adds/changes the listed keys -> always merge here.
#   - an unknown ProfileName makes NPI CREATE a new empty profile. The pre-6.6 nips used
#     "_GLOBAL_DRIVER_PROFILE (Base Profile)", "Counter-Strike 2" and "Tom Clancy's Rainbow Six Siege"; none
#     exist in the driver DB (real: "Base Profile", "Counter-strike 2", "Tom Clancy's Rainbow Six: Siege",
#     names are case-sensitive), so those imports landed in orphan profiles with no program attached.
#   - VSYNCMODE 0x08416747 = force off, 0x60925292 = application-controlled (the old nips wrote the latter
#     while describing force-off); trilinear optimisation 0 = On, 1 = Off; Ultra Low Latency keys
#     0x0005F543 / 0x10835000 are hidden keys only the extended NvAPI_DRS_GetSetting entry point returns.
#   - NPI -exportCustomized takes ~30 s (scans every profile), so backups are read through NVAPI instead.
# Discipline: Apply/Revert strings are SINGLE-quoted and only call the functions below. ASCII only.

$NpiRootDir = Split-Path -Parent $PSScriptRoot
# app root baked into a function so it resolves the same from any scope or closure
Set-Item -Path 'function:Get-OnyxNpiRoot' -Value ([ScriptBlock]::Create("'" + $NpiRootDir.Replace("'", "''") + "'"))

function Get-OnyxNpiExe { return (Join-Path (Get-OnyxNpiRoot) 'tools\npi\nvidiaProfileInspector.exe') }
function Get-OnyxNpiDir([string]$Sub) {
    $base = $script:StateDir
    if (-not $base) { $base = Join-Path (Get-OnyxNpiRoot) 'data' }
    $leaf = $Sub -replace '^data[\\/]', ''
    $d = Join-Path $base $leaf
    [void][IO.Directory]::CreateDirectory($d)
    return $d
}
function Get-OnyxNpiScriptVar([string]$Name) {
    if (Get-Command Get-ScriptVar -ErrorAction SilentlyContinue) { return (Get-ScriptVar $Name) }
    return (Get-Variable -Name $Name -Scope Script -ValueOnly -ErrorAction SilentlyContinue)
}

# ---------------- setting catalogue (id -> name, NVIDIA default) ----------------
# IDs/values verified against NPI 3.0.2.1 (NVAPI DriverSettings enums + embedded CustomSettingNames.xml)
# and NPI's own exports in tools\npi\CustomProfiles_*.nip. Every key ONYX can write is listed here.
function Get-OnyxNpiCatalog {
    return @{
        '274197361' = @('Power management mode', '5')                       # 1 = prefer maximum performance
        '8102046'   = @('Maximum pre-rendered frames', '0')                 # 1 = Low Latency Mode On
        '390467'    = @('Ultra Low Latency - CPL State', '0')               # 0 off, 1 on, 2 ultra
        '277041152' = @('Ultra Low Latency - Enabled', '0')                 # 1 = ultra
        '1675263'   = @('Shader Cache', '1')
        '11306135'  = @('Shader disk cache maximum size', '16384')          # 4294967295 = unlimited (global-only)
        '6600001'   = @('Preferred refresh rate', '0')                      # 1 = highest available
        '549528094' = @('Threaded optimization', '0')                       # 0 auto, 1 on, 2 off
        '11041231'  = @('Vertical Sync', '1620202130')                      # 0x60925292 app / 0x08416747 force off
        '13510289'  = @('Texture filtering - Quality', '0')                 # 0 quality, 10 perf, 20 high perf
        '3066610'   = @('Texture filtering - Trilinear optimization', '0')  # 0 = On
        '8703344'   = @('Texture filtering - Anisotropic filter optimization', '0')
        '15151633'  = @('Texture filtering - Anisotropic sample optimization', '0')
        '282245910' = @('Anisotropic filtering mode', '0')                  # 0 app, 1 user
        '270426537' = @('Anisotropic filtering setting', '1')               # 1 off, 2/4/8/16
        '276757595' = @('Antialiasing - Mode', '0')                         # 0 app, 1 override
        '282555346' = @('Antialiasing - Setting', '0')                      # 0 none
        '6714153'   = @('Ambient Occlusion', '0')
        '276089202' = @('Enable FXAA', '0')
        '10011052'  = @('Enable sample interleaving (MFAA)', '0')
        '5867816'   = @('Sharpening Filter', '0')
        '283385345' = @('DLSS-SR override', '0')                            # NGX_DLSS_SR_OVERRIDE
        '279951208' = @('DLSS-SR mode', '3')                                # 0 perf, 1 bal, 2 qual, 3 app, 4 DLAA, 5 ultra perf
        '550932728' = @('Vulkan/OpenGL present method', '2')                # 0 native, 1 layered on DXGI, 2 auto
    }
}

# ---------------- global tiers ----------------
# Keys a tier does not list go back to YOUR original value when switching tiers, so
# Normal -> Aggressive -> Normal ends exactly where a plain Normal apply would.
function Get-OnyxNpiTierKeys([string]$Tier) {
    $k = [ordered]@{}
    if ($Tier -eq 'Legacy') {
        $k['274197361'] = '1'; $k['8102046'] = '1'; $k['390467'] = '2'; $k['277041152'] = '1'
        return $k
    }
    # Normal: latency + stability, no visual change
    $k['274197361'] = '1'           # power: prefer maximum performance
    $k['8102046']   = '1'           # low latency mode On (1 queued frame)
    $k['390467']    = '1'
    $k['277041152'] = '0'
    $k['1675263']   = '1'           # shader cache on
    $k['11306135']  = '4294967295'  # shader cache size: unlimited
    $k['6600001']   = '1'           # preferred refresh rate: highest available
    $k['549528094'] = '0'           # threaded optimisation: Auto (driver per-app list)
    if ($Tier -eq 'Normal') { return $k }
    # Medium: + trades most people will not notice
    $k['390467']    = '2'           # low latency mode Ultra
    $k['277041152'] = '1'
    $k['549528094'] = '1'           # threaded optimisation On
    $k['11041231']  = '138504007'   # V-Sync force off (0x08416747)
    $k['13510289']  = '10'          # texture filtering: Performance
    $k['3066610']   = '0'           # trilinear optimisation On
    $k['8703344']   = '1'           # anisotropic filter optimisation On
    $k['15151633']  = '1'           # anisotropic sample optimisation On
    $k['282245910'] = '0'           # AF: application-controlled
    $k['270426537'] = '1'
    $k['276757595'] = '0'           # AA: application-controlled
    $k['282555346'] = '0'
    $k['6714153']   = '0'           # driver ambient occlusion off
    $k['276089202'] = '0'           # FXAA off
    $k['10011052']  = '0'           # MFAA off
    $k['5867816']   = '0'           # legacy NVCP sharpening off
    if ($Tier -eq 'Medium') { return $k }
    # Aggressive: max FPS, visible quality loss
    $k['13510289']  = '20'          # texture filtering: High performance
    $k['282245910'] = '1'           # AF override ...
    $k['270426537'] = '2'           # ... forced to 2x
    $k['276757595'] = '1'           # MSAA override ...
    $k['282555346'] = '0'           # ... forced off (DX9/older titles; DX11/12 games ignore it)
    $k['283385345'] = '1'           # DLSS-SR override on ...
    $k['279951208'] = '0'           # ... Performance mode (50 % render scale) where DLSS is enabled
    return $k
}

# ---------------- game profiles ----------------
# Only game-specific keys; image quality and the (global-only) shader cache size come from the tier.
#   reflex : power prefer-max + shader cache On; Low Latency left to the tier because in-game Reflex
#            overrides the driver setting anyway
#   ll     : same + Low Latency Mode On for titles without (reliable) NVIDIA Reflex
#   ogl    : same + OpenGL threaded optimisation On + present via DXGI swapchain (flip model)
# Fallback = profile name the driver used on 2026-11 (RTX 3050, R5xx) when the live lookup is impossible.
function Get-OnyxNpiGameList {
    $L = New-Object System.Collections.ArrayList
    $add = {
        param($Slug, $Title, $Cat, $Exes, $Fallback, $Kind, $Note)
        [void]$L.Add([pscustomobject]@{ Slug = $Slug; Title = $Title; Cat = $Cat; Exes = @($Exes); Fallback = @($Fallback); Kind = $Kind; Note = $Note; Create = '' })
    }
    & $add 'cs2' 'Counter-Strike 2' 'Game: CS2' @('cs2.exe') @('Counter-strike 2') 'reflex' 'DX11/Vulkan with Reflex: turn NVIDIA Reflex On (+Boost) in-game.'
    & $add 'valorant' 'Valorant' 'Game: Valorant' @('VALORANT-Win64-Shipping.exe') @('Valorant') 'reflex' 'DX11 with Reflex: set Reflex On+Boost and Multithreaded Rendering On in-game.'
    & $add 'fortnite' 'Fortnite' 'Game: Fortnite' @('FortniteClient-Win64-Shipping.exe') @('Fortnite') 'reflex' 'DX11/DX12/Performance mode with Reflex; DX12 shader stutter is helped most by the unlimited shader cache in the NVIDIA tiers.'
    & $add 'apex' 'Apex Legends' 'Game: Apex Legends' @('r5apex.exe', 'r5apex_dx12.exe') @('Apex Legends') 'reflex' 'DX11/DX12 with Reflex: turn Reflex On+Boost in-game.'
    & $add 'cod' 'Call of Duty / Warzone' 'Game: Call of Duty' @('cod25-cod.exe', 'cod24-cod.exe', 'cod23-cod.exe', 'cod22-cod.exe', 'cod.exe') @('Call of Duty: Black Ops 7', 'Call of Duty: Modern Warfare 3 (2023)') 'reflex' 'DX12 with Reflex; covers every CoD exe the driver knows (each title has its own profile).'
    & $add 'overwatch' 'Overwatch 2' 'Game: Overwatch 2' @('Overwatch.exe') @('Overwatch 2') 'reflex' 'DX11 with Reflex: Reflex On+Boost and Reduce Buffering On in-game.'
    & $add 'r6' 'Rainbow Six Siege' 'Game: Rainbow Six Siege' @('RainbowSix.exe', 'RainbowSix_Vulkan.exe', 'RainbowSixGame.exe') @("Tom Clancy's Rainbow Six: Siege") 'reflex' 'DX11/Vulkan with Reflex: set NVIDIA Reflex On+Boost in-game.'
    & $add 'rust' 'Rust' 'Game: Rust' @('RustClient.exe') @('RUST') 'reflex' 'Unity DX11 with Reflex: Reflex On+Boost in-game.'
    & $add 'minecraft' 'Minecraft Java Edition' 'Game: Minecraft' @('javaw.exe') @() 'ogl' 'OpenGL: threaded optimisation is the biggest driver-side win for Java Edition; the DXGI present path gives flip-model presentation (lower latency, G-SYNC and windowed optimisations). javaw.exe has no NVIDIA profile, so ONYX creates "ONYX - Minecraft Java Edition" and Revert deletes it again. Applies to every Java program started with javaw.exe (harmless).'
    & $add 'league' 'League of Legends' 'Game: League of Legends' @('League of Legends.exe') @('League of Legends') 'll' 'DX11 without Reflex and mostly CPU-bound, so the profile pins Low Latency Mode = On (Ultra can cost FPS when the CPU is the limit).'
    & $add 'dota2' 'Dota 2' 'Game: Dota 2' @('dota2.exe') @('Dota 2') 'll' 'DX11/Vulkan, CPU-bound: the profile pins Low Latency Mode = On.'
    & $add 'pubg' 'PUBG: Battlegrounds' 'Game: PUBG' @('TslGame.exe') @("PLAYERUNKNOWN'S BATTLEGROUNDS") 'reflex' 'DX11/DX12 with Reflex: Reflex On+Boost in-game.'
    & $add 'marvel-rivals' 'Marvel Rivals' 'Game: Marvel Rivals' @('Marvel-Win64-Shipping.exe') @('Marvel Rivals') 'reflex' 'UE5 DX12 with Reflex: Reflex On+Boost in-game.'
    & $add 'the-finals' 'The Finals' 'Game: The Finals' @('Discovery.exe') @('The Finals') 'reflex' 'UE5 DX12/DX11 with Reflex: Reflex On+Boost in-game.'
    & $add 'roblox' 'Roblox' 'Game: Roblox' @('RobloxPlayerBeta.exe') @('Roblox VR') 'll' 'DX11 without Reflex: the profile pins Low Latency Mode = On. (The driver files RobloxPlayerBeta.exe under its "Roblox VR" profile.)'
    & $add 'gta5' 'GTA V' 'Game: GTA V' @('GTA5.exe', 'GTA5_Enhanced.exe') @('Grand Theft Auto V', 'Grand Theft Auto V Enhanced') 'll' 'Legacy (DX11, no Reflex) and Enhanced (DX12) have separate driver profiles; both get Low Latency On (active on legacy DX11, ignored by DX12/Reflex).'
    & $add 'rocket-league' 'Rocket League' 'Game: Rocket League' @('RocketLeague.exe') @('Rocket League') 'll' 'DX11 without Reflex: the profile pins Low Latency Mode = On.'
    & $add 'tarkov' 'Escape from Tarkov' 'Game: Escape from Tarkov' @('EscapeFromTarkov.exe') @('Escape From Tarkov') 'reflex' 'Unity DX11 with Reflex: Reflex On+Boost in-game.'
    & $add 'deadlock' 'Deadlock' 'Game: Deadlock' @('deadlock.exe', 'project8.exe') @('Deadlock') 'll' 'Source 2 DX11/Vulkan: the profile pins Low Latency Mode = On (in-game Reflex, where offered, overrides it).'
    & $add 'arc-raiders' 'Arc Raiders' 'Game: Arc Raiders' @('PioneerGame.exe', 'ArcRaiders.exe') @('Arc Raiders') 'reflex' 'UE5 DX12 with Reflex: Reflex On+Boost in-game.'
    & $add 'bf6' 'Battlefield 6' 'Game: Battlefield 6' @('bf6.exe', 'bf6event.exe') @('Battlefield 6') 'reflex' 'DX12 with Reflex: Reflex On+Boost in-game.'
    & $add 'delta-force' 'Delta Force' 'Game: Delta Force' @('DeltaForceClient-Win64-Shipping.exe') @('Delta Force') 'reflex' 'UE DX12/DX11 with Reflex: Reflex On+Boost in-game.'
    & $add 'war-thunder' 'War Thunder' 'Game: War Thunder' @('aces.exe') @('War Thunder') 'll' 'DX11 default renderer: the profile pins Low Latency Mode = On.'
    & $add 'destiny2' 'Destiny 2' 'Game: Destiny 2' @('destiny2.exe') @('Destiny 2') 'll' 'DX11 without Reflex: the profile pins Low Latency Mode = On.'
    foreach ($g in $L) { if ($g.Slug -eq 'minecraft') { $g.Create = 'ONYX - Minecraft Java Edition' } }
    return $L
}
function Get-OnyxNpiGameKeys($Game) {
    $k = [ordered]@{}
    $k['274197361'] = '1'; $k['1675263'] = '1'
    if ($Game.Kind -eq 'll' -or $Game.Kind -eq 'ogl') { $k['8102046'] = '1'; $k['390467'] = '1'; $k['277041152'] = '0' }
    if ($Game.Kind -eq 'ogl') { $k['549528094'] = '1'; $k['550932728'] = '1' }
    return $k
}
$script:OnyxNpiGames = @(Get-OnyxNpiGameList | ForEach-Object { [pscustomobject]@{ Slug = $_.Slug; Title = $_.Title; Exes = @($_.Exes) } })

# ---------------- read-only NVAPI helper (+ the one delete call used by revert) ----------------
# Function IDs and struct sizes/versions verified against NPI 3.0.2.1 NvapiDrsWrapper:
# NVDRS_PROFILE 4116 b (ver 0x11014), NVDRS_APPLICATION_V4 20492 b (ver 0x4500C), NVDRS_SETTING 12320 b (ver 0x13020).
function Test-OnyxNpiNative {
    if ('OnyxNpiNative' -as [type]) { return $true }
    # a failed compile is remembered for this process only (no retry storm on every click)
    if ([AppDomain]::CurrentDomain.GetData('OnyxNpiNativeFailed')) { return $false }
    $src = @'
using System;
using System.Runtime.InteropServices;
public static class OnyxNpiNative {
    [DllImport("nvapi64.dll", EntryPoint = "nvapi_QueryInterface", CallingConvention = CallingConvention.Cdecl)] static extern IntPtr QI64(uint id);
    [DllImport("nvapi.dll", EntryPoint = "nvapi_QueryInterface", CallingConvention = CallingConvention.Cdecl)] static extern IntPtr QI32(uint id);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int D0();
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int D1(out IntPtr h);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int DS(IntPtr h);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int DG(IntPtr h, out IntPtr p);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int DI(IntPtr h, IntPtr p, IntPtr info);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int DF(IntPtr h, IntPtr name, out IntPtr p, IntPtr app);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int DP(IntPtr h, IntPtr name, out IntPtr p);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int DGS(IntPtr h, IntPtr p, uint id, IntPtr setting, ref uint x);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int DDS(IntPtr h, IntPtr p, uint id);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int DDP(IntPtr h, IntPtr p);
    const uint ID_INIT = 0x0150E828, ID_CREATE = 0x0694D52E, ID_DESTROY = 0xDAD9CFF8, ID_LOAD = 0x375DBD6B, ID_SAVE = 0xFCBC7E14;
    const uint ID_GLOBAL = 0x617BFF9F, ID_INFO = 0x61CD6FD6, ID_FINDAPP = 0xEEE566B2, ID_FINDPROF = 0x7E4A9A0B;
    // GetSetting/DeleteProfileSetting: NPI uses the extended entry points first (they also see hidden keys such as
    // Ultra Low Latency 0x0005F543/0x10835000; the public ones return SETTING_NOT_FOUND) - same order here.
    const uint ID_GETSET = 0xEA99498D, ID_GETSET_PUB = 0x73BF8338, ID_DELSET = 0xD20D29DF, ID_DELSET_PUB = 0xE4A26362, ID_DELPROF = 0x17093206;
    const int PROFILE_SIZE = 4116, PROFILE_VER = 0x11014, APP_SIZE = 20492, APP_VER = 0x4500C, SET_SIZE = 12320, SET_VER = 0x13020, USTR = 4096;
    static bool inited;
    static IntPtr QI(uint id) { return IntPtr.Size == 8 ? QI64(id) : QI32(id); }
    static T F<T>(uint id) where T : class {
        IntPtr p = QI(id);
        if (p == IntPtr.Zero) throw new Exception("NVAPI function 0x" + id.ToString("X8") + " unavailable");
        return Marshal.GetDelegateForFunctionPointer(p, typeof(T)) as T;
    }
    static T F2<T>(uint id, uint alt) where T : class {
        IntPtr p = QI(id); if (p == IntPtr.Zero) p = QI(alt);
        if (p == IntPtr.Zero) throw new Exception("NVAPI function 0x" + id.ToString("X8") + " unavailable");
        return Marshal.GetDelegateForFunctionPointer(p, typeof(T)) as T;
    }
    static IntPtr UStr(string s) {
        IntPtr b = Marshal.AllocHGlobal(USTR);
        Marshal.Copy(new byte[USTR], 0, b, USTR);
        if (s == null) s = "";
        if (s.Length > 2047) s = s.Substring(0, 2047);
        char[] c = s.ToCharArray();
        Marshal.Copy(c, 0, b, c.Length);
        return b;
    }
    static IntPtr Open() {
        if (!inited) {
            int st0 = F<D0>(ID_INIT)();
            if (st0 == -6) throw new Exception("no active NVIDIA GPU found (NvAPI_Initialize -6: GPU disabled or driver not loaded)");
            if (st0 != 0) throw new Exception("the NVIDIA driver did not initialise (NvAPI_Initialize returned " + st0 + ") - reinstall the driver");
            inited = true;
        }
        IntPtr hs; int st = F<D1>(ID_CREATE)(out hs);
        if (st != 0) throw new Exception("NvAPI_DRS_CreateSession returned " + st);
        st = F<DS>(ID_LOAD)(hs);
        if (st != 0) { Close(hs); throw new Exception("NvAPI_DRS_LoadSettings returned " + st); }
        return hs;
    }
    static void Close(IntPtr hs) { try { F<DS>(ID_DESTROY)(hs); } catch { } }
    static int FindProfile(IntPtr hs, string name, out IntPtr hp) {
        if (string.IsNullOrEmpty(name)) return F<DG>(ID_GLOBAL)(hs, out hp);
        IntPtr n = UStr(name);
        try { return F<DP>(ID_FINDPROF)(hs, n, out hp); } finally { Marshal.FreeHGlobal(n); }
    }
    static string ProfileInfo(IntPtr hs, IntPtr hp, out int predefined) { int apps; return ProfileInfo(hs, hp, out predefined, out apps); }
    static string ProfileInfo(IntPtr hs, IntPtr hp, out int predefined, out int apps) {
        IntPtr info = Marshal.AllocHGlobal(PROFILE_SIZE);
        try {
            Marshal.Copy(new byte[PROFILE_SIZE], 0, info, PROFILE_SIZE);
            Marshal.WriteInt32(info, 0, PROFILE_VER);
            int st = F<DI>(ID_INFO)(hs, hp, info);
            if (st != 0) throw new Exception("NvAPI_DRS_GetProfileInfo returned " + st);
            predefined = Marshal.ReadInt32(info, 4104); apps = Marshal.ReadInt32(info, 4108);
            return Marshal.PtrToStringUni(new IntPtr(info.ToInt64() + 4));
        } finally { Marshal.FreeHGlobal(info); }
    }
    // query: exe name, "@global" (current global profile) or "@profile:<name>"
    // returns: query \t status \t profileName \t isPredefined
    public static string[] Resolve(string[] queries) {
        string[] res = new string[queries.Length];
        IntPtr hs = Open();
        IntPtr app = Marshal.AllocHGlobal(APP_SIZE);
        try {
            DF findApp = F<DF>(ID_FINDAPP);
            for (int i = 0; i < queries.Length; i++) {
                string q = queries[i] ?? "";
                IntPtr hp = IntPtr.Zero; int st;
                if (q == "@global") st = FindProfile(hs, null, out hp);
                else if (q.StartsWith("@profile:")) st = FindProfile(hs, q.Substring(9), out hp);
                else {
                    Marshal.Copy(new byte[APP_SIZE], 0, app, APP_SIZE);
                    Marshal.WriteInt32(app, 0, APP_VER);
                    IntPtr n = UStr(q);
                    try { st = findApp(hs, n, out hp, app); } finally { Marshal.FreeHGlobal(n); }
                }
                if (st != 0 || hp == IntPtr.Zero) { res[i] = q + "\t" + st + "\t\t"; continue; }
                int pre; string name = ProfileInfo(hs, hp, out pre);
                res[i] = q + "\t0\t" + name + "\t" + pre;
            }
        } finally { Marshal.FreeHGlobal(app); Close(hs); }
        return res;
    }
    // one session for several profiles. Lines: profileIndex \t id \t status \t location \t isCurrentPredefined \t type \t currentDword
    // (location 0 = set in THIS profile); "profileIndex \t PROFILE \t status" when the profile does not exist
    public static string[] ReadMany(string[] profiles, uint[] ids) {
        System.Collections.Generic.List<string> res = new System.Collections.Generic.List<string>();
        IntPtr hs = Open();
        IntPtr buf = Marshal.AllocHGlobal(SET_SIZE);
        try {
            DGS get = F2<DGS>(ID_GETSET, ID_GETSET_PUB);
            for (int p = 0; p < profiles.Length; p++) {
                IntPtr hp; int st = FindProfile(hs, profiles[p], out hp);
                if (st != 0 || hp == IntPtr.Zero) { res.Add(p + "\tPROFILE\t" + st); continue; }
                int pre0; res.Add(p + "\tNAME\t" + ProfileInfo(hs, hp, out pre0) + "\t" + pre0);
                for (int i = 0; i < ids.Length; i++) {
                    Marshal.Copy(new byte[SET_SIZE], 0, buf, SET_SIZE);
                    Marshal.WriteInt32(buf, 0, SET_VER);
                    uint x = 0; int s = get(hs, hp, ids[i], buf, ref x);
                    if (s != 0) { res.Add(p + "\t" + ids[i] + "\t" + s); continue; }
                    int type = Marshal.ReadInt32(buf, 4104), loc = Marshal.ReadInt32(buf, 4108), pre = Marshal.ReadInt32(buf, 4112);
                    string val = type == 0 ? ((uint)Marshal.ReadInt32(buf, 8220)).ToString() : "";
                    res.Add(p + "\t" + ids[i] + "\t0\t" + loc + "\t" + pre + "\t" + type + "\t" + val);
                }
            }
            return res.ToArray();
        } finally { Marshal.FreeHGlobal(buf); Close(hs); }
    }
    // deletes only keys that are user-set in THIS profile (location 0, not predefined);
    // a predefined key returns to NVIDIA's value, an unset key inherits again. Returns count deleted.
    public static int DeleteUserSettings(string profile, uint[] ids) {
        IntPtr hs = Open();
        IntPtr buf = Marshal.AllocHGlobal(SET_SIZE);
        try {
            IntPtr hp; int st = FindProfile(hs, profile, out hp);
            if (st != 0 || hp == IntPtr.Zero) return 0;
            DGS get = F2<DGS>(ID_GETSET, ID_GETSET_PUB); DDS del = F2<DDS>(ID_DELSET, ID_DELSET_PUB);
            int n = 0;
            foreach (uint id in ids) {
                Marshal.Copy(new byte[SET_SIZE], 0, buf, SET_SIZE);
                Marshal.WriteInt32(buf, 0, SET_VER);
                uint x = 0; if (get(hs, hp, id, buf, ref x) != 0) continue;
                if (Marshal.ReadInt32(buf, 4108) != 0 || Marshal.ReadInt32(buf, 4112) != 0) continue;
                int s = del(hs, hp, id);
                if (s != 0) throw new Exception("NvAPI_DRS_DeleteProfileSetting(" + id + ") returned " + s);
                n++;
            }
            if (n > 0) { int s2 = F<DS>(ID_SAVE)(hs); if (s2 != 0) throw new Exception("NvAPI_DRS_SaveSettings returned " + s2); }
            return n;
        } finally { Marshal.FreeHGlobal(buf); Close(hs); }
    }
    // removes a user-created profile, never a predefined NVIDIA one. onlyIfEmpty: only when it has no programs
    // (orphans left by the pre-6.6 nips); otherwise the name must start with "ONYX - ".
    public static bool DeleteUserProfile(string profile, bool onlyIfEmpty) {
        if (string.IsNullOrEmpty(profile) || (!onlyIfEmpty && !profile.StartsWith("ONYX - "))) return false;
        IntPtr hs = Open();
        try {
            IntPtr hp; if (FindProfile(hs, profile, out hp) != 0 || hp == IntPtr.Zero) return false;
            int pre, apps; ProfileInfo(hs, hp, out pre, out apps);
            if (pre != 0 || (onlyIfEmpty && apps != 0)) return false;
            int s = F<DDP>(ID_DELPROF)(hs, hp);
            if (s != 0) throw new Exception("NvAPI_DRS_DeleteProfile returned " + s);
            s = F<DS>(ID_SAVE)(hs);
            if (s != 0) throw new Exception("NvAPI_DRS_SaveSettings returned " + s);
            return true;
        } finally { Close(hs); }
    }
}
'@
    try { Add-Type -TypeDefinition $src -Language CSharp -ErrorAction Stop | Out-Null; return $true } catch { [AppDomain]::CurrentDomain.SetData('OnyxNpiNativeFailed', $true); return $false }
}

# ---------------- environment checks (return '' when fine, else a short reason) ----------------
function Test-OnyxNpiEnvironment {
    $dll = if ([IntPtr]::Size -eq 8) { 'nvapi64.dll' } else { 'nvapi.dll' }
    if (-not [IO.File]::Exists((Join-Path ([Environment]::GetFolderPath('System')) $dll))) { return ('no NVIDIA driver on this PC (' + $dll + ' is not installed) - NVIDIA profiles need an NVIDIA GPU with its driver') }
    $admin = $false
    try { $admin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator) } catch { }
    if (-not $admin) { return 'administrator rights are required to change NVIDIA driver profiles' }
    if (-not (Test-OnyxNpiNative)) { return 'the NVIDIA driver helper could not be compiled here (C# compiler blocked by policy) - ONYX will not change profiles it cannot back up' }
    return ''
}
function Test-OnyxNpiInspector {
    $exe = Get-OnyxNpiExe
    if (-not [IO.File]::Exists($exe)) { return 'tools\npi\nvidiaProfileInspector.exe is missing (antivirus quarantine or incomplete extract) - restore it or re-extract ONYX' }
    try { if ((New-Object IO.FileInfo($exe)).Length -lt 100000) { return 'tools\npi\nvidiaProfileInspector.exe is damaged - re-extract ONYX' } } catch { }
    $rel = 0
    try { $rel = [int](Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\NET Framework Setup\NDP\v4\Full' -Name Release -ErrorAction Stop).Release } catch { }
    if ($rel -gt 0 -and $rel -lt 528040) { return 'NVIDIA Profile Inspector needs .NET Framework 4.8 (install it from Windows Update)' }
    if (@(Get-Process -Name 'nvidiaProfileInspector' -ErrorAction SilentlyContinue).Count -gt 0) { return 'NVIDIA Profile Inspector is open - close it and try again' }
    return ''
}
# one profile change at a time (double clicks, assistant + UI); re-entrant on the same thread
function Invoke-OnyxNpiLocked([scriptblock]$Body) {
    $mx = $null; $own = $false
    try {
        $mx = New-Object System.Threading.Mutex($false, 'Local\OnyxNpiProfiles')
        try { $own = $mx.WaitOne(60000) } catch [System.Threading.AbandonedMutexException] { $own = $true }
    } catch { $mx = $null }
    if ($mx -and -not $own) { $mx.Dispose(); throw 'another NVIDIA profile change is still running - try again in a moment' }
    try { return (& $Body) }
    finally { if ($own) { try { $mx.ReleaseMutex() } catch { } }; if ($mx) { $mx.Dispose() } }
}

# ---------------- backup / nip / import plumbing ----------------
function Get-OnyxNpiBackupPath([string]$ProfileName) {
    $safe = ($ProfileName -replace '[^A-Za-z0-9 _\-\.\(\)]', '_').Trim()
    if ($safe.Length -gt 60) { $safe = $safe.Substring(0, 60) }
    if (-not $safe) { $safe = 'profile' }
    [long]$h = 17
    foreach ($ch in $ProfileName.ToCharArray()) { $h = ($h * 31 + [int]$ch) % 2147483647 }
    return (Join-Path (Get-OnyxNpiDir 'data\npi-backup') ($safe + '-' + $h.ToString('x8') + '.json'))
}
function Read-OnyxNpiBackup([string]$ProfileName) {
    $p = Get-OnyxNpiBackupPath $ProfileName
    if (-not [IO.File]::Exists($p)) { return $null }
    $j = $null
    try { $j = [IO.File]::ReadAllText($p) | ConvertFrom-Json } catch { }
    if (-not $j -or [string]$j.Profile -cne $ProfileName) { throw ('backup ' + [IO.Path]::GetFileName($p) + ' is unreadable - ONYX will not overwrite it (it holds your original NVIDIA values)') }
    return [pscustomobject]@{
        Profile = [string]$j.Profile; Groups = @($j.Groups | Where-Object { $_ } | ForEach-Object { [string]$_ }); Owner = [string]$j.Owner
        Created = [bool]$j.Created; Exes = @($j.Exes | Where-Object { $_ } | ForEach-Object { [string]$_ }); Time = [string]$j.Time
        Keys = @($j.Keys | Where-Object { $_ -and $_.Id } | ForEach-Object { [pscustomobject]@{ Id = [string]$_.Id; State = [string]$_.State; Value = [string]$_.Value; Type = [int]$_.Type } })
    }
}
function Save-OnyxNpiBackup($Bk) {
    $p = Get-OnyxNpiBackupPath $Bk.Profile
    $tmp = $p + '.tmp'
    [IO.File]::WriteAllText($tmp, ($Bk | ConvertTo-Json -Depth 5), (New-Object System.Text.UTF8Encoding($false)))
    if ([IO.File]::Exists($p)) {
        try { [IO.File]::Replace($tmp, $p, $null) } catch { [IO.File]::Copy($tmp, $p, $true); [IO.File]::Delete($tmp) }
    } else { [IO.File]::Move($tmp, $p) }
}
function Remove-OnyxNpiBackup([string]$ProfileName) {
    $p = Get-OnyxNpiBackupPath $ProfileName
    if ([IO.File]::Exists($p)) { [IO.File]::Delete($p) }
}
function New-OnyxNpiTempNip([string]$Tag) {
    $name = '_' + ($Tag -replace '[^A-Za-z0-9\-]', '_') + '-' + [Guid]::NewGuid().ToString('N').Substring(0, 8) + '.nip'
    try { return (Join-Path (Get-OnyxNpiDir 'data\npi') $name) } catch { return (Join-Path ([IO.Path]::GetTempPath()) $name) }
}
function Write-OnyxNpiNip([string]$Path, $Jobs) {
    # $Jobs: objects with Profile, Set (list of @{Id;Value}), Exes - one <Profile> each, UTF-16 like NPI's exports
    $cat = Get-OnyxNpiCatalog
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine('<?xml version="1.0" encoding="utf-16"?>')
    [void]$sb.AppendLine('<ArrayOfProfile>')
    foreach ($j in $Jobs) {
        [void]$sb.AppendLine('  <Profile>')
        [void]$sb.AppendLine('    <ProfileName>' + [Security.SecurityElement]::Escape([string]$j.Profile) + '</ProfileName>')
        $ex = @($j.Exes | Where-Object { $_ })
        if ($ex.Count -gt 0) {
            [void]$sb.AppendLine('    <Executeables>')
            foreach ($e in $ex) { [void]$sb.AppendLine('      <string>' + [Security.SecurityElement]::Escape(([string]$e).ToLowerInvariant()) + '</string>') }
            [void]$sb.AppendLine('    </Executeables>')
        } else { [void]$sb.AppendLine('    <Executeables />') }
        [void]$sb.AppendLine('    <Settings>')
        foreach ($s in $j.Set) {
            $nm = if ($cat.ContainsKey([string]$s.Id)) { $cat[[string]$s.Id][0] } else { '' }
            [void]$sb.AppendLine('      <ProfileSetting>')
            [void]$sb.AppendLine('        <SettingNameInfo>' + [Security.SecurityElement]::Escape($nm) + '</SettingNameInfo>')
            [void]$sb.AppendLine('        <SettingID>' + [string]$s.Id + '</SettingID>')
            [void]$sb.AppendLine('        <SettingValue>' + [string]$s.Value + '</SettingValue>')
            [void]$sb.AppendLine('        <ValueType>Dword</ValueType>')
            [void]$sb.AppendLine('      </ProfileSetting>')
        }
        [void]$sb.AppendLine('    </Settings>')
        [void]$sb.AppendLine('    <ExecutableFindFiles />')
        [void]$sb.AppendLine('  </Profile>')
    }
    [void]$sb.AppendLine('</ArrayOfProfile>')
    [IO.File]::WriteAllText($Path, $sb.ToString(), [Text.Encoding]::Unicode)
}
function Invoke-OnyxNpiImport([string]$Nip, [ref]$Started) {
    # returns NPI's exit code; throws when it cannot start or hangs. Success is decided by the re-read afterwards.
    # $Started becomes $true once NPI is running (from then on the driver may have changed).
    $why = Test-OnyxNpiInspector
    if ($why) { throw $why }
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = Get-OnyxNpiExe
    $psi.Arguments = '-silentImport -mergeImport "' + $Nip + '"'
    $psi.WorkingDirectory = [IO.Path]::GetDirectoryName($psi.FileName)
    $psi.UseShellExecute = $false   # CreateProcess: no zone/SmartScreen prompt that would hang invisibly
    $psi.CreateNoWindow = $true
    $p = $null
    try { $p = [System.Diagnostics.Process]::Start($psi) }
    catch { throw ('NVIDIA Profile Inspector could not start (' + $_.Exception.Message + ') - antivirus may have blocked tools\npi\nvidiaProfileInspector.exe') }
    if ($Started) { $Started.Value = $true }
    try {
        if (-not $p.WaitForExit(25000)) {
            try { $p.Kill(); [void]$p.WaitForExit(3000) } catch { }
            throw 'NVIDIA Profile Inspector did not finish within 25 s (a dialog may have opened) - nothing was confirmed'
        }
        return $p.ExitCode
    } finally { try { $p.Dispose() } catch { } }
}
function Read-OnyxNpiStates([string[]]$ProfileNames, [string[]]$Ids) {
    # one NVAPI session. Returns an array aligned with $ProfileNames: $null when the profile does not exist,
    # else an object with Name (real driver name; '' resolves the current global profile) and Map (id -> state)
    $u = [uint32[]]@($Ids | ForEach-Object { [uint32]$_ })
    $lines = [OnyxNpiNative]::ReadMany([string[]]$ProfileNames, $u)
    $out = New-Object 'object[]' $ProfileNames.Count
    foreach ($ln in $lines) {
        $f = $ln -split "`t"
        $pi = [int]$f[0]
        if ($f[1] -eq 'PROFILE') { $out[$pi] = $null; continue }
        if ($f[1] -eq 'NAME') { $out[$pi] = [pscustomobject]@{ Name = [string]$f[2]; Map = @{} }; continue }
        $id = [string]$f[1]; $st = [int]$f[2]
        $m = $out[$pi].Map
        if ($st -eq 0) {
            if ([int]$f[3] -eq 0) { $m[$id] = @{ State = $(if ([int]$f[4] -eq 1) { 'predefined' } else { 'user' }); Value = [string]$f[6]; Type = [int]$f[5] } }
            else { $m[$id] = @{ State = 'absent'; Value = [string]$f[6]; Type = [int]$f[5] } }
        } elseif ($st -eq -160) { $m[$id] = @{ State = 'absent'; Value = ''; Type = 0 } }
        else { throw ('NvAPI_DRS_GetSetting(' + $id + ') returned ' + $st) }
    }
    return ,$out
}
# the only two driver writes ONYX makes outside NPI's import (thin wrappers keep them in one place)
function Remove-OnyxNpiUserKeys([string]$ProfileName, [uint32[]]$Ids) { return [OnyxNpiNative]::DeleteUserSettings($ProfileName, $Ids) }
function Remove-OnyxNpiUserProfile([string]$ProfileName, [bool]$OnlyIfEmpty) { return [OnyxNpiNative]::DeleteUserProfile($ProfileName, $OnlyIfEmpty) }

# ---------------- core: apply keys to profiles / revert profiles (one NPI import per call) ----------------
function Invoke-OnyxNpiProfilesApply([string[]]$ProfileNames, $Keys, [string]$Group, [string]$Owner, [string[]]$CreateExes) {
    $ids = @($Keys.Keys | ForEach-Object { [string]$_ })
    $probe = @((Get-OnyxNpiCatalog).Keys | ForEach-Object { [string]$_ })
    foreach ($id in $ids) { if ($probe -notcontains $id) { $probe += $id } }
    $n = $ProfileNames.Count
    $states = Read-OnyxNpiStates $ProfileNames $probe
    $jobs = @()
    for ($i = 0; $i -lt $n; $i++) {
        $st = $states[$i]
        $pn = if ($st) { $st.Name } else { [string]$ProfileNames[$i] }
        $creating = $false
        if ($null -eq $st) {
            if (@($CreateExes | Where-Object { $_ }).Count -eq 0 -or -not $pn) { throw ('driver profile "' + $pn + '" does not exist on this driver') }
            $creating = $true
        }
        $bk = Read-OnyxNpiBackup $pn
        $fresh = ($null -eq $bk)
        if ($fresh) { $bk = [pscustomobject]@{ Profile = $pn; Groups = @($Group); Owner = $Owner; Created = $creating; Exes = @($(if ($creating) { $CreateExes })); Time = (Get-Date).ToString('s'); Keys = @() } }
        elseif ($creating -and -not $bk.Created) { $bk.Created = $true; $bk.Exes = @($CreateExes) }
        if ($bk.Groups -notcontains $Group) { $bk.Groups = @($bk.Groups) + @($Group) }
        $bk.Owner = $Owner
        # keys already in the backup keep their ORIGINAL (pre-ONYX) value: repeated clicks / tier switches never
        # overwrite what the user had before ONYX touched the profile
        $have = @($bk.Keys | ForEach-Object { $_.Id })
        $all = @($bk.Keys)
        foreach ($id in $ids) {
            if ($have -contains $id) { continue }
            if ($creating) { $all += [pscustomobject]@{ Id = $id; State = 'absent'; Value = ''; Type = 0 } }
            else { $s = $st.Map[$id]; $all += [pscustomobject]@{ Id = $id; State = [string]$s.State; Value = [string]$s.Value; Type = [int]$s.Type } }
        }
        $bk.Keys = @($all)
        Save-OnyxNpiBackup $bk   # written BEFORE the driver changes; an unwritable folder stops here
        $restore = @($bk.Keys | Where-Object { $ids -notcontains $_.Id })
        $set = New-Object System.Collections.ArrayList
        foreach ($id in $ids) { [void]$set.Add(@{ Id = $id; Value = [string]$Keys[$id] }) }
        foreach ($r in $restore) { if ($r.State -eq 'user' -and $r.Type -eq 0 -and $r.Value -ne '') { [void]$set.Add(@{ Id = $r.Id; Value = $r.Value }) } }
        $jobs += [pscustomobject]@{ Profile = $pn; Backup = $bk; Fresh = $fresh; Restore = $restore; Set = $set; Exes = @($(if ($creating) { $CreateExes })) }
    }
    $code = 0; $started = $false
    $nip = New-OnyxNpiTempNip ('apply-' + $Group)
    try {
        Write-OnyxNpiNip $nip $jobs
        try { $code = Invoke-OnyxNpiImport $nip ([ref]$started) } finally { if ([IO.File]::Exists($nip)) { [IO.File]::Delete($nip) } }
        foreach ($j in $jobs) {
            $del = @($j.Restore | Where-Object { $_.State -eq 'absent' -or $_.State -eq 'predefined' } | ForEach-Object { [uint32]$_.Id })
            if ($del.Count -gt 0) { [void](Remove-OnyxNpiUserKeys $j.Profile ([uint32[]]$del)) }
            if ($j.Restore.Count -gt 0) { $j.Backup.Keys = @($j.Backup.Keys | Where-Object { $ids -contains $_.Id }); Save-OnyxNpiBackup $j.Backup }
        }
        $names = [string[]]@($jobs | ForEach-Object { $_.Profile })
        $chk = Read-OnyxNpiStates $names $ids
        $parts = @()
        for ($i = 0; $i -lt $jobs.Count; $i++) {
            $c = $chk[$i]
            if ($null -eq $c) { throw ('profile "' + $jobs[$i].Profile + '" is absent after the import (NPI exit ' + $code + '; the program may already belong to another profile)') }
            $ok = 0   # effective value (what the driver will use for this profile)
            foreach ($id in $ids) { if ($c.Map[$id] -and $c.Map[$id].Value -eq [string]$Keys[$id]) { $ok++ } }
            if ($ok -lt $ids.Count) { throw ('only {0}/{1} settings confirmed in "{2}" after the import (NPI exit {3}); close NVIDIA Control Panel / NVIDIA App and retry' -f $ok, $ids.Count, $jobs[$i].Profile, $code) }
            $parts += ('{0}/{0} settings confirmed in "{1}"' -f $ids.Count, $jobs[$i].Profile)
        }
        return ($parts -join '; ')
    } catch {
        $err = $_.Exception.Message
        $fresh = @($jobs | Where-Object { $_.Fresh } | ForEach-Object { $_.Profile })
        if (-not $started) {
            # NPI never ran: the driver is unchanged, so a backup made just now is not needed
            foreach ($f in $fresh) { try { Remove-OnyxNpiBackup $f } catch { } }
            $err += ' - no driver setting was changed'
        } elseif ($fresh.Count -gt 0) {
            # first apply on these profiles failed half-way: put back what was there (best effort)
            try { [void](Invoke-OnyxNpiProfilesRevert ([string[]]$fresh) $Group); $err += ' - previous values restored' } catch { $err += ' - use Revert on this entry to restore the saved values' }
        } else { $err += ' - your original values stay saved; Revert restores them' }
        throw $err
    }
}
function Invoke-OnyxNpiProfilesRevert([string[]]$ProfileNames, [string]$Group) {
    $probe = @((Get-OnyxNpiCatalog).Keys | ForEach-Object { [string]$_ })
    $states = Read-OnyxNpiStates $ProfileNames $probe
    $jobs = @(); $parts = @()
    for ($i = 0; $i -lt $ProfileNames.Count; $i++) {
        $pn = [string]$ProfileNames[$i]
        $bk = Read-OnyxNpiBackup $pn
        if (-not $bk) { continue }
        $st = $states[$i]
        if ($bk.Created) {
            if ($null -eq $st) { Remove-OnyxNpiBackup $pn; $parts += ('the profile ONYX created ("' + $pn + '") is already gone'); continue }
            if (-not (Remove-OnyxNpiUserProfile $pn $false)) { throw ('could not remove the profile "' + $pn + '" ONYX created') }
            Remove-OnyxNpiBackup $pn
            $parts += ('removed the profile ONYX created ("' + $pn + '")')
            continue
        }
        if ($null -eq $st) {
            # a driver update/clean install removed or renamed this profile: its old state is gone with it, and
            # importing the old name would only create an empty orphan profile
            Remove-OnyxNpiBackup $pn
            $parts += ('"' + $pn + '" no longer exists in this driver - nothing left to restore')
            continue
        }
        $set = New-Object System.Collections.ArrayList
        foreach ($r in $bk.Keys) { if ($r.State -eq 'user' -and $r.Type -eq 0 -and $r.Value -ne '') { [void]$set.Add(@{ Id = $r.Id; Value = $r.Value }) } }
        $jobs += [pscustomobject]@{ Profile = $pn; Backup = $bk; Set = $set; Exes = @() }
    }
    if ($jobs.Count -eq 0) { return $parts }
    $withSet = @($jobs | Where-Object { $_.Set.Count -gt 0 })
    if ($withSet.Count -gt 0) {
        $nip = New-OnyxNpiTempNip ('revert-' + $Group)
        try { Write-OnyxNpiNip $nip $withSet; [void](Invoke-OnyxNpiImport $nip) } finally { if ([IO.File]::Exists($nip)) { [IO.File]::Delete($nip) } }
    }
    $nDel = @{}
    foreach ($j in $jobs) {
        $del = @($j.Backup.Keys | Where-Object { $_.State -eq 'absent' -or $_.State -eq 'predefined' } | ForEach-Object { [uint32]$_.Id })
        $nDel[$j.Profile] = 0
        if ($del.Count -gt 0) { $nDel[$j.Profile] = Remove-OnyxNpiUserKeys $j.Profile ([uint32[]]$del) }
    }
    $names = [string[]]@($jobs | ForEach-Object { $_.Profile })
    $chk = Read-OnyxNpiStates $names $probe
    for ($i = 0; $i -lt $jobs.Count; $i++) {
        $j = $jobs[$i]; $c = $chk[$i]
        if ($null -ne $c) {
            $bad = 0
            foreach ($r in $j.Backup.Keys) {
                $now = $c.Map[$r.Id]
                if ($r.State -eq 'user' -and -not ($now.State -eq 'user' -and $now.Value -eq $r.Value)) { $bad++ }
                elseif ($r.State -eq 'absent' -and $now.State -ne 'absent') { $bad++ }
                elseif ($r.State -eq 'predefined' -and $now.State -eq 'user') { $bad++ }
            }
            if ($bad -gt 0) { throw ('{0} setting(s) in "{1}" did not return to the saved value - backup kept, try Revert again' -f $bad, $j.Profile) }
        }
        Remove-OnyxNpiBackup $j.Profile
        $parts += ('"{0}" restored ({1} value(s) re-imported, {2} key(s) back to unset/NVIDIA default)' -f $j.Profile, $j.Set.Count, $nDel[$j.Profile])
    }
    return $parts
}

# ---------------- UI state sync (tiers are mutually exclusive; legacy ids share the group) ----------------
function Get-OnyxNpiGroupIds([string]$Group) {
    if ($Group -eq 'global') { return @('npi-tier-normal', 'npi-tier-medium', 'npi-tier-aggressive', 'fps-nv-global') }
    $ids = @('npi-game-' + $Group)
    if ($Group -eq 'fortnite') { $ids += 'fn-nip' } elseif ($Group -eq 'r6') { $ids += 'r6-nip' } elseif ($Group -eq 'cs2') { $ids += 'cs2-nip' }
    return $ids
}
function Sync-OnyxNpiUi([string]$Group, [string]$OwnerId, [bool]$Applied, [bool]$FromTweak) {
    try {
        $tw = Get-OnyxNpiScriptVar 'Tweaks'; $ap = Get-OnyxNpiScriptVar 'Applied'
        if (-not $tw) { return }
        $gids = Get-OnyxNpiGroupIds $Group
        foreach ($t in @($tw | Where-Object { $gids -contains $_.Id })) {
            if ($t.Id -eq $OwnerId) {
                if ($FromTweak) { continue }   # Invoke-Tweak / Revert-Tweak set the flag themselves
                $t.Applied = $Applied
                if ($ap) { if ($Applied) { if (-not $ap.Contains($t)) { [void]$ap.Add($t) } } elseif ($ap.Contains($t)) { [void]$ap.Remove($t) } }
                continue
            }
            if ($t.Applied) { $t.Applied = $false; if ($ap -and $ap.Contains($t)) { [void]$ap.Remove($t) } }
        }
    } catch { }
}
function Write-OnyxNpiLog([string]$Msg, [string]$Color) {
    try { if (Get-Command Write-Log -ErrorAction SilentlyContinue) { Write-Log ('[NPI] ' + $Msg) $Color } } catch { }
}

# ---------------- public API (UI tweaks + AI assistant) ----------------
# Invoke-OnyxNpiTier -Tier Normal|Medium|Aggressive    -> short status string ("FAILED: ..." on error)
# Invoke-OnyxNpiGame -Slug <slug from $script:OnyxNpiGames> -> short status string
# Invoke-OnyxNpiRevert -Target global|<slug>            -> short status string
# Get-OnyxNpiStatus                                     -> which ONYX NVIDIA changes are active
# -ThrowOnFail is used by the catalogue entries so the UI shows [FAIL] and does not mark the entry applied.
function Invoke-OnyxNpiTier {
    param([string]$Tier = 'Normal', [switch]$ThrowOnFail, [switch]$FromTweak, [string]$Owner = '')
    $t = switch -regex (([string]$Tier).Trim()) { '^(?i)normal$' { 'Normal' } '^(?i)medium$' { 'Medium' } '^(?i)aggressive$' { 'Aggressive' } '^(?i)legacy$' { 'Legacy' } default { '' } }
    if (-not $t) { $m = 'FAILED: unknown NVIDIA tier "' + $Tier + '" (use Normal, Medium or Aggressive)'; if ($ThrowOnFail) { throw $m }; return $m }
    if (-not $Owner) { $Owner = $(if ($t -eq 'Legacy') { 'fps-nv-global' } else { 'npi-tier-' + $t.ToLowerInvariant() }) }
    try {
        $res = Invoke-OnyxNpiLocked {
            $why = Test-OnyxNpiEnvironment; if ($why) { throw $why }
            $why = Test-OnyxNpiInspector; if ($why) { throw $why }
            # '' = the driver's current global profile ("Base Profile" on GeForce), resolved live
            Invoke-OnyxNpiProfilesApply ([string[]]@('')) (Get-OnyxNpiTierKeys $t) 'global' $Owner @()
        }
        Sync-OnyxNpiUi 'global' $Owner $true ([bool]$FromTweak)
        $m = 'NVIDIA ' + $t + ' tier applied to the global profile: ' + $res + '. Takes effect the next time a game starts; Revert restores your previous values.'
        Write-OnyxNpiLog $m '#4ADE80'
        return $m
    } catch {
        $m = 'FAILED: NVIDIA ' + $t + ' tier - ' + $_.Exception.Message
        Write-OnyxNpiLog $m '#F87171'
        if ($ThrowOnFail) { throw $m }
        return $m
    }
}
function Resolve-OnyxNpiGameProfiles($Game) {
    # -> @{ Profiles = @(names); Create = $true/$false; How = 'live'|'fallback'|'create' }
    $found = New-Object System.Collections.ArrayList
    $q = @($Game.Exes) + @($Game.Fallback | ForEach-Object { '@profile:' + $_ })
    $lines = [OnyxNpiNative]::Resolve([string[]]$q)
    foreach ($ln in $lines) { $f = $ln -split "`t"; if ($f[0] -notlike '@profile:*' -and $f[1] -eq '0' -and $f[2] -and -not $found.Contains($f[2])) { [void]$found.Add($f[2]) } }
    if ($found.Count -gt 0) { return @{ Profiles = @($found); Create = $false; How = 'live' } }
    foreach ($ln in $lines) { $f = $ln -split "`t"; if ($f[0] -like '@profile:*' -and $f[1] -eq '0' -and $f[2] -and -not $found.Contains($f[2])) { [void]$found.Add($f[2]) } }
    if ($found.Count -gt 0) { return @{ Profiles = @($found); Create = $false; How = 'fallback' } }
    if ($Game.Create) { return @{ Profiles = @($Game.Create); Create = $true; How = 'create' } }
    return @{ Profiles = @(); Create = $false; How = 'none' }
}
function Invoke-OnyxNpiGame {
    param([string]$Slug, [switch]$ThrowOnFail, [switch]$FromTweak, [string]$Owner = '')
    $g = @(Get-OnyxNpiGameList | Where-Object { $_.Slug -eq ([string]$Slug).Trim().ToLowerInvariant() }) | Select-Object -First 1
    if (-not $g) { $m = 'FAILED: unknown game slug "' + $Slug + '"'; if ($ThrowOnFail) { throw $m }; return $m }
    if (-not $Owner) { $Owner = 'npi-game-' + $g.Slug }
    try {
        $out = Invoke-OnyxNpiLocked {
            $why = Test-OnyxNpiEnvironment; if ($why) { throw $why }
            $why = Test-OnyxNpiInspector; if ($why) { throw $why }
            $rp = Resolve-OnyxNpiGameProfiles $g
            if (@($rp.Profiles).Count -eq 0) { throw ('this NVIDIA driver has no profile for ' + (@($g.Exes) -join ', ') + ' - update the driver') }
            $exes = @(); if ($rp.Create) { $exes = @($g.Exes) }
            $res = Invoke-OnyxNpiProfilesApply ([string[]]@($rp.Profiles)) (Get-OnyxNpiGameKeys $g) $g.Slug $Owner $exes
            $how = switch ($rp.How) { 'live' { 'matched live by exe' } 'fallback' { 'by known profile name' } default { 'new ONYX profile' } }
            '(' + $how + '): ' + $res
        }
        Sync-OnyxNpiUi $g.Slug $Owner $true ([bool]$FromTweak)
        $m = 'NVIDIA ' + $g.Title + ' profile applied ' + $out + '. Takes effect the next time the game starts.'
        Write-OnyxNpiLog $m '#4ADE80'
        return $m
    } catch {
        $m = 'FAILED: NVIDIA ' + $g.Title + ' profile - ' + $_.Exception.Message
        Write-OnyxNpiLog $m '#F87171'
        if ($ThrowOnFail) { throw $m }
        return $m
    }
}
function Invoke-OnyxNpiRevert {
    param([string]$Target = 'global', [switch]$ThrowOnFail, [switch]$FromTweak, [string]$Owner = '')
    $grp = ([string]$Target).Trim().ToLowerInvariant()
    try {
        $parts = Invoke-OnyxNpiLocked {
            $p = @()
            $names = @()
            $dir = Get-OnyxNpiDir 'data\npi-backup'
            foreach ($f in [IO.Directory]::GetFiles($dir, '*.json')) {
                $j = $null; try { $j = [IO.File]::ReadAllText($f) | ConvertFrom-Json } catch { }
                if (-not $j -or -not $j.Profile) { continue }
                if (@($j.Groups | ForEach-Object { [string]$_ }) -notcontains $grp) { continue }
                $names += [string]$j.Profile
            }
            # orphan profiles the pre-6.6 nips created under wrong names (only removed when empty + user-made)
            $orphans = switch ($grp) { 'global' { @('_GLOBAL_DRIVER_PROFILE (Base Profile)') } 'cs2' { @('Counter-Strike 2') } 'r6' { @("Tom Clancy's Rainbow Six Siege") } default { @() } }
            if ($names.Count -eq 0 -and @($orphans).Count -eq 0) { return @() }
            $why = Test-OnyxNpiEnvironment
            if ($why) { if ($names.Count -eq 0) { return @() }; throw ($why + ' - backup kept') }
            if ($names.Count -gt 0) { $p += @(Invoke-OnyxNpiProfilesRevert ([string[]]$names) $grp) }
            foreach ($o in $orphans) { try { if (Remove-OnyxNpiUserProfile $o $true) { $p += ('removed the empty "' + $o + '" profile left by an older ONYX version') } } catch { } }
            return $p
        }
        $parts = @($parts | Where-Object { $_ })
        if ($parts.Count -eq 0) { $parts = @('no ONYX NVIDIA changes for "' + $grp + '" - nothing to restore') }
        Sync-OnyxNpiUi $grp $Owner $false ([bool]$FromTweak)
        $m = 'NVIDIA revert: ' + ($parts -join '; ') + '.'
        Write-OnyxNpiLog $m '#FBBF24'
        return $m
    } catch {
        $m = 'FAILED: NVIDIA revert (' + $grp + ') - ' + $_.Exception.Message
        Write-OnyxNpiLog $m '#F87171'
        if ($ThrowOnFail) { throw $m }
        return $m
    }
}
function Get-OnyxNpiStatus {
    $out = @()
    try {
        foreach ($f in [IO.Directory]::GetFiles((Get-OnyxNpiDir 'data\npi-backup'), '*.json')) {
            try { $j = [IO.File]::ReadAllText($f) | ConvertFrom-Json; $out += ('{0} -> {1} ({2} keys)' -f $j.Owner, $j.Profile, @($j.Keys).Count) } catch { }
        }
    } catch { }
    if ($out.Count -eq 0) { return 'No ONYX NVIDIA profile changes are active.' }
    return ($out -join '; ')
}

# ---------------- catalogue entries ----------------
# (child scope: loop variables must not leak into Optimiser.ps1's script scope)
& {
    $npiGpu = 'GPU (vendor)'
    $npiRevertG = 'Invoke-OnyxNpiRevert -Target global -ThrowOnFail -FromTweak -Owner '
    Add-Tweak 'npi-tier-normal' $npiGpu 'NVIDIA profile tier: Normal (lower latency, no visual change)' 'All' 'NVIDIA' 'All' 'Safe' 'Writes the NVIDIA GLOBAL profile that every game inherits: Power management = Prefer maximum performance, Low Latency Mode = On (1 queued frame), Shader cache = On + Unlimited size, Preferred refresh rate = Highest available, Threaded optimisation = Auto. V-Sync and every image-quality setting stay as you had them, so G-SYNC/FreeSync setups are safe. Honest expectation: lower and steadier input latency and fewer shader-compile / clock-ramp stutters - a driver profile does not add big FPS on its own. ONYX saves your current values first (in the writable state folder) and Revert puts each one back exactly, even after switching tiers back and forth. Picking another tier replaces this one; applies from the next game launch.' 'Invoke-OnyxNpiTier -Tier Normal -ThrowOnFail -FromTweak' ($npiRevertG + 'npi-tier-normal')
    Add-Tweak 'npi-tier-medium' $npiGpu 'NVIDIA profile tier: Medium (Normal + invisible quality-for-FPS trades)' 'All' 'NVIDIA' 'All' 'Safe' 'Everything in Normal, plus: Low Latency Mode = Ultra, Threaded optimisation = On, V-Sync = Force off, Texture filtering quality = Performance with trilinear + anisotropic filter/sample optimisations On, AF and AA left to the game, and driver-forced Ambient Occlusion / FXAA / MFAA / old NVCP sharpening switched off. Visual cost: slight texture shimmer on surfaces at steep angles that most people never notice; gain: a few % FPS in texture-heavy scenes plus lower latency. G-SYNC/FreeSync users: V-Sync is forced off here, so stay on Normal. Revert restores your previous values exactly; picking another tier replaces this one.' 'Invoke-OnyxNpiTier -Tier Medium -ThrowOnFail -FromTweak' ($npiRevertG + 'npi-tier-medium')
    Add-Tweak 'npi-tier-aggressive' $npiGpu 'NVIDIA profile tier: Aggressive (max FPS, visibly lower quality)' 'All' 'NVIDIA' 'All' 'Medium' 'Everything in Medium, plus visible trades: Texture filtering = High performance, anisotropic filtering forced to 2x (blurrier floors and roads at a distance), MSAA forced off where the driver can still override it (DX9/older titles; DX11/12 games ignore this), and the DLSS Super Resolution override set to Performance (50% render scale) for games where you turn DLSS on and the driver allows the override. That DLSS override is the only item here that can give a large FPS jump - the image gets noticeably softer. Not for G-SYNC users (V-Sync forced off). Revert restores your previous values exactly.' 'Invoke-OnyxNpiTier -Tier Aggressive -ThrowOnFail -FromTweak' ($npiRevertG + 'npi-tier-aggressive')

    foreach ($g in (Get-OnyxNpiGameList)) {
        $short = $g.Title -replace ' / Warzone', ''
        $what = switch ($g.Kind) {
            'reflex' { 'power = prefer maximum performance and shader cache On; Low Latency is left to in-game Reflex' }
            'll' { 'power = prefer maximum performance, shader cache On, Low Latency Mode = On' }
            'ogl' { 'OpenGL threaded optimisation On, Vulkan/OpenGL present method = layered on DXGI swapchain, Low Latency Mode = On, power = prefer maximum performance, shader cache On' }
        }
        $fb = if (@($g.Fallback).Count -gt 0) { 'falls back to "' + (@($g.Fallback) -join '" / "') + '"' } else { 'creates "' + $g.Create + '" when the driver has none' }
        $desc = 'Attaches to the NVIDIA driver''s own profile for ' + (@($g.Exes) -join ', ') + ' (looked up live on your driver; ' + $fb + '). Sets only game-specific keys: ' + $what + '. Image quality and the shader-cache size come from the NVIDIA tier you pick. ' + $g.Note + ' Works whether or not the game is installed; applies from the next launch. ONYX saves the old values first and Revert restores them exactly.'
        $tag = if ($g.Kind -eq 'ogl') { 'OpenGL threaded + DXGI present' } elseif ($g.Kind -eq 'll') { 'low latency + max power' } else { 'max power, Reflex-aware' }
        Add-Tweak ('npi-game-' + $g.Slug) $g.Cat ($short + ': NVIDIA game profile (' + $tag + ')') 'All' 'NVIDIA' 'All' 'Safe' $desc ('Invoke-OnyxNpiGame -Slug ' + $g.Slug + ' -ThrowOnFail -FromTweak') ('Invoke-OnyxNpiRevert -Target ' + $g.Slug + ' -ThrowOnFail -FromTweak -Owner npi-game-' + $g.Slug)
    }

    # Legacy entries (fps.ps1 / games.ps1) keep their ids but now run through the verified engine:
    # correct profile names, merge import, backup + real revert (+ removal of the old orphan profiles).
    foreach ($tw in @($script:Tweaks | Where-Object { $_.Id -match '^(fps-nv-global|fn-nip|r6-nip|cs2-nip)$' })) {
        switch ($tw.Id) {
            'fps-nv-global' {
                $tw.Apply = 'Invoke-OnyxNpiTier -Tier Legacy -ThrowOnFail -FromTweak -Owner fps-nv-global'
                $tw.Revert = 'Invoke-OnyxNpiRevert -Target global -ThrowOnFail -FromTweak -Owner fps-nv-global'
                $tw.Desc = 'Writes two driver-wide settings into the NVIDIA GLOBAL (Base) profile that every game inherits: Power management = Prefer maximum performance and Low Latency Mode = Ultra. Older single-purpose entry - the NVIDIA profile tiers (Normal / Medium / Aggressive) supersede it and replace it when applied. Your old values are saved first; Revert restores them.'
            }
            'fn-nip' { $tw.Apply = 'Invoke-OnyxNpiGame -Slug fortnite -ThrowOnFail -FromTweak -Owner fn-nip'; $tw.Revert = 'Invoke-OnyxNpiRevert -Target fortnite -ThrowOnFail -FromTweak -Owner fn-nip'; $tw.Name = 'Fortnite: NVIDIA driver profile (classic entry)'; $tw.Desc = 'Same engine as the Fortnite NVIDIA game profile: attaches to the driver''s "Fortnite" profile (looked up live), sets power = prefer maximum performance and shader cache On; image quality comes from the NVIDIA tier you pick. Old values are saved first; Revert restores them.' }
            'r6-nip' { $tw.Apply = 'Invoke-OnyxNpiGame -Slug r6 -ThrowOnFail -FromTweak -Owner r6-nip'; $tw.Revert = 'Invoke-OnyxNpiRevert -Target r6 -ThrowOnFail -FromTweak -Owner r6-nip'; $tw.Name = 'R6: NVIDIA driver profile (classic entry)'; $tw.Desc = 'Same engine as the Rainbow Six Siege NVIDIA game profile: attaches to the driver''s "Tom Clancy''s Rainbow Six: Siege" profile (looked up live from RainbowSix.exe), sets power = prefer maximum performance and shader cache On; image quality comes from the NVIDIA tier you pick. Old values are saved first; Revert restores them.' }
            'cs2-nip' { $tw.Apply = 'Invoke-OnyxNpiGame -Slug cs2 -ThrowOnFail -FromTweak -Owner cs2-nip'; $tw.Revert = 'Invoke-OnyxNpiRevert -Target cs2 -ThrowOnFail -FromTweak -Owner cs2-nip'; $tw.Name = 'CS2: NVIDIA driver profile (classic entry)'; $tw.Desc = 'Same engine as the CS2 NVIDIA game profile: attaches to the driver''s "Counter-strike 2" profile (looked up live from cs2.exe), sets power = prefer maximum performance and shader cache On; image quality comes from the NVIDIA tier you pick. Old values are saved first; Revert restores them.' }
        }
    }

    # entries whose backup is still on disk are active (survives an app restart)
    try {
        $bdir = Get-OnyxNpiDir 'data\npi-backup'
        if ([IO.Directory]::Exists($bdir)) {
            $owners = @{}
            foreach ($f in [IO.Directory]::GetFiles($bdir, '*.json')) { try { $j = [IO.File]::ReadAllText($f) | ConvertFrom-Json; if ($j.Owner) { $owners[[string]$j.Owner] = $true } } catch { } }
            foreach ($t in @($script:Tweaks | Where-Object { $owners.ContainsKey([string]$_.Id) })) { $t.Applied = $true }
        }
    } catch { }
}
