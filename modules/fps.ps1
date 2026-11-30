# FPS EXTRAS - additional gameplay-performance tweaks (2026-10 security-wave additions).
# Discipline: Apply/Revert strings are SINGLE-quoted ($ passes to apply time);
# load-time paths are concatenated in.
$AppRoot2 = Split-Path -Parent $PSScriptRoot
$NpiPath = Join-Path $AppRoot2 'tools\npi\nvidiaProfileInspector.exe'
$PackDir2 = Join-Path $AppRoot2 'data'

# Write the GLOBAL NVIDIA driver profile nip (power management + Reflex-class low latency).
# Same two verified setting IDs the per-game nips use, applied to the global profile so
# EVERY game inherits them without touching per-game profiles.
$globNip = Join-Path $PackDir2 'global-latency.nip'
@'
<?xml version="1.0" encoding="utf-16"?>
<ArrayOfProfile><Profile><ProfileName>_GLOBAL_DRIVER_PROFILE (Base Profile)</ProfileName><Executeables /><Settings><ProfileSetting><SettingNameInfo>Power management mode</SettingNameInfo><SettingID>274197361</SettingID><SettingValue>1</SettingValue><ValueType>Dword</ValueType></ProfileSetting><ProfileSetting><SettingNameInfo>FRL Low Latency</SettingNameInfo><SettingID>277041152</SettingID><SettingValue>2</SettingValue><ValueType>Dword</ValueType></ProfileSetting></Settings></Profile></ArrayOfProfile>
'@ | ForEach-Object { try { Set-Content -LiteralPath $globNip -Value $_ -Encoding Unicode -ErrorAction Stop } catch { } }

# paths go in as single-quoted literals (folder names with $ or [ ] stay intact); the path with spaces is ONE quoted argument; never waits forever
$npiLit = "'" + $NpiPath.Replace("'", "''") + "'"
$globLit = "'" + $globNip.Replace("'", "''") + "'"
$argLit = "'" + ('-silentImport "' + $globNip + '"').Replace("'", "''") + "'"
$globNipApply = 'if (-not (Test-Path -LiteralPath ' + $npiLit + ')) { Write-Output "nvidiaProfileInspector.exe missing in tools\npi" } elseif (-not (Test-Path -LiteralPath ' + $globLit + ')) { Write-Output "Profile file missing - restart ONYX so it can be written again." } else { $p = Start-Process -FilePath ' + $npiLit + ' -ArgumentList ' + $argLit + ' -PassThru; if ($p -and -not $p.WaitForExit(60000)) { Write-Output "NVIDIA Profile Inspector did not finish within 60 s - check for a window it opened." } else { Write-Output "NVIDIA GLOBAL profile imported: Power management = Prefer maximum performance, Low Latency = Ultra. Applies to every game." } }'
Add-Tweak 'fps-nv-global' 'GPU (vendor)' 'NVIDIA: global profile - max performance + Low Latency Ultra' 'All' 'NVIDIA' 'All' 'Safe' 'Imports two driver-wide settings into the NVIDIA GLOBAL profile (every game inherits them): Power management = Prefer maximum performance (stops the driver downclocking between scenes) and Low Latency Mode = Ultra (frames are held in the queue until the last moment - lower input lag, especially at high FPS). Uses the bundled Profile Inspector. Verify in NVCP afterwards.' $globNipApply ''
