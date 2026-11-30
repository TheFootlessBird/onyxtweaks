# AEOX PORT - features ported from the open-source Aeox FPS toolkit.
# Covers: per-game system optimisation (true fullscreen + dedicated GPU) for 21 games,
# AMD dual-CCD X3D V-Cache steering, steady Wi-Fi roaming, pre-match background cleanup,
# a full PC checkup report and a GPU driver version check.
# Apply/Revert strings are SINGLE-quoted so $vars resolve at apply time.
$T2 = 'External Tools'

function New-AeoxGameApply([string[]]$ExeNames, [string]$SteamRel, [string[]]$ExtraRoots) {
    $namesLit = "@('" + ($ExeNames -join "','") + "')"
    $steamCand = ''
    if ($SteamRel) {
        $rel = $SteamRel.Replace("'", "''")
        $steamCand = "if (`$sp) { `$cand += (Join-Path `$sp 'steamapps\common\$rel'); " +
            "`$lf = Join-Path `$sp 'steamapps\libraryfolders.vdf'; " +
            "if (Test-Path -LiteralPath `$lf) { foreach (`$m in [regex]::Matches((Get-Content -LiteralPath `$lf -Raw), '`"path`"\s+`"([^`"]+)`"')) { `$cand += (Join-Path `$m.Groups[1].Value 'steamapps\common\$rel') } } } "
    }
    $extraLit = ''
    if ($ExtraRoots.Count -gt 0) {
        $parts = @($ExtraRoots | ForEach-Object { '"' + $_.Replace('$DRV', '$d').Replace("'", "''") + '"' })
        $extraLit = 'foreach ($d in @(Get-PSDrive -PSProvider FileSystem -ErrorAction SilentlyContinue | Where-Object { $_.Root -match ''^[A-Za-z]:\\$'' } | ForEach-Object { $_.Root.TrimEnd(''\'') })) { $cand += @(' + ($parts -join ',') + ') } '
    }
    $apply =
        '$names = ' + $namesLit + '; $exe = $null; ' +
        'foreach ($n in $names) { $pn = $n.Substring(0, $n.Length - 4); $p = Get-Process -Name $pn -ErrorAction SilentlyContinue | Select-Object -First 1; if ($p) { try { $exe = $p.Path } catch { } } } ' +
        'if (-not $exe) { $cand = @(); $sp = (Get-ItemProperty ''HKLM:\SOFTWARE\WOW6432Node\Valve\Steam'' -Name InstallPath -ErrorAction SilentlyContinue).InstallPath; ' + $steamCand + $extraLit +
        'foreach ($c in $cand) { if ($c -and (Test-Path -LiteralPath $c)) { $exe = $c; break } } } ' +
        'if (-not $exe) { Write-Output ''Game not found - launch it once (or install it), then run this again.''; return }; ' +
        '$gpus = @(Get-CimInstance Win32_VideoController | Where-Object { $_.Name -and $_.Name -notmatch ''Basic Render|Microsoft Basic'' }); ' +
        '$k1 = ''HKCU:\Software\Microsoft\Windows NT\CurrentVersion\AppCompatFlags\Layers''; if (-not (Test-Path $k1)) { New-Item $k1 -Force | Out-Null }; ' +
        'New-ItemProperty $k1 -Name $exe -Value ''~ DISABLEDXMAXIMIZEDWINDOWEDMODE'' -PropertyType String -Force | Out-Null; ' +
        'if ($gpus.Count -ge 2) { $k2 = ''HKCU:\Software\Microsoft\DirectX\UserGpuPreferences''; if (-not (Test-Path $k2)) { New-Item $k2 -Force | Out-Null }; ' +
        'New-ItemProperty $k2 -Name $exe -Value ''GpuPreference=2;'' -PropertyType String -Force | Out-Null; ' +
        'Write-Output (''True fullscreen + dedicated GPU forced for '' + $exe) } ' +
        'else { Write-Output (''True fullscreen set for '' + $exe + '' (single GPU detected - GPU forcing not needed)'') }'
    # Revert works without the game running: it removes this game's entries by exe file name from both keys.
    $revert =
        '$names = ' + $namesLit + '; $n = 0; ' +
        'foreach ($sub in ''Software\Microsoft\Windows NT\CurrentVersion\AppCompatFlags\Layers'', ''Software\Microsoft\DirectX\UserGpuPreferences'') { ' +
        '$rk = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($sub, $true); if (-not $rk) { continue }; ' +
        'try { foreach ($v in @($rk.GetValueNames())) { foreach ($nm in $names) { if ($v.EndsWith(''\'' + $nm, [StringComparison]::OrdinalIgnoreCase)) { $rk.DeleteValue($v, $false); $n++ } } } } finally { $rk.Close() } }; ' +
        'Write-Output (''Reverted: removed '' + $n + '' fullscreen/GPU entr'' + $(if ($n -eq 1) { ''y'' } else { ''ies'' }) + '' for this game.'')'
    return @{ Apply = $apply; Revert = $revert }
}

function Add-AeoxGame([string]$Id, [string]$Game, [string[]]$ExeNames, [string]$SteamRel, [string[]]$ExtraRoots) {
    $s = New-AeoxGameApply $ExeNames $SteamRel $ExtraRoots
    Add-Tweak $Id ("Game: " + $Game) ($Game + ': true fullscreen + dedicated GPU') 'All' 'All' 'All' 'Safe' ('Ported from Aeox: disables fullscreen optimizations (true exclusive fullscreen, lowest input delay) and, on dual-GPU systems, forces the game onto the dedicated graphics card. Finds the game automatically - running process first, then Steam libraries and common install paths. Reverts cleanly.') $s.Apply $s.Revert
}

Add-AeoxGame 'ag-fortnite'  'Fortnite'  @('FortniteClient-Win64-Shipping.exe') '' @('$DRV\Program Files\Epic Games\Fortnite\FortniteGame\Binaries\Win64\FortniteClient-Win64-Shipping.exe')
Add-AeoxGame 'ag-valorant'  'Valorant'  @('VALORANT-Win64-Shipping.exe') '' @('$DRV\Riot Games\VALORANT\ShootingGame\Binaries\Win64\VALORANT-Win64-Shipping.exe')
Add-AeoxGame 'ag-cs2'       'CS2'       @('cs2.exe') 'Counter-Strike Global Offensive\game\bin\win64\cs2.exe' @()
Add-AeoxGame 'ag-apex'      'Apex Legends' @('r5apex.exe') 'Apex Legends\r5apex.exe' @('$DRV\Program Files\Origin Games\Apex\r5apex.exe')
Add-AeoxGame 'ag-cod'       'Call of Duty' @('cod.exe') 'Call of Duty HQ\cod.exe' @()
Add-AeoxGame 'ag-bf6'       'Battlefield 6' @('bf6.exe') 'Battlefield 6\bf6.exe' @('$DRV\Program Files\EA Games\Battlefield 6\bf6.exe')
Add-AeoxGame 'ag-ow2'       'Overwatch 2' @('Overwatch.exe') '' @('$DRV\Program Files\Overwatch\Overwatch.exe', '$DRV\Program Files (x86)\Overwatch\Overwatch.exe')
Add-AeoxGame 'ag-gta5'      'GTA V'     @('GTA5.exe') 'Grand Theft Auto V\GTA5.exe' @('$DRV\Program Files\Rockstar Games\Grand Theft Auto V\GTA5.exe')
Add-AeoxGame 'ag-destiny2'  'Destiny 2' @('destiny2.exe') 'Destiny 2\destiny2.exe' @()
Add-AeoxGame 'ag-minecraft' 'Minecraft' @('javaw.exe') '' @()
Add-AeoxGame 'ag-finals'    'The Finals' @('Discovery.exe') 'The Finals\Discovery\Binaries\Win64\Discovery.exe' @()
Add-AeoxGame 'ag-arcraiders' 'Arc Raiders' @('PioneerGame.exe') 'Arc Raiders\PioneerGame.exe' @()
Add-AeoxGame 'ag-marvel'    'Marvel Rivals' @('Marvel-Win64-Shipping.exe') 'MarvelRivals\MarvelGame\Marvel\Binaries\Win64\Marvel-Win64-Shipping.exe' @()
Add-AeoxGame 'ag-pubg'      'PUBG'      @('TslGame.exe') 'PUBG\TslGame\Binaries\Win64\TslGame.exe' @()
Add-AeoxGame 'ag-r6'        'Rainbow Six Siege' @('RainbowSix.exe') '' @('$DRV\Program Files\Ubisoft\Ubisoft Game Launcher\games\Tom Clancy''s Rainbow Six Siege\RainbowSix.exe')
Add-AeoxGame 'ag-rl'        'Rocket League' @('RocketLeague.exe') 'rocketleague\Binaries\Win64\RocketLeague.exe' @('$DRV\Program Files\Epic Games\rocketleague\Binaries\Win64\RocketLeague.exe')
Add-AeoxGame 'ag-delta'     'Delta Force' @('DeltaForceClient-Win64-Shipping.exe') 'Delta Force\Game\DeltaForce\Binaries\Win64\DeltaForceClient-Win64-Shipping.exe' @()
Add-AeoxGame 'ag-abi'       'Arena Breakout Infinite' @('UAGame.exe') 'ABInfinite\ABInfinite\Binaries\Win64\UAGame.exe' @()
Add-AeoxGame 'ag-rust'      'Rust'      @('RustClient.exe') 'Rust\RustClient.exe' @()
Add-AeoxGame 'ag-wt'        'War Thunder' @('aces.exe') 'War Thunder\win64\aces.exe' @()
Add-AeoxGame 'ag-lol'       'League of Legends' @('League of Legends.exe') '' @('$DRV\Riot Games\League of Legends\Game\League of Legends.exe')

# --- AMD dual-CCD X3D: prefer the 3D V-Cache cores for games (Aeox "vcache-first") ---
$vcApply = '$svc = ''HKLM:\SYSTEM\CurrentControlSet\Services\amd3dvcache''; if (-not (Test-Path $svc)) { Write-Output ''amd3dvcache service not present - this tweak needs a dual-CCD Ryzen X3D (7900X3D/7950X3D/9950X3D).''; return }; $k = $svc + ''\Preferences''; if (-not (Test-Path $k)) { New-Item $k -Force | Out-Null }; New-ItemProperty $k -Name DefaultType -Value 1 -PropertyType DWord -Force | Out-Null; Write-Output ''Games will prefer the 3D V-Cache cores (like a single-CCD X3D). Restart to activate.'''
$vcRevert = '$k = ''HKLM:\SYSTEM\CurrentControlSet\Services\amd3dvcache\Preferences''; if (Test-Path $k) { New-ItemProperty $k -Name DefaultType -Value 0 -PropertyType DWord -Force | Out-Null }; Write-Output ''Back to default scheduling. Restart to activate.'''
Add-Tweak 'aeox-vcache' 'CPU (vendor)' 'Games on V-Cache cores first (dual-CCD X3D)' 'AMD' 'All' 'All' 'Medium' 'Ported from Aeox: tells the AMD 3D V-Cache driver to schedule games onto the cache-heavy cores first, like a single-CCD X3D. Only applies on dual-CCD X3D chips (7900X3D / 7950X3D / 9950X3D) - no effect anywhere else. Restart required.' $vcApply $vcRevert

# --- Steady Wi-Fi: stop the adapter roaming mid-match (Aeox "wifi-roaming") ---
$wrApply = '$n = 0; foreach ($a in @(Get-NetAdapter -Physical -ErrorAction SilentlyContinue | Where-Object { $_.NdisPhysicalMedium -eq 9 })) { $p = Get-NetAdapterAdvancedProperty -Name $a.Name -ErrorAction SilentlyContinue | Where-Object { $_.RegistryKeyword -match ''^Roam(ing)?Aggressiveness$'' } | Select-Object -First 1; if (-not $p) { continue }; $vals = @($p.ValidRegistryValues | ForEach-Object { $_ -as [int] } | Where-Object { $null -ne $_ } | Sort-Object); $low = ''1''; if ($vals.Count) { $low = [string]$vals[0] }; try { Set-NetAdapterAdvancedProperty -Name $a.Name -RegistryKeyword $p.RegistryKeyword -RegistryValue $low -NoRestart -ErrorAction Stop; $n++ } catch { Write-Output (''Could not change '' + $a.Name + '': '' + $_.Exception.Message) } }; if ($n -eq 0) { Write-Output ''No Wi-Fi adapter with a roaming setting found (wired-only machine or driver without the option) - nothing to do.'' } else { Write-Output (''Roaming aggressiveness set to lowest on '' + $n + '' Wi-Fi adapter(s). Reconnect (or reboot) to activate.'') }'
$wrRevert = '$n = 0; foreach ($a in @(Get-NetAdapter -Physical -ErrorAction SilentlyContinue | Where-Object { $_.NdisPhysicalMedium -eq 9 })) { $p = Get-NetAdapterAdvancedProperty -Name $a.Name -ErrorAction SilentlyContinue | Where-Object { $_.RegistryKeyword -match ''^Roam(ing)?Aggressiveness$'' } | Select-Object -First 1; if (-not $p) { continue }; try { Reset-NetAdapterAdvancedProperty -Name $a.Name -RegistryKeyword $p.RegistryKeyword -NoRestart -ErrorAction Stop; $n++ } catch { Write-Output (''Could not reset '' + $a.Name + '': '' + $_.Exception.Message) } }; $cls = ''HKLM:\SYSTEM\CurrentControlSet\Control\Class\{4d36e972-e325-11ce-bfc1-08002be10318}''; foreach ($k in @(Get-ChildItem -LiteralPath $cls -ErrorAction SilentlyContinue)) { if ($null -ne $k.GetValue(''RoamingAggressiveness'') -and -not (Test-Path -LiteralPath ($k.PSPath + ''\Ndi\Params\RoamingAggressiveness''))) { Remove-ItemProperty -LiteralPath $k.PSPath -Name RoamingAggressiveness -ErrorAction SilentlyContinue } }; Write-Output (''Roaming aggressiveness restored to the driver default on '' + $n + '' adapter(s). Reconnect to activate.'')'
Add-Tweak 'aeox-wifi-steady' 'Network & Latency' 'Steady Wi-Fi (roaming aggressiveness lowest)' 'All' 'All' 'All' 'Medium' 'Ported from Aeox: stops your Wi-Fi adapter hunting for other access points mid-match - a common cause of lag spikes every minute or so. Skips itself on wired-only machines.' $wrApply $wrRevert

# --- Pre-match cleanup: close background apps (Aeox "Background") ---
$pmApply = @'
$keep = @('onyx','steam','steamwebhelper','steamservice','epicgameslauncher','epicwebhelper','epiconlineservices','battle.net','agent','blizzarderror','riotclientservices','riotclientux','riotclientuxrender','riotclientcrashhandler','eadesktop','eabackgroundservice','upc','ubisoftconnect','uplaywebcore','galaxyclient','galaxyclientservice','rockstarservice','socialclubhelper','easyanticheat','easyanticheat_eos','beservice','vgc','vgtray','faceit','faceitservice','explorer','dwm','audiodg','sihost','taskhostw','ctfmon','runtimebroker','searchhost','textinputhost','startmenuexperiencehost','shellexperiencehost','applicationframehost','systemsettings','python','powershell','pwsh','cmd','windowsterminal','conhost','dllhost','dotnet','node','java','javaw','git','bash','wsl','code')
$rows = @{}
foreach ($p in (Get-Process -ErrorAction SilentlyContinue)) {
    if ($p.MainWindowTitle -or -not $p.Path) { continue }
    if ($p.Path -match '\\Windows\\') { continue }
    $root = $p.ProcessName.ToLowerInvariant()
    if ($keep -contains $root) { continue }
    if (-not $rows.ContainsKey($root)) { $rows[$root] = @{ N = $root; C = 0; Mem = 0; P = $null } }
    $rows[$root].C++
    $rows[$root].Mem += [int]($p.WorkingSet64 / 1MB)
    if (-not $rows[$root].P) { $rows[$root].P = $p }
}
$list = @($rows.Values | Sort-Object Mem -Descending)
if ($list.Count -eq 0) { Write-Output 'No background apps to close - already clean.'; return }
Write-Output ('Background apps found: ' + $list.Count + ' groups, top: ' + (($list | Select-Object -First 5 | ForEach-Object { $_.N + ' (' + $_.Mem + ' MB)' }) -join ', '))
$closed = 0
foreach ($r in $list) {
    try {
        $null = $r.P.CloseMainWindow()
        Start-Sleep -Milliseconds 100
        if (-not $r.P.HasExited) { $r.P.Kill() }
        $closed++
    } catch { }
}
Write-Output ('Closed ' + $closed + ' of ' + $list.Count + ' groups. Games, launchers, anti-cheat and system processes were left alone.')
'@
Add-Tweak 'tool-prematch' $T2 'Pre-match cleanup - close background apps' 'All' 'All' 'All' 'Medium' 'Ported from Aeox: closes background applications before you play (browsers, updaters, helper apps) while protecting games, launchers, anti-cheat and system processes. Run it right before a match. Nothing is uninstalled - closed apps come back when you open them again.' $pmApply ''

# --- Full PC checkup report (Aeox "Checkup") ---
$ckApply = @'
$global:onyxChk = New-Object System.Collections.ArrayList
function L([string]$s) { [void]$global:onyxChk.Add($s) }
$vc = Get-CimInstance Win32_VideoController | Where-Object { $_.Name -and $_.Name -notmatch 'Basic Render' } | Select-Object -First 1
if ($vc) {
    if ($vc.MaxRefreshRate -and $vc.CurrentRefreshRate -and ([int]$vc.MaxRefreshRate -gt [int]$vc.CurrentRefreshRate + 1)) {
        L ('[!] Monitor: running at ' + $vc.CurrentRefreshRate + ' Hz but it supports ' + $vc.MaxRefreshRate + ' Hz - set it in Settings > Display > Advanced display.')
    } else { L ('[ok] Monitor: ' + $vc.CurrentRefreshRate + ' Hz (highest available).') }
}
$plan = (powercfg /getactivescheme 2>$null) -join ''
if ($plan -match 'a1841308-3541-4fab-bc81-f71556f20b4a' -or $plan -match 'Power saver') { L '[!] Power plan: Power Saver limits CPU speed in games - switch to Balanced or High performance.' }
elseif ($plan -match '\(([^)]+)\)') { L ('[ok] Power plan: ' + $Matches[1]) }
$sticks = @(Get-CimInstance Win32_PhysicalMemory)
if ($sticks.Count -gt 0) {
    $cfg = ($sticks | ForEach-Object { [int]$_.ConfiguredClockSpeed } | Measure-Object -Minimum).Minimum
    $type = [int]$sticks[0].SMBIOSMemoryType
    $gb = [math]::Round(($sticks | Measure-Object Capacity -Sum).Sum / 1GB)
    $ddr5 = ($type -eq 34)
    if (($ddr5 -and $cfg -le 4800) -or (-not $ddr5 -and $cfg -le 2666)) {
        L ('[!] Memory: ' + $gb + ' GB at ' + $cfg + ' MT/s (safe default). If your RAM is rated faster, enable ' + $(if ($ddr5) { 'EXPO' } else { 'XMP/DOCP' }) + ' in the BIOS - see the BIOS Advisor page.')
    } else { L ('[ok] Memory: ' + $gb + ' GB at ' + $cfg + ' MT/s.') }
}
$gm = (Get-ItemProperty 'HKCU:\Software\Microsoft\GameBar' -Name AutoGameModeEnabled -ErrorAction SilentlyContinue).AutoGameModeEnabled
if ("$gm" -eq '0') { L '[!] Game Mode is OFF - turn it on (Windows prioritises games and pauses updates while playing).' } else { L '[ok] Game Mode is on.' }
$ms = (Get-ItemProperty 'HKCU:\Control Panel\Mouse' -ErrorAction SilentlyContinue)
if ($ms -and ("$($ms.MouseSpeed)" -ne '0')) { L '[!] Mouse: pointer acceleration (Enhance pointer precision) is ON - raw mouse is more consistent for aiming.' } else { L '[ok] Mouse: raw input (acceleration off).' }
$hags = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\GraphicsDrivers' -Name HwSchMode -ErrorAction SilentlyContinue).HwSchMode
if ($hags -eq 2) { L '[ok] GPU hardware scheduling (HAGS): on.' }
elseif ($hags -eq 1) { L '[ ] GPU hardware scheduling (HAGS): off - optional; try it and keep what feels better.' }
else { L '[ ] GPU hardware scheduling (HAGS): not reported by this driver.' }
foreach ($dsk in (Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=3')) {
    $free = [math]::Round($dsk.FreeSpace / 1GB)
    if ($free -lt 15) { L ('[!] Disk ' + $dsk.DeviceID + ' has only ' + $free + ' GB free - games stutter when the system drive fills up.') }
}
$optNames = @('Ultimate Optimizer', 'Hone', 'Advanced SystemCare', 'Wise Game Booster', 'Razer Cortex', 'Driver Booster', 'WinOptimizer', 'Game Fire', 'PC Optimizer', 'Optimizer Pro')
$found = @()
foreach ($root in @('HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall', 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall')) {
    foreach ($k in (Get-ChildItem $root -ErrorAction SilentlyContinue)) {
        $dn = (Get-ItemProperty $k.PSPath -ErrorAction SilentlyContinue).DisplayName
        if ($dn) { foreach ($o in $optNames) { if ($dn -match [regex]::Escape($o) -and $found -notcontains $o) { $found += $o } } }
    }
}
if ($found.Count -gt 0) { L ('[!] Other optimiser suites installed: ' + ($found -join ', ') + ' - they fight each other and ONYX. Pick one.') } else { L '[ok] No conflicting optimiser suites installed.' }
$dg = Get-CimInstance -Namespace root\Microsoft\Windows\DeviceGuard -ClassName Win32_DeviceGuard -ErrorAction SilentlyContinue
if ($dg -and @($dg.SecurityServicesRunning) -contains 2) { L '[ ] Memory integrity (VBS/HVCI) is ON - good for security, costs a few percent FPS. Your call (see Security Trade-offs).' }
$gpus = @(Get-CimInstance Win32_VideoController | Where-Object { $_.Name -and $_.Name -notmatch 'Basic Render|Microsoft Basic' })
if ($gpus.Count -ge 2) { L ('[ok] ' + $gpus.Count + ' GPUs detected - use the per-game dedicated-GPU cards so games never land on the weak one.') }
L 'Checkup done - items marked [!] are worth fixing. This report changed nothing.'
$global:onyxChk
'@
Add-Tweak 'tool-checkup' $T2 'Full PC checkup report' 'All' 'All' 'All' 'Safe' 'Ported from Aeox: one pass over the things that actually cost frames - monitor refresh rate vs its maximum, power plan, RAM speed (XMP/EXPO), Game Mode, raw mouse, HAGS, free disk space, conflicting optimiser suites and multi-GPU detection. Results go to the Log page. Read-only: changes nothing.' $ckApply ''

# --- GPU driver version check (Aeox "Driver") ---
$gdApply = @'
$nsmi = Get-Command nvidia-smi -ErrorAction SilentlyContinue
if ($nsmi) {
    $v = ((& nvidia-smi --query-gpu=driver_version --format=csv,noheader 2>$null) -join '').Trim()
    if ($v) { Write-Output ('NVIDIA driver installed: ' + $v); Start-Process 'https://www.nvidia.com/en-us/drivers/'; Write-Output 'Driver page opened - compare and update if newer.'; return }
}
$amd = (Get-ItemProperty 'HKLM:\SOFTWARE\AMD\CN' -ErrorAction SilentlyContinue).DriverVersion
if ($amd) { Write-Output ('AMD driver installed: ' + $amd); Start-Process 'https://www.amd.com/en/support'; Write-Output 'AMD support page opened - compare and update if newer.'; return }
$intel = (Get-ItemProperty 'HKLM:\SOFTWARE\Intel\IGCC' -ErrorAction SilentlyContinue).DriverVersion
if ($intel) { Write-Output ('Intel graphics driver installed: ' + $intel); Start-Process 'https://www.intel.com/content/www/us/en/download-center/home.html'; return }
Write-Output 'No NVIDIA/AMD/Intel driver version found in the usual places - check manually at your vendor site.'
'@
Add-Tweak 'tool-gpudriver' $T2 'Check GPU driver version' 'All' 'All' 'All' 'Safe' 'Ported from Aeox: reads your installed GPU driver version (NVIDIA via nvidia-smi, AMD/Intel from the driver registry key) and opens the vendor driver page so you can compare against the latest release.' $gdApply ''
