# GAME PROFILES - appends game-specific tweaks to the catalog.
# Discipline: Apply/Revert strings are SINGLE-quoted ($ passes to apply time);
# load-time paths are concatenated in via -f or +.
function Add-Tweak([string]$Id,[string]$Cat,[string]$Name,[string]$CpuVendor,[string]$GpuVendor,[string]$OS,[string]$Risk,[string]$Desc,[string]$Apply,[string]$Revert) {
    $tag = 'All'
    if ($CpuVendor -ne 'All') { $tag = "$CpuVendor CPU" } elseif ($GpuVendor -ne 'All') { $tag = "$GpuVendor GPU" } elseif ($OS -ne 'All') { $tag = $OS }
    $script:Tweaks.Add([pscustomobject]@{
        Id=$Id; Cat=$Cat; Name=$Name; CpuVendor=$CpuVendor; GpuVendor=$GpuVendor; OS=$OS
        Risk=$Risk; Desc=$Desc; Apply=$Apply; Revert=$Revert
        Tag=$tag; Checked=$false; Applied=$false; Staged=$false
    }) | Out-Null
}
$AppRoot = Split-Path -Parent $PSScriptRoot
$InspectorPath = Join-Path $AppRoot 'tools\npi\nvidiaProfileInspector.exe'
$PackDir = Join-Path $AppRoot 'data'
try { [void][IO.Directory]::CreateDirectory($PackDir) } catch { }
# Paths are embedded into payloads as single-quoted literals: a folder named "Bob's [old] $stuff" stays intact
function ConvertTo-GameLiteral([string]$s) { return ("'" + $s.Replace("'", "''") + "'") }
# Pack files are rewritten at every start; a read-only app folder (zip preview, Program Files) must not stop loading
function Write-GamePackFile([string]$path, [string]$text) {
    try { Set-Content -LiteralPath $path -Value $text -Encoding UTF8 -ErrorAction Stop } catch { }
}
# NVIDIA Profile Inspector import: path with spaces passed as ONE quoted argument, never waits forever
function New-NipImportPayload([string]$nipPath, [string]$okMsg) {
    return ('if (-not (Test-Path -LiteralPath {0})) {{ Write-Output "nvidiaProfileInspector.exe missing in app\tools\npi" }} elseif (-not (Test-Path -LiteralPath {2})) {{ Write-Output "Profile file missing - restart ONYX so it can be written again." }} else {{ $p = Start-Process -FilePath {0} -ArgumentList {1} -PassThru; if ($p -and -not $p.WaitForExit(60000)) {{ Write-Output "NVIDIA Profile Inspector did not finish within 60 s - check for a window it opened." }} else {{ Write-Output {3} }} }}' -f (ConvertTo-GameLiteral $InspectorPath), (ConvertTo-GameLiteral ('-silentImport "' + $nipPath + '"')), (ConvertTo-GameLiteral $nipPath), (ConvertTo-GameLiteral $okMsg))
}

# Write the validated Fortnite NVIDIA profile nip (14 settings)
$fnip = Join-Path $PackDir 'fortnite-latency.nip'
@'
<?xml version="1.0" encoding="utf-16"?>
<ArrayOfProfile>
  <Profile>
    <ProfileName>Fortnite</ProfileName>
    <Executeables>
    </Executeables>
    <Settings>
      <ProfileSetting><SettingNameInfo>Power management mode</SettingNameInfo><SettingID>274197361</SettingID><SettingValue>1</SettingValue><ValueType>Dword</ValueType></ProfileSetting>
      <ProfileSetting><SettingNameInfo>Low latency mode</SettingNameInfo><SettingID>277041152</SettingID><SettingValue>2</SettingValue><ValueType>Dword</ValueType></ProfileSetting>
      <ProfileSetting><SettingNameInfo>Maximum pre-rendered frames</SettingNameInfo><SettingID>8102046</SettingID><SettingValue>1</SettingValue><ValueType>Dword</ValueType></ProfileSetting>
      <ProfileSetting><SettingNameInfo>Vertical sync</SettingNameInfo><SettingID>11041231</SettingID><SettingValue>1620202130</SettingValue><ValueType>Dword</ValueType></ProfileSetting>
      <ProfileSetting><SettingNameInfo>Preferred refresh rate</SettingNameInfo><SettingID>6600001</SettingID><SettingValue>1</SettingValue><ValueType>Dword</ValueType></ProfileSetting>
      <ProfileSetting><SettingNameInfo>Shader disk cache maximum size</SettingNameInfo><SettingID>11306135</SettingID><SettingValue>4294967295</SettingValue><ValueType>Dword</ValueType></ProfileSetting>
      <ProfileSetting><SettingNameInfo>CUDA Sysmem Fallback Policy</SettingNameInfo><SettingID>283962569</SettingID><SettingValue>1</SettingValue><ValueType>Dword</ValueType></ProfileSetting>
      <ProfileSetting><SettingNameInfo>Texture filtering - Quality</SettingNameInfo><SettingID>13510289</SettingID><SettingValue>20</SettingValue><ValueType>Dword</ValueType></ProfileSetting>
      <ProfileSetting><SettingNameInfo>Texture filtering - Negative LOD bias</SettingNameInfo><SettingID>1686376</SettingID><SettingValue>0</SettingValue><ValueType>Dword</ValueType></ProfileSetting>
      <ProfileSetting><SettingNameInfo>Texture filtering - Trilinear optimization</SettingNameInfo><SettingID>3066610</SettingID><SettingValue>1</SettingValue><ValueType>Dword</ValueType></ProfileSetting>
      <ProfileSetting><SettingNameInfo>Texture filtering - Anisotropic filter optimization</SettingNameInfo><SettingID>8703344</SettingID><SettingValue>1</SettingValue><ValueType>Dword</ValueType></ProfileSetting>
      <ProfileSetting><SettingNameInfo>Texture filtering - Anisotropic sample optimization</SettingNameInfo><SettingID>15151633</SettingID><SettingValue>1</SettingValue><ValueType>Dword</ValueType></ProfileSetting>
      <ProfileSetting><SettingNameInfo>Anisotropic filtering mode</SettingNameInfo><SettingID>282245910</SettingID><SettingValue>1</SettingValue><ValueType>Dword</ValueType></ProfileSetting>
      <ProfileSetting><SettingNameInfo>Anisotropic filtering setting</SettingNameInfo><SettingID>270426537</SettingID><SettingValue>1</SettingValue><ValueType>Dword</ValueType></ProfileSetting>
    </Settings>
  </Profile>
</ArrayOfProfile>
'@ | ForEach-Object { Write-GamePackFile $fnip $_ }

$G = 'Game: Fortnite'
Add-Tweak 'fn-prio' $G 'Fortnite: start at HIGH CPU priority (OS-native)' 'All' 'All' 'All' 'Safe' 'Windows starts FortniteClient-Win64-Shipping.exe at High CPU + High I/O priority every launch. Bypasses the EAC access-denied that Process Lasso hits.' '$k = "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Image File Execution Options\FortniteClient-Win64-Shipping.exe\PerfOptions"; if (-not (Test-Path -LiteralPath $k)) { New-Item $k -Force | Out-Null }; New-ItemProperty $k -Name CpuPriorityClass -Value 2 -PropertyType DWord -Force | Out-Null; New-ItemProperty $k -Name IoPriority -Value 3 -PropertyType DWord -Force | Out-Null' '$b = "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Image File Execution Options\FortniteClient-Win64-Shipping.exe"; $k = $b + "\PerfOptions"; Remove-ItemProperty -LiteralPath $k -Name CpuPriorityClass -ErrorAction SilentlyContinue; Remove-ItemProperty -LiteralPath $k -Name IoPriority -ErrorAction SilentlyContinue; foreach ($p in @($k, $b)) { $i = Get-Item -LiteralPath $p -ErrorAction SilentlyContinue; if ($i -and $i.SubKeyCount -eq 0 -and $i.ValueCount -eq 0) { Remove-Item -LiteralPath $p -Force -ErrorAction SilentlyContinue } }'

$fnNipApply = New-NipImportPayload $fnip 'NVIDIA Fortnite profile imported (14 settings).'
Add-Tweak 'fn-nip' $G 'Fortnite: import NVIDIA driver profile (14 settings)' 'All' 'NVIDIA' 'All' 'Safe' 'Power=prefer max, Low Latency=Ultra, pre-rendered=1, vsync force-off, highest refresh, unlimited shader cache, no sysmem fallback, texture filtering high-performance bundle. Requires bundled nvidiaProfileInspector.' $fnNipApply ''

$fnCfgApply = '$exe = Get-Process FortniteClient-Win64-Shipping -ErrorAction SilentlyContinue; if ($exe) { Write-Output "Fortnite is RUNNING - close it first." } else { $ini = $env:LOCALAPPDATA + "\FortniteGame\Saved\Config\WindowsClient\GameUserSettings.ini"; if (Test-Path $ini) { Copy-Item $ini ($ini + ".bak") -Force; $c = [IO.File]::ReadAllText($ini); $c = $c -replace "FullscreenMode=1","FullscreenMode=0" -replace "LastConfirmedFullscreenMode=1","LastConfirmedFullscreenMode=0" -replace "PreferredFullscreenMode=1","PreferredFullscreenMode=0" -replace "bShowGrass=True","bShowGrass=False" -replace "bUseVSync=True","bUseVSync=False" -replace "LowInputLatencyModeIsEnabled=False","LowInputLatencyModeIsEnabled=True"; [IO.File]::WriteAllText($ini, $c, [System.Text.UTF8Encoding]::new($false)); Write-Output "GameUserSettings.ini optimised (backup .bak saved)." } else { Write-Output "Fortnite config not found." } }'
$fnCfgRevert = '$ini = $env:LOCALAPPDATA + "\FortniteGame\Saved\Config\WindowsClient\GameUserSettings.ini"; if (Test-Path ($ini + ".bak")) { Copy-Item ($ini + ".bak") $ini -Force }'
Add-Tweak 'fn-config' $G 'Fortnite: config tweaks (exclusive fullscreen, grass off, vsync off, low latency on)' 'All' 'All' 'All' 'Medium' 'Edits GameUserSettings.ini: FullscreenMode=0 (exclusive), bShowGrass=False, bUseVSync=False, LowInputLatencyMode on. Game must be CLOSED.' $fnCfgApply $fnCfgRevert

Add-Tweak 'fn-defex' $G 'Fortnite: Defender exclusion (if Defender active)' 'All' 'All' 'All' 'Medium' 'Stops real-time scanning of pak/shader files. Only relevant if Defender is enabled. Security tradeoff: game folder is not scanned.' '$d = Get-Service WinDefend -ErrorAction SilentlyContinue; if ($d -and $d.Status -eq "Running") { Add-MpPreference -ExclusionPath "C:\Program Files\Epic Games\Fortnite"; Write-Output "Exclusion added." } else { Write-Output "Defender not running - nothing to do." }' 'Remove-MpPreference -ExclusionPath "C:\Program Files\Epic Games\Fortnite" -ErrorAction SilentlyContinue'

# --- generic game priority builder ---
$GamePrios = @(
    @('Game: CS2','cs2.exe'), @('Game: Valorant','VALORANT-Win64-Shipping.exe'), @('Game: Apex Legends','r5apex.exe'),
    @('Game: Call of Duty','cod.exe'), @('Game: Rust','RustClient.exe'), @('Game: GTA V','GTA5.exe'),
    @('Game: Overwatch 2','Overwatch.exe'), @('Game: Roblox','RobloxPlayerBeta.exe')
)
foreach ($gp in $GamePrios) {
    $gameCat = $gp[0]; $gameExe = $gp[1]
    $apply = '$k = "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Image File Execution Options\' + $gameExe + '\PerfOptions"; if (-not (Test-Path -LiteralPath $k)) { New-Item -Path $k -Force | Out-Null }; New-ItemProperty $k -Name CpuPriorityClass -Value 2 -PropertyType DWord -Force | Out-Null; Write-Output "' + $gameExe + ' will start at High priority."'
    # revert removes only what apply added: the exe key can also hold Exploit Protection / debugger settings
    $revert = '$b = "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Image File Execution Options\' + $gameExe + '"; $k = $b + "\PerfOptions"; Remove-ItemProperty -LiteralPath $k -Name CpuPriorityClass -ErrorAction SilentlyContinue; foreach ($p in @($k, $b)) { $i = Get-Item -LiteralPath $p -ErrorAction SilentlyContinue; if ($i -and $i.SubKeyCount -eq 0 -and $i.ValueCount -eq 0) { Remove-Item -LiteralPath $p -Force -ErrorAction SilentlyContinue } }; Write-Output "' + $gameExe + ' back to normal priority (Windows default)."'
    Add-Tweak ('prio-' + $gameExe) $gameCat ($gameCat.Replace('Game: ','') + ': start at HIGH CPU priority') 'All' 'All' 'All' 'Safe' ('OS-native high priority for ' + $gameExe + ' - applies every launch, no tool needed.') $apply $revert
}

Add-Tweak 'cs2-nip' 'Game: CS2' 'CS2: NVIDIA profile (prefer max + Low Latency Ultra)' 'All' 'NVIDIA' 'All' 'Safe' 'Imports power management + low latency into the CS2 driver profile via bundled inspector (works if the driver DB has a Counter-Strike 2 profile).' (New-NipImportPayload (Join-Path $PackDir 'cs2.nip') 'NVIDIA Counter-Strike 2 profile imported.') ''
$cs2xml = @'
<?xml version="1.0" encoding="utf-16"?>
<ArrayOfProfile><Profile><ProfileName>Counter-Strike 2</ProfileName><Executeables /><Settings><ProfileSetting><SettingNameInfo>Power management mode</SettingNameInfo><SettingID>274197361</SettingID><SettingValue>1</SettingValue><ValueType>Dword</ValueType></ProfileSetting><ProfileSetting><SettingNameInfo>FRL Low Latency</SettingNameInfo><SettingID>277041152</SettingID><SettingValue>2</SettingValue><ValueType>Dword</ValueType></ProfileSetting></Settings></Profile></ArrayOfProfile>
'@
Write-GamePackFile (Join-Path $PackDir 'cs2-template.xml') $cs2xml
Write-GamePackFile (Join-Path $PackDir 'cs2.nip') $cs2xml

Add-Tweak 'val-note' 'Game: Valorant' 'Valorant: in-game recommendations' 'All' 'All' 'All' 'Safe' 'Set Multithreaded Rendering ON, VSync OFF, NVIDIA Reflex ON+Boost. Vanguard cannot and should not be tweaked.' 'Write-Output "In-game: Multithreaded Rendering ON, Reflex ON+Boost, VSync OFF."' ''

# ===================== RAINBOW SIX SIEGE - in-depth profile =====================
# Uses the real GameSettings.ini schema (keys verified against a dumped config:
# [DISPLAY] FPSLimit/NVReflex, [DISPLAY_SETTINGS] VSync/WindowMode/MaxGPUBufferedFrame,
# [CUSTOM_QUALITY] Geometry/Lighting/Shadow/Reflection/VFX/AA/AO/DOF/LensEffects, [INPUT] RawInputMouseKeyboard).
function Get-R6Folders {
    $found = New-Object System.Collections.ArrayList
    $roots = @(
        'C:\Program Files (x86)\Steam\steamapps\common', 'C:\Program Files\Steam\steamapps\common',
        'D:\SteamLibrary\steamapps\common', 'E:\SteamLibrary\steamapps\common',
        'C:\Program Files (x86)\Ubisoft\Ubisoft Game Launcher\games', 'D:\Ubisoft\Ubisoft Game Launcher\games',
        'D:\Games', 'E:\Games'
    )
    foreach ($r in $roots) {
        if (Test-Path -LiteralPath $r) {
            foreach ($d in @(Get-ChildItem -LiteralPath $r -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -match 'Rainbow Six' })) {
                if (-not $found.Contains($d.FullName)) { [void]$found.Add($d.FullName) }
            }
        }
    }
    return $found
}
function Get-R6IniFile {
    # Documents is often redirected (OneDrive, another drive): ask Windows first, then the usual fallbacks
    $docs = @()
    try { $docs += [Environment]::GetFolderPath('MyDocuments') } catch { }
    if ($env:USERPROFILE) { $docs += (Join-Path $env:USERPROFILE 'Documents') }
    if ($env:OneDrive) { $docs += (Join-Path $env:OneDrive 'Documents') }
    foreach ($d in @($docs | Where-Object { $_ } | Select-Object -Unique)) {
        $base = Join-Path $d 'My Games\Rainbow Six - Siege'
        if (-not (Test-Path -LiteralPath $base)) { continue }
        $f = @(Get-ChildItem -LiteralPath $base -Recurse -Filter GameSettings.ini -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 1)
        if ($f.Count) { return $f[0].FullName }
    }
    return $null
}
function Set-R6IniKeys {
    param($Keys)
    if (Get-Process RainbowSix, RainbowSix_BE, RainbowSix_Vulkan -ErrorAction SilentlyContinue) { Write-Output 'Rainbow Six is running - close the game first (otherwise settings get overwritten on exit).'; return }
    $ini = Get-R6IniFile
    if (-not $ini) { Write-Output 'GameSettings.ini not found. Launch Rainbow Six Siege at least once, then re-run.'; return }
    try {
        # keep the file's own encoding and line endings
        $bytes = [IO.File]::ReadAllBytes($ini)
        $enc = New-Object System.Text.UTF8Encoding($false)
        if ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) { $enc = New-Object System.Text.UTF8Encoding($true) }
        elseif ($bytes.Length -ge 2 -and $bytes[0] -eq 0xFF -and $bytes[1] -eq 0xFE) { $enc = [Text.Encoding]::Unicode }
        $t = [IO.File]::ReadAllText($ini)
        $updated = New-Object System.Collections.ArrayList
        foreach ($k in @($Keys.Keys | Sort-Object)) {
            $pat = '(?m)^' + [regex]::Escape($k) + '=[^\r\n]*'
            if ($t -match $pat) {
                $t = [regex]::Replace($t, $pat, ($k + '=' + ([string]$Keys[$k]).Replace('$', '$$')))
                [void]$updated.Add($k)
            }
        }
        if ($updated.Count -eq 0) { Write-Output 'No matching keys found - file unchanged (launch the game once first).'; return }
        if (-not (Test-Path -LiteralPath ($ini + '.r6bak'))) { Copy-Item -LiteralPath $ini -Destination ($ini + '.r6bak') -Force -ErrorAction Stop }
        [IO.File]::WriteAllText($ini, $t, $enc)
        Write-Output ('Updated: ' + ($updated -join ', ') + ' - restart the game to apply. (backup: .r6bak)')
    } catch {
        Write-Output ('Could not update GameSettings.ini (' + $_.Exception.Message + ') - is it read-only or open in another program?')
    }
}
function Restore-R6Ini {
    $ini = Get-R6IniFile
    if (-not $ini) { Write-Output 'GameSettings.ini not found.'; return }
    if (Test-Path -LiteralPath ($ini + '.r6bak')) {
        try { Copy-Item -LiteralPath ($ini + '.r6bak') -Destination $ini -Force -ErrorAction Stop; Write-Output 'R6 config restored from the optimiser backup (.r6bak).' }
        catch { Write-Output ('Could not restore GameSettings.ini (' + $_.Exception.Message + ') - close the game and check the file is not read-only.') }
    }
    else { Write-Output 'No optimiser backup found (.r6bak) - nothing to restore.' }
}

# NVIDIA driver profile for R6 (same 14 validated settings as Fortnite; binds to both exes)
$r6nip = Join-Path $PackDir 'rs6-latency.nip'
@'
<?xml version="1.0" encoding="utf-16"?>
<ArrayOfProfile>
  <Profile>
    <ProfileName>Tom Clancy's Rainbow Six Siege</ProfileName>
    <Executeables>
      <Executeable>rainbowsix.exe</Executeable>
      <Executeable>rainbowsix_be.exe</Executeable>
    </Executeables>
    <Settings>
      <ProfileSetting><SettingNameInfo>Power management mode</SettingNameInfo><SettingID>274197361</SettingID><SettingValue>1</SettingValue><ValueType>Dword</ValueType></ProfileSetting>
      <ProfileSetting><SettingNameInfo>Low latency mode</SettingNameInfo><SettingID>277041152</SettingID><SettingValue>2</SettingValue><ValueType>Dword</ValueType></ProfileSetting>
      <ProfileSetting><SettingNameInfo>Maximum pre-rendered frames</SettingNameInfo><SettingID>8102046</SettingID><SettingValue>1</SettingValue><ValueType>Dword</ValueType></ProfileSetting>
      <ProfileSetting><SettingNameInfo>Vertical sync</SettingNameInfo><SettingID>11041231</SettingID><SettingValue>1620202130</SettingValue><ValueType>Dword</ValueType></ProfileSetting>
      <ProfileSetting><SettingNameInfo>Preferred refresh rate</SettingNameInfo><SettingID>6600001</SettingID><SettingValue>1</SettingValue><ValueType>Dword</ValueType></ProfileSetting>
      <ProfileSetting><SettingNameInfo>Shader disk cache maximum size</SettingNameInfo><SettingID>11306135</SettingID><SettingValue>4294967295</SettingValue><ValueType>Dword</ValueType></ProfileSetting>
      <ProfileSetting><SettingNameInfo>CUDA Sysmem Fallback Policy</SettingNameInfo><SettingID>283962569</SettingID><SettingValue>1</SettingValue><ValueType>Dword</ValueType></ProfileSetting>
      <ProfileSetting><SettingNameInfo>Texture filtering - Quality</SettingNameInfo><SettingID>13510289</SettingID><SettingValue>20</SettingValue><ValueType>Dword</ValueType></ProfileSetting>
      <ProfileSetting><SettingNameInfo>Texture filtering - Negative LOD bias</SettingNameInfo><SettingID>1686376</SettingID><SettingValue>0</SettingValue><ValueType>Dword</ValueType></ProfileSetting>
      <ProfileSetting><SettingNameInfo>Texture filtering - Trilinear optimization</SettingNameInfo><SettingID>3066610</SettingID><SettingValue>1</SettingValue><ValueType>Dword</ValueType></ProfileSetting>
      <ProfileSetting><SettingNameInfo>Texture filtering - Anisotropic filter optimization</SettingNameInfo><SettingID>8703344</SettingID><SettingValue>1</SettingValue><ValueType>Dword</ValueType></ProfileSetting>
      <ProfileSetting><SettingNameInfo>Texture filtering - Anisotropic sample optimization</SettingNameInfo><SettingID>15151633</SettingID><SettingValue>1</SettingValue><ValueType>Dword</ValueType></ProfileSetting>
      <ProfileSetting><SettingNameInfo>Anisotropic filtering mode</SettingNameInfo><SettingID>282245910</SettingID><SettingValue>1</SettingValue><ValueType>Dword</ValueType></ProfileSetting>
      <ProfileSetting><SettingNameInfo>Anisotropic filtering setting</SettingNameInfo><SettingID>270426537</SettingID><SettingValue>1</SettingValue><ValueType>Dword</ValueType></ProfileSetting>
    </Settings>
  </Profile>
</ArrayOfProfile>
'@ | ForEach-Object { Write-GamePackFile $r6nip $_ }

$R6 = 'Game: Rainbow Six Siege'

$r6PrioApply = '$names = @("RainbowSix.exe","RainbowSix_BE.exe"); foreach ($nm in $names) { $k = "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Image File Execution Options\" + $nm + "\PerfOptions"; if (-not (Test-Path -LiteralPath $k)) { New-Item $k -Force | Out-Null }; New-ItemProperty $k -Name CpuPriorityClass -Value 2 -PropertyType DWord -Force | Out-Null; New-ItemProperty $k -Name IoPriority -Value 3 -PropertyType DWord -Force | Out-Null }; Write-Output "RainbowSix.exe + RainbowSix_BE.exe will start at High CPU + High I/O priority every launch."'
$r6PrioRevert = '$names = @("RainbowSix.exe","RainbowSix_BE.exe"); foreach ($nm in $names) { $b = "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Image File Execution Options\" + $nm; $k = $b + "\PerfOptions"; Remove-ItemProperty -LiteralPath $k -Name CpuPriorityClass -ErrorAction SilentlyContinue; Remove-ItemProperty -LiteralPath $k -Name IoPriority -ErrorAction SilentlyContinue; foreach ($p in @($k, $b)) { $i = Get-Item -LiteralPath $p -ErrorAction SilentlyContinue; if ($i -and $i.SubKeyCount -eq 0 -and $i.ValueCount -eq 0) { Remove-Item -LiteralPath $p -Force -ErrorAction SilentlyContinue } } }'
Add-Tweak 'r6-prio' $R6 'R6: start at HIGH CPU priority (OS-native)' 'All' 'All' 'All' 'Safe' 'Windows starts RainbowSix.exe and RainbowSix_BE.exe at High CPU + High I/O priority every launch (IFEO, same OS-level method as the Fortnite profile - BattlEye-safe).' $r6PrioApply $r6PrioRevert

$r6CfgApply = 'Set-R6IniKeys -Keys @{ "VSync"="0"; "WindowMode"="0"; "MaxGPUBufferedFrame"="1"; "DOF"="0"; "LensEffects"="0"; "RawInputMouseKeyboard"="1" }'
$r6CfgRevert = 'Restore-R6Ini'
Add-Tweak 'r6-config' $R6 'R6: competitive config (exclusive fullscreen + low latency bundle)' 'All' 'All' 'All' 'Medium' 'Edits GameSettings.ini: WindowMode=0 (exclusive fullscreen), VSync=0, MaxGPUBufferedFrame=1 (lowest pre-rendered frames), DOF+LensEffects off (cleaner picture), Raw Input on. Close the game first; backup saved (.r6bak).' $r6CfgApply $r6CfgRevert

$r6CapApply = '$rr = 144; try { $vc = Get-CimInstance Win32_VideoController -ErrorAction Stop | Where-Object { $_.CurrentRefreshRate -and $_.CurrentRefreshRate -gt 30 } | Sort-Object CurrentRefreshRate -Descending | Select-Object -First 1; if ($vc) { $rr = [int]$vc.CurrentRefreshRate } } catch { }; $cap = $rr + 3; if ($cap -lt 60) { $cap = 63 }; Write-Output ("Monitor " + $rr + "Hz: FPS cap " + $cap + " (refresh + 3 keeps latency low and smooths frame pacing)."); Set-R6IniKeys -Keys @{ "FPSLimit" = [string]$cap }'
$r6CapRevert = 'Restore-R6Ini'
Add-Tweak 'r6-fpscap' $R6 'R6: FPS cap = monitor refresh + 3 (BlurBusters style)' 'All' 'All' 'All' 'Medium' 'Reads your monitor refresh rate and sets FPSLimit to refresh+3 (e.g. 147 on 144Hz). Slightly under the cap keeps the render queue short: lower latency, better frame pacing. Below 30 disables the in-game limiter.' $r6CapApply $r6CapRevert

$r6QualApply = 'Set-R6IniKeys -Keys @{ "OverallQualityLevelName"="Custom"; "Geometry"="0"; "Lighting"="0"; "Shadow"="0"; "Reflection"="0"; "VFX"="0"; "AntiAliasing"="0"; "AO"="0"; "DOF"="0"; "LensEffects"="0" }'
$r6QualRevert = 'Restore-R6Ini'
Add-Tweak 'r6-quality' $R6 'R6: max-FPS visuals preset (shadows / reflection / VFX / AA lowest)' 'All' 'All' 'All' 'Medium' 'Sets the Custom quality tier to the competitive set: geometry/lighting/shadow/reflection/VFX/AA/AO/DOF/lens at the lowest level (max clarity + FPS). Skips texture quality so you keep your texture preference. Revert restores your pre-optimiser config.' $r6QualApply $r6QualRevert

$r6NipApply = New-NipImportPayload $r6nip 'NVIDIA Rainbow Six Siege profile imported (14 settings; binds to rainbowsix.exe + rainbowsix_be.exe).'
Add-Tweak 'r6-nip' $R6 'R6: import NVIDIA driver profile (14 settings)' 'All' 'NVIDIA' 'All' 'Safe' 'Power=prefer max performance, Low Latency=Ultra, pre-rendered frames=1, VSync force-off, highest refresh rate, unlimited shader cache, texture filtering high-performance bundle. Applied via the bundled NVIDIA Profile Inspector.' $r6NipApply ''

$r6ReflexApply = 'Set-R6IniKeys -Keys @{ "NVReflex"="2"; "NVReflexIndicator"="1" }'
$r6ReflexRevert = 'Restore-R6Ini'
Add-Tweak 'r6-reflex' $R6 'R6: NVIDIA Reflex On + Boost (config)' 'All' 'NVIDIA' 'All' 'Safe' 'Sets NVReflex=2 (On+Boost) and the in-game latency indicator on. Reflex drops click-to-display latency; Boost keeps GPU clocks pinned. Requires an NVIDIA GPU + Reflex-capable driver.' $r6ReflexApply $r6ReflexRevert

$r6AmdApply = 'Set-R6IniKeys -Keys @{ "EnableAMDMultiDraw"="1" }'
$r6AmdRevert = 'Restore-R6Ini'
Add-Tweak 'r6-amd' $R6 'R6: AMD profile (multi-draw + Adrenalin guidance)' 'All' 'AMD' 'All' 'Safe' 'Enables AMD multi-draw in the config and lists the Adrenalin setup that pairs with it: Radeon Anti-Lag = On, Enhanced Sync = Off, VSync = Off (in-game), Texture Filtering Quality = Performance. Test DX12 vs Vulkan renderer and keep the smoother one on your card.' $r6AmdApply $r6AmdRevert

$r6IntelApply = 'Write-Output "Intel Arc / Iris Xe playbook:"; Write-Output "  Arc Control: VSync = Off (application decides), Frame Limiter = Off (use the in-game cap), VRR = On"; Write-Output "  In-game: prefer the DX12 renderer; if FPS is low set Render Scaling 75-90 before dropping resolution"; Write-Output "  Keep ReBAR enabled in BIOS (big Arc win) - see the BIOS Advisor page."'
Add-Tweak 'r6-intel' $R6 'R6: Intel Arc / Iris guidance' 'All' 'Intel' 'All' 'Safe' 'Driver-side checklist for Intel GPUs: Arc Control VSync/frame-limiter off, VRR on, DX12 renderer preferred, Resizable BAR enabled (BIOS). Nothing is changed on disk - this is a read-me card.' $r6IntelApply ''

$r6DefexApply = '$dirs = @(Get-R6Folders); if ($dirs.Count -eq 0) { Write-Output "Rainbow Six Siege not found in common folders - if installed elsewhere, add the Defender exclusion manually." } else { $d = Get-Service WinDefend -ErrorAction SilentlyContinue; if ($d -and $d.Status -eq "Running") { foreach ($p in $dirs) { Add-MpPreference -ExclusionPath $p -ErrorAction SilentlyContinue; Write-Output ("exclusion added: " + $p) } } else { Write-Output "Defender not running - nothing to do." } }'
$r6DefexRevert = '$dirs = @(Get-R6Folders); foreach ($p in $dirs) { Remove-MpPreference -ExclusionPath $p -ErrorAction SilentlyContinue; Write-Output ("exclusion removed: " + $p) }'
Add-Tweak 'r6-defex' $R6 'R6: Defender exclusion for game folders (auto-detected)' 'All' 'All' 'All' 'Medium' 'Auto-detects the Steam / Ubisoft install folder and excludes it from Defender real-time scanning (smaller stutter spikes on asset loads). Security tradeoff: that folder is no longer scanned. Only acts if Defender is running.' $r6DefexApply $r6DefexRevert

$r6FsoApply = '$dirs = @(Get-R6Folders); $exes = @(); foreach ($d in $dirs) { foreach ($nm in @("RainbowSix.exe","RainbowSix_BE.exe")) { $p = Join-Path $d $nm; if (Test-Path $p) { $exes += $p } } }; if ($exes.Count -eq 0) { Write-Output "RainbowSix.exe not found in common folders - nothing changed." } else { $key = "HKCU:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\AppCompatFlags\Layers"; if (-not (Test-Path -LiteralPath $key)) { New-Item $key -Force | Out-Null }; foreach ($e in $exes) { $obj = Get-ItemProperty -Path $key -ErrorAction SilentlyContinue; $cur = ""; if ($obj -and $obj.PSObject.Properties[$e]) { $cur = "" + $obj.PSObject.Properties[$e].Value }; if ($cur -notmatch "DISABLEDXMAXIMIZEDWINDOWEDMODE") { $new = ($cur + " ~ DISABLEDXMAXIMIZEDWINDOWEDMODE").Trim(); Set-ItemProperty -Path $key -Name $e -Value $new -Force; Write-Output ("fullscreen optimizations disabled for: " + $e) } else { Write-Output ("already disabled: " + $e) } } }'
$r6FsoRevert = '$key = "HKCU:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\AppCompatFlags\Layers"; $obj = Get-ItemProperty -Path $key -ErrorAction SilentlyContinue; if ($obj) { foreach ($prop in @($obj.PSObject.Properties)) { if ($prop.Name -match "RainbowSix" -and ("" + $prop.Value) -match "DISABLEDXMAXIMIZEDWINDOWEDMODE") { $v = (("" + $prop.Value) -replace "~?\s*DISABLEDXMAXIMIZEDWINDOWEDMODE", "").Trim(); if ($v) { Set-ItemProperty -Path $key -Name $prop.Name -Value $v -Force } else { Remove-ItemProperty -Path $key -Name $prop.Name -Force -ErrorAction SilentlyContinue }; Write-Output ("FSO re-enabled for: " + $prop.Name) } } }'
Add-Tweak 'r6-fso' $R6 'R6: disable fullscreen optimizations (exclusive fullscreen fix)' 'All' 'All' 'All' 'Safe' 'Marks RainbowSix.exe with "Disable fullscreen optimizations" so Windows honours true exclusive fullscreen - lower input lag, no forced borderless. Auto-detects Steam/Ubisoft install paths.' $r6FsoApply $r6FsoRevert

$r6NoteApply = 'Write-Output "R6 optimiser playbook (set these in-game if not done by the config tweaks):"; Write-Output "  Display: Fullscreen | VSync Off | FPS cap = refresh + 3 | Reflex On+Boost (NVIDIA)"; Write-Output "  Graphics: Texture Medium/High | LOD High | Shading Low | Shadow Medium | Reflection Low | VFX Medium | AO Off | Lens Off | DOF Off"; Write-Output "  Accessibility: Motion Blur Off | Screen Shake Off"; Write-Output "  Controls: Raw Input On | Sensitivity per your preference"; Write-Output "  Renderer: try DX12 and Vulkan - keep the smoother one."'
Add-Tweak 'r6-note' $R6 'R6: in-game settings playbook (read me first)' 'All' 'All' 'All' 'Safe' 'The full recommended in-game setup from the competitive guides, in one card. Nothing is changed - apply the config/quality tweaks above to push it into GameSettings.ini automatically.' $r6NoteApply ''
