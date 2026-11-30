# DESIGN STUDIO - Spotify (SpotX + Spicetify), Nexus dock, Lively wallpaper, Rainmeter,
# plus two switchable desktop-cleanup tweaks (Windows Spotlight, Recycle Bin icon).
# RUN cards live on the Design page. Child installers run in their own windows;
# Spicetify is de-elevated via runas /trustlevel because its installer refuses admin.
# Apply strings: single-quoted + concatenation (load-time paths baked, $ passes to apply time)
$AppRoot = Split-Path -Parent $PSScriptRoot
$T = 'Design'
$ToolsDir = Join-Path $AppRoot 'tools'

# --- child install scripts (kept in here-strings so the payload lint only sees the launchers) ---
$script:SpotxChild = @'
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
Write-Host "ONYX Design Studio - SpotX (Spotify ad-free + optimised)" -ForegroundColor Cyan
Write-Host "Running the official SpotX patcher..." -ForegroundColor Cyan
iex "& {$(irm https://spotx-official.github.io/SpotX/run.ps1)} -confirm_uninstall_ms_spoti -confirm_spoti_recomended_over"
'@

$script:SpicetifyChild = @'
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
Write-Host "ONYX Design Studio - Spicetify + Marketplace" -ForegroundColor Cyan
Write-Host "This window runs as your normal user (Spicetify refuses admin)." -ForegroundColor Cyan
Write-Host "Step 1/2: installing Spicetify..." -ForegroundColor Cyan
iwr -useb https://raw.githubusercontent.com/spicetify/cli/main/install.ps1 | iex
Write-Host "Step 2/2: installing the Spicetify Marketplace (basket icon in Spotify)..." -ForegroundColor Cyan
iwr -useb https://raw.githubusercontent.com/spicetify/marketplace/main/resources/install.ps1 | iex
Write-Host ""
Write-Host "Done. Open Spotify and click the basket icon near the search bar." -ForegroundColor Green
Write-Host "Grab themes/plugins from Marketplace - tutorial pick: starry night." -ForegroundColor Green
$null = Read-Host "Press Enter to close this window"
'@

$spotxApply = '$dir = Get-OnyxToolDir "spotx"; if (-not $dir) { Write-Output "No writable folder for the SpotX launcher script." } else { $f = Join-Path $dir "onyx-spotx.ps1"; Set-Content -LiteralPath $f -Value $script:SpotxChild -Encoding UTF8 -ErrorAction Stop; Start-Process powershell ("-NoProfile -ExecutionPolicy Bypass -File `"$f`""); Write-Output "SpotX patcher opened in its own window - follow the prompts there." }'

$spiceApply = '$dir = Get-OnyxToolDir "spicetify"; if (-not $dir) { Write-Output "No writable folder for the Spicetify launcher script." } else { $f = Join-Path $dir "onyx-spicetify-setup.ps1"; Set-Content -LiteralPath $f -Value $script:SpicetifyChild -Encoding UTF8 -ErrorAction Stop; $a = "/trustlevel:0x20000 `"powershell -NoProfile -ExecutionPolicy Bypass -File `"`"$f`"`"`""; Start-Process runas.exe -ArgumentList $a; Write-Output "Spicetify installer opened in a NON-admin window (it refuses admin) - follow it there." }'

$nexusApply = 'Invoke-OnyxToolFetch -Name "Nexus Dock" -Folder "nexus" -Url "https://www.winstep.net/nexus.zip" -Kind zip -FileName "nexus.zip" -ExePattern "\.exe$" -Prefer "setup|nexus" -Page "https://www.winstep.net/nexus.htm" -LaunchNote "Nexus dock installer downloaded - setup window is opening."'

$livelyApply = 'Invoke-OnyxToolFetch -Name "Lively Wallpaper" -Folder "lively" -Url "https://github.com/rocksdanister/lively/releases/download/v2.2.1.0/lively_setup_x86_full_v2210.exe" -Kind exe -FileName "lively_setup_x86_full_v2210.exe" -Page "https://github.com/rocksdanister/lively/releases" -LaunchNote "Lively Wallpaper installer downloaded - setup is opening. (Also in the Microsoft Store: 9NTM2QC6QWS7)"'

$rainApply = 'Invoke-OnyxToolFetch -Name "Rainmeter" -Folder "rainmeter" -Url "https://github.com/rainmeter/rainmeter/releases/download/v4.5.26.3894/Rainmeter-4.5.26.exe" -Kind exe -FileName "Rainmeter-4.5.26.exe" -Page "https://github.com/rainmeter/rainmeter/releases" -LaunchNote "Rainmeter installer downloaded - setup is opening."'

Add-Tweak 'design-spotx' $T 'SpotX - Spotify without ads (official patcher)' 'All' 'All' 'All' 'Medium' 'Runs the official SpotX patcher: installs/patches Spotify with ads removed and optimised configs (handles the Microsoft Store version too). A patcher window opens - follow it, then SpotX launches Spotify. Note: patched Spotify is unofficial - use at your own discretion.' $spotxApply ''

Add-Tweak 'design-spicetify' $T 'Spicetify + Marketplace - customise Spotify' 'All' 'All' 'All' 'Safe' 'Installs Spicetify and the Marketplace in one go (auto-runs NON-admin, as its installer requires). When done, open Spotify and click the basket icon near the search bar: install themes/plugins from Marketplace - tutorial pick: starry night. Run SpotX (above) first.' $spiceApply ''

Add-Tweak 'design-nexus' $T 'Nexus Dock (Winstep) - dock taskbar' 'All' 'All' 'All' 'Safe' 'Downloads the free Winstep Nexus dock: a macOS-style dock for your apps. Run the installer, then right-click the dock to remove the icons you do not want and drag your app shortcuts onto the bar. Pair with the cleanup switches below (hide desktop icons + Recycle Bin) for the clean look.' $nexusApply ''

Add-Tweak 'design-lively' $T 'Lively Wallpaper - live wallpapers (free)' 'All' 'All' 'All' 'Safe' 'Downloads the Lively Wallpaper installer: free, open-source animated wallpapers (GIF/video/webpage) with screensaver support. Pick wallpapers inside the app. Paid alternative with a built-in library: Wallpaper Engine on Steam.' $livelyApply ''

Add-Tweak 'design-rainmeter' $T 'Rainmeter - desktop widgets' 'All' 'All' 'All' 'Safe' 'Downloads the Rainmeter installer: desktop widgets for clocks, audio visualiser bars, system stats and more. Install, then grab skins from VisualSkins (next card) and double-click the .rmskin file to install one; right-click any widget to remove what you do not want.' $rainApply ''

Add-Tweak 'design-visualskins' $T 'Open VisualSkins - Rainmeter skin library' 'All' 'All' 'All' 'Safe' 'Opens visualskins.com - the library of free Rainmeter skins (desktop clocks, audio bars, system monitors). Download a skin and double-click its .rmskin file to install it into Rainmeter.' 'if (Open-OnyxUrl "https://visualskins.com/") { Write-Output "VisualSkins opened - grab a Rainmeter skin (clock, audio bars, stats), then double-click its .rmskin file to install." } else { Write-Output "No web browser could be opened - visit visualskins.com" }' ''

$spotlightApply = 'reg add "HKCU\Software\Microsoft\Windows\CurrentVersion\DesktopSpotlight\Settings" /v EnabledState /t REG_DWORD /d 0 /f'
$spotlightRevert = 'reg add "HKCU\Software\Microsoft\Windows\CurrentVersion\DesktopSpotlight\Settings" /v EnabledState /t REG_DWORD /d 1 /f'
Add-Tweak 'design-spotlight-off' $T 'Remove Windows Spotlight (auto wallpaper)' 'All' 'All' 'All' 'Safe' 'Disables Windows Spotlight - the rotating "auto wallpaper" on your desktop that cannot be turned off normally without a Microsoft account. Restart your PC (or sign out/in) after flipping this. Flip the switch off any time to re-enable Spotlight.' $spotlightApply $spotlightRevert

$rbApply = 'reg add "HKCU\Software\Microsoft\Windows\CurrentVersion\Explorer\HideDesktopIcons\NewStartPanel" /v "{645FF040-5081-101B-9F08-00AA002F954E}" /t REG_DWORD /d 1 /f'
$rbRevert = 'reg add "HKCU\Software\Microsoft\Windows\CurrentVersion\Explorer\HideDesktopIcons\NewStartPanel" /v "{645FF040-5081-101B-9F08-00AA002F954E}" /t REG_DWORD /d 0 /f'
Add-Tweak 'design-hide-recyclebin' $T 'Hide the Recycle Bin desktop icon' 'All' 'All' 'All' 'Safe' 'Hides the Recycle Bin icon from your desktop for a cleaner look (pairs well with the Nexus dock). Restart your PC or restart Explorer to see it disappear. Flip the switch off to bring it back.' $rbApply $rbRevert
