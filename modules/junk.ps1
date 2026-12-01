# ONYX module: junk (Deep Cleanup targets). Returns the target list used by the Deep Cleanup,
# Privacy and Maintenance views; loaded by Optimiser.ps1 into $script:Junk.
# JUNK CLEANER v4 - grouped sections; MangoDisk-parity coverage (system, browsers, apps,
# developer caches, AI/model caches, downloads leftovers, privacy traces, maintenance, extreme).
#
# Safety rules (other people's machines):
#  - every base folder (LOCALAPPDATA, APPDATA, USERPROFILE, ProgramData, SystemRoot) is validated:
#    an empty, relative, drive-root or too-shallow value falls back to the shell known-folder API,
#    and if that is bad too the base is dropped - every target built on it is skipped instead of
#    turning into '\Temp' (current drive) or 'C:\\Temp';
#  - New-Junk keeps only absolute, non-root target paths; Clean refuses OS / profile folders;
#  - deletes never follow junctions or symlinks (links are removed as links);
#  - specials that close an app run BEFORE its cache is deleted (otherwise the files are locked).
function Get-JunkBase([string]$envVal, [string]$known, [int]$minDepth) {
    $cands = @($envVal)
    if ($known) { try { $cands += [Environment]::GetFolderPath($known) } catch { } }
    foreach ($c in $cands) {
        if (-not $c) { continue }
        $v = ([string]$c).Trim().TrimEnd('\')
        if ($v -notmatch '^[A-Za-z]:\\[^\\]') { continue }
        if ($v.IndexOfAny([char[]]'*?<>|"') -ge 0) { continue }
        if (@($v.Substring(3).Split('\') | Where-Object { $_ }).Count -lt $minDepth) { continue }
        # targets are resolved with Get-Item -Path (wildcards on purpose): escape [ ] in real folder names
        return ($v -replace '([\[\]])', '`$1')
    }
    return $null
}
$JunkRemover = {
    param([string]$path)
    # junction-safe delete of one entry: links are removed as links (never followed), read-only cleared
    try { $it = Get-Item -LiteralPath $path -Force -ErrorAction Stop } catch { return }
    if (-not $it.PSIsContainer) { try { Remove-Item -LiteralPath $it.FullName -Force -ErrorAction Stop } catch { }; return }
    if (([int]$it.Attributes -band 0x400) -ne 0) { try { [IO.Directory]::Delete($it.FullName, $false) } catch { }; return }
    $order = New-Object System.Collections.ArrayList
    $stack = New-Object System.Collections.Stack
    $stack.Push($it.FullName)
    while ($stack.Count -gt 0) {
        $d = $stack.Pop()
        [void]$order.Add($d)
        $cur = New-Object System.IO.DirectoryInfo $d
        try { foreach ($f in $cur.GetFiles()) { try { if (([int]$f.Attributes -band 1) -ne 0) { $f.Attributes = 'Normal' }; $f.Delete() } catch { } } } catch { }
        try {
            foreach ($sd in $cur.GetDirectories()) {
                try { if (([int]$sd.Attributes -band 0x400) -ne 0) { [IO.Directory]::Delete($sd.FullName, $false) } else { $stack.Push($sd.FullName) } } catch { }
            }
        } catch { }
    }
    for ($i = $order.Count - 1; $i -ge 0; $i--) { try { [IO.Directory]::Delete($order[$i], $false) } catch { } }
}
function New-Junk([string]$Group,[string]$Name,[string]$Desc,[string]$Risk,[bool]$Default,$Paths,$Special,$Scan) {
    $safePaths = @()
    foreach ($p in @($Paths)) {
        $s = [string]$p
        # absolute, below a drive root, no doubled separators from an empty/rooted base
        if ($s -match '^[A-Za-z]:\\[^\\]' -and $s -notmatch '\\\\') { $safePaths += $s }
    }
    [pscustomobject]@{
        Group=$Group; Name=$Name; Desc=$Desc; Risk=$Risk; Default=$Default; Paths=$safePaths; Special=$Special; Scan=$Scan
        Bytes=0; SizeText='not scanned'; Checked=$false; Remover=$JunkRemover; HadPaths=(@($Paths | Where-Object { $_ }).Count -gt 0)
        # Measure must stay self-contained: it is also serialized and run in a background runspace.
        Measure = {
            param($j)
            $total = [int64]0
            foreach ($p in @($j.Paths)) {
                if (-not $p) { continue }
                foreach ($it in @(Get-Item -Path $p -Force -ErrorAction SilentlyContinue)) {
                    if ($null -eq $it) { continue }
                    if ($it.PSIsContainer) {
                        $stack = New-Object System.Collections.Stack
                        $stack.Push($it.FullName)
                        while ($stack.Count -gt 0) {
                            $d = $stack.Pop()
                            try { $di = New-Object System.IO.DirectoryInfo $d } catch { continue }
                            try { foreach ($f in $di.EnumerateFiles()) { try { $total += $f.Length } catch { } } } catch { }
                            try { foreach ($sd in $di.EnumerateDirectories()) { try { if (([int]$sd.Attributes -band 0x400) -eq 0) { $stack.Push($sd.FullName) } } catch { } } } catch { }
                        }
                    } else {
                        try { $total += [int64]$it.Length } catch { }
                    }
                }
            }
            if ($j.Scan) {
                $sc = & $j.Scan $true
                if ($sc) { $total += [int64]$sc }
            }
            $j.Bytes = $total
            if ($total -gt 0) {
                $j.SizeText = if ($total -gt 1MB) { "{0:N1} MB" -f ($total/1MB) } elseif ($total -gt 1KB) { "{0:N1} KB" -f ($total/1KB) } else { "$total B" }
            } elseif ($j.Special -and -not $j.Scan -and @($j.Paths).Count -eq 0 -and -not $j.HadPaths) {
                $j.SizeText = 'action'
            } else {
                $j.SizeText = '0 B'
            }
        }
        Clean = {
            param($j)
            $paths = @($j.Paths)
            if ($j.HadPaths -and $paths.Count -eq 0) { Write-Output 'skipped: its folders are not available on this PC (profile/system folder unresolved)'; return }
            # app-closing specials first: a running browser/launcher keeps its cache files locked
            if ($j.Special -and $paths.Count -gt 0) { try { & $j.Special } catch { Write-Output ('note: ' + $_.Exception.Message) } }
            $crit = @{}
            foreach ($v in @($env:SystemRoot, ($env:SystemRoot + '\System32'), $env:ProgramFiles, ${env:ProgramFiles(x86)}, $env:ProgramData, $env:USERPROFILE, $env:LOCALAPPDATA, $env:APPDATA, $env:PUBLIC)) { if ($v -and $v.Length -gt 3) { $crit[$v.TrimEnd('\').ToLowerInvariant()] = 1 } }
            foreach ($sf in @('Windows', 'System', 'ProgramFiles', 'ProgramFilesX86', 'CommonApplicationData', 'UserProfile', 'LocalApplicationData', 'ApplicationData', 'MyDocuments', 'Desktop')) { try { $v = [Environment]::GetFolderPath($sf); if ($v) { $crit[$v.TrimEnd('\').ToLowerInvariant()] = 1 } } catch { } }
            try { if ($env:USERPROFILE) { $crit[[IO.Path]::GetDirectoryName($env:USERPROFILE.TrimEnd('\')).ToLowerInvariant()] = 1 } } catch { }
            foreach ($p in $paths) {
                if (-not $p) { continue }
                foreach ($it in @(Get-Item -Path $p -Force -ErrorAction SilentlyContinue)) {
                    if ($null -eq $it) { continue }
                    $full = ([string]$it.FullName).TrimEnd('\')
                    if ($full -notmatch '^[A-Za-z]:\\[^\\]' -or $crit.ContainsKey($full.ToLowerInvariant())) { Write-Output ('skipped unsafe target: ' + $full); continue }
                    if ($it.PSIsContainer) {
                        foreach ($ch in @(Get-ChildItem -LiteralPath $it.FullName -Force -ErrorAction SilentlyContinue)) {
                            if ($j.Remover) { & $j.Remover $ch.FullName } else { Remove-Item -LiteralPath $ch.FullName -Recurse -Force -ErrorAction SilentlyContinue }
                        }
                    } else {
                        Remove-Item -LiteralPath $it.FullName -Force -ErrorAction SilentlyContinue
                    }
                }
            }
            if ($j.Scan) { & $j.Scan $false }
            if ($j.Special -and $paths.Count -eq 0) { & $j.Special }
        }
    }
}
$PD = Get-JunkBase $env:ProgramData 'CommonApplicationData' 1
$LA = Get-JunkBase $env:LOCALAPPDATA 'LocalApplicationData' 2
$RA = Get-JunkBase $env:APPDATA 'ApplicationData' 2
$SR = Get-JunkBase $env:SystemRoot 'Windows' 1
$HOM = Get-JunkBase $env:USERPROFILE 'UserProfile' 1
$SD = $null
if ($env:SystemDrive -match '^[A-Za-z]:$') { $SD = $env:SystemDrive } elseif ($SR) { $SD = $SR.Substring(0, 2) }
$PF86 = Get-JunkBase ${env:ProgramFiles(x86)} 'ProgramFilesX86' 1
if (-not $PF86) { $PF86 = Get-JunkBase $env:ProgramFiles 'ProgramFiles' 1 }
# Steam may live anywhere (other drive, custom folder): ask Steam itself, fall back to the default
$STEAM = $null
try {
    $sp = [string](Get-ItemProperty -LiteralPath 'HKCU:\Software\Valve\Steam' -Name SteamPath -ErrorAction Stop).SteamPath
    if ($sp) { $STEAM = Get-JunkBase ($sp.Replace('/', '\')) $null 1 }
} catch { }
if (-not $STEAM -and $PF86) { $STEAM = $PF86 + '\Steam' }
$G1 = 'System'; $G2 = 'Browsers, Apps and Launchers'; $G3 = 'Developer and Build'; $G4 = 'AI and Model Caches'
$G5 = 'Downloads and Leftovers'; $G6 = 'Privacy Traces'; $G7 = 'GPU and Game Files'; $G8 = 'System Maintenance'; $G9 = 'Extreme (read first)'

# special scan blocks for the Downloads group (run in the main scope: no load-time variables)
$dlPartialScan = {
    param($listOnly)
    $cut = (Get-Date).AddDays(-7)
    $dl = $null
    try {
        $v = (Get-ItemProperty -LiteralPath 'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\User Shell Folders' -Name '{374DE290-123F-4565-9164-39C4925E467B}' -ErrorAction Stop).'{374DE290-123F-4565-9164-39C4925E467B}'
        if ($v) { $dl = [Environment]::ExpandEnvironmentVariables([string]$v) }
    } catch { }
    if (-not $dl -and $env:USERPROFILE) { $dl = Join-Path $env:USERPROFILE 'Downloads' }
    if (-not $dl -or $dl -notmatch '^[A-Za-z]:\\[^\\]' -or -not (Test-Path -LiteralPath $dl)) { if (-not $listOnly) { Write-Output 'Downloads folder not found - skipped' }; return [int64]0 }
    # cloud-only placeholders (OneDrive) are skipped: they take no local space and deleting them deletes the cloud copy
    $files = @(Get-ChildItem -LiteralPath $dl -Recurse -Depth 3 -File -Force -ErrorAction SilentlyContinue | Where-Object { @('.crdownload','.download','.partial','.part') -contains $_.Extension.ToLower() -and $_.LastWriteTime -lt $cut -and (([int]$_.Attributes -band 0x441000) -eq 0) })
    $b = ($files | Measure-Object Length -Sum).Sum; if (-not $b) { $b = 0 }
    if (-not $listOnly) {
        foreach ($f in $files) { Remove-Item -LiteralPath $f.FullName -Force -ErrorAction SilentlyContinue }
        Write-Output ("deleted {0} stale partial download(s)" -f $files.Count)
    }
    return [int64]$b
}
$dlInstallerScan = {
    param($listOnly)
    $cut = (Get-Date).AddDays(-30)
    $ex = @('.exe','.msi','.iso','.zip','.7z')
    $dl = $null
    try {
        $v = (Get-ItemProperty -LiteralPath 'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\User Shell Folders' -Name '{374DE290-123F-4565-9164-39C4925E467B}' -ErrorAction Stop).'{374DE290-123F-4565-9164-39C4925E467B}'
        if ($v) { $dl = [Environment]::ExpandEnvironmentVariables([string]$v) }
    } catch { }
    if (-not $dl -and $env:USERPROFILE) { $dl = Join-Path $env:USERPROFILE 'Downloads' }
    if (-not $dl -or $dl -notmatch '^[A-Za-z]:\\[^\\]' -or -not (Test-Path -LiteralPath $dl)) { if (-not $listOnly) { Write-Output 'Downloads folder not found - skipped' }; return [int64]0 }
    $files = @(Get-ChildItem -LiteralPath $dl -Depth 2 -File -Force -ErrorAction SilentlyContinue | Where-Object { $ex -contains $_.Extension.ToLower() -and $_.LastWriteTime -lt $cut -and (([int]$_.Attributes -band 0x441000) -eq 0) })
    $b = ($files | Measure-Object Length -Sum).Sum; if (-not $b) { $b = 0 }
    if (-not $listOnly) {
        foreach ($f in $files) { Remove-Item -LiteralPath $f.FullName -Force -ErrorAction SilentlyContinue }
        Write-Output ("deleted {0} old installer(s) from Downloads" -f $files.Count)
    }
    return [int64]$b
}

@(
# ---------- SYSTEM ----------
New-Junk $G1 'User temporary files' '%TEMP% contents. Always safe.' 'Safe' $true @("$LA\Temp") $null
New-Junk $G1 'Windows temporary files' 'C:\Windows\Temp contents. Needs admin.' 'Safe' $true @("$SR\Temp") $null
New-Junk $G1 'Windows Update download cache' 'Old update payloads in SoftwareDistribution\Download.' 'Safe' $true @("$SR\SoftwareDistribution\Download") $null
New-Junk $G1 'Delivery Optimization cache' 'P2P update share cache.' 'Safe' $true @("$SR\SoftwareDistribution\DeliveryOptimization") { if (Get-Command Delete-DeliveryOptimizationCache -CommandType Cmdlet -ErrorAction SilentlyContinue) { Delete-DeliveryOptimizationCache -Force -ErrorAction SilentlyContinue } }
New-Junk $G1 'Thumbnail and icon caches' 'Explorer thumbcache/db. Rebuilt automatically.' 'Safe' $true @("$LA\Microsoft\Windows\Explorer") $null
New-Junk $G1 'Windows log files' 'CBS/DISM/setup/waas logs.' 'Safe' $false @("$SR\Logs") $null
New-Junk $G1 'Crash dumps (app minidumps)' 'LocalCrashDumps per-app minidumps.' 'Safe' $true @("$LA\CrashDumps") $null
New-Junk $G1 'BSOD memory dumps + live kernel reports' 'Minidump, MEMORY.DMP, LiveKernelReports. Keep if you need to analyze a crash.' 'Safe' $true @("$SR\Minidump","$SR\MEMORY.DMP","$SR\LiveKernelReports") $null
New-Junk $G1 'Windows Error Reporting queue' 'Pending and uploaded WER reports (user + machine).' 'Safe' $true @("$LA\Microsoft\Windows\WER","$PD\Microsoft\Windows\WER") $null
New-Junk $G1 'Temporary internet files (INetCache)' 'Legacy IE/WinInet cache.' 'Safe' $true @("$LA\Microsoft\Windows\INetCache") $null
New-Junk $G1 'DNS cache flush' 'No bytes - flushes the resolver cache.' 'Safe' $false @() { if (Get-Command Clear-DnsClientCache -ErrorAction SilentlyContinue) { Clear-DnsClientCache -ErrorAction SilentlyContinue } else { ipconfig /flushdns | Out-Null }; Write-Output 'DNS cache flushed' }
New-Junk $G1 'Font cache database' 'FNTCACHE.DAT - rebuilt automatically.' 'Safe' $false @("$SR\System32\FNTCACHE.DAT") $null
New-Junk $G1 'Windows Defender scan history' 'Defender scan cache/history. Do not run while a scan is active.' 'Medium' $false @("$PD\Microsoft\Windows Defender\Scans\History") $null
New-Junk $G1 'Prefetch traces' 'Slower first launches until rebuilt. Skip if SysMain/prefetch is active.' 'Medium' $false @("$SR\Prefetch") $null
New-Junk $G1 'Office document cache' 'Microsoft Office upload/Document cache leftovers.' 'Safe' $true @("$RA\Microsoft\Office\16.0\OfficeFileCache") $null
New-Junk $G1 'Windows Media Player cache' 'WMP media caching data.' 'Safe' $false @("$LA\Microsoft\Media Player\Art_DataGRDN","$RA\Microsoft\Media Player") $null

New-Junk $G1 'Setup and upgrade logs (Panther)' 'Windows setup/upgrade log folders. Safe once an upgrade is finished.' 'Medium' $false @("$SR\Panther") $null
New-Junk $G1 'Legacy LogFiles (service/web logs)' 'System32\LogFiles: IIS, firewall, Winlogon and service logs.' 'Safe' $false @("$SR\System32\LogFiles") $null

# ---------- BROWSERS, APPS AND LAUNCHERS ----------
New-Junk $G2 'Chrome / Edge / Brave caches' 'Closes running browsers, clears Cache/Code Cache/GPUCache (NOT passwords/history).' 'Medium' $false @("$LA\Google\Chrome\User Data\Default\Cache","$LA\Google\Chrome\User Data\Default\Code Cache","$LA\Google\Chrome\User Data\Default\GPUCache","$LA\Microsoft\Edge\User Data\Default\Cache","$LA\Microsoft\Edge\User Data\Default\Code Cache","$LA\Microsoft\Edge\User Data\Default\GPUCache","$LA\BraveSoftware\Brave-Browser\User Data\Default\Cache","$LA\BraveSoftware\Brave-Browser\User Data\Default\Code Cache") { Get-Process chrome,msedge,brave -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue }
New-Junk $G2 'Firefox caches' 'Per-profile cache2 / startupCache. Rebuilt on browsing.' 'Safe' $false @("$LA\Mozilla\Firefox\Profiles\*\cache2","$LA\Mozilla\Firefox\Profiles\*\startupCache") $null
New-Junk $G2 'Opera + Vivaldi caches' 'Chromium caches for Opera and Vivaldi.' 'Safe' $false @("$RA\Opera Software\Opera Stable\Cache","$RA\Opera Software\Opera Stable\Code Cache","$RA\Opera Software\Opera Stable\GPUCache","$LA\Vivaldi\User Data\Default\Cache","$LA\Vivaldi\User Data\Default\Code Cache","$LA\Vivaldi\User Data\Default\GPUCache") { Get-Process opera,vivaldi -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue }
New-Junk $G2 'Browser crash reports (Crashpad)' 'Chromium Crashpad pending dumps.' 'Safe' $true @("$LA\Google\Chrome\User Data\Crashpad\reports","$LA\Microsoft\Edge\User Data\Crashpad\reports","$LA\BraveSoftware\Brave-Browser\User Data\Crashpad\reports") $null
New-Junk $G2 'Service Worker caches (Chromium)' 'PWA/offline caches for web apps installed from Chrome/Edge.' 'Medium' $false @("$LA\Google\Chrome\User Data\Default\Service Worker\CacheStorage","$LA\Microsoft\Edge\User Data\Default\Service Worker\CacheStorage") { Get-Process chrome,msedge -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue }
New-Junk $G2 'Discord cache' 'Cache/Code Cache/GPUCache (not settings or login).' 'Safe' $false @("$RA\discord\Cache","$RA\discord\Code Cache","$RA\discord\GPUCache") { Get-Process Discord -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue }
New-Junk $G2 'Spotify cache' 'Streaming cache. Songs re-download when played.' 'Medium' $false @("$LA\Packages\SpotifyAB.SpotifyMusic_zpdnekdrzrea0\LocalCache\Spotify\Storage","$RA\Spotify\Storage") { Get-Process Spotify -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue }
New-Junk $G2 'Microsoft Teams cache' 'Classic + new Teams cache (not login).' 'Safe' $false @("$RA\Microsoft\Teams\Cache","$RA\Microsoft\Teams\GPUCache","$LA\Packages\MSTeams_8wekyb3d8bbwe\LocalCache") { Get-Process Teams,ms-teams -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue }
New-Junk $G2 'Slack cache' 'Slack renderer caches (not login).' 'Safe' $false @("$RA\Slack\Cache","$RA\Slack\Code Cache","$RA\Slack\GPUCache","$RA\Slack\Service Worker\CacheStorage") { Get-Process slack -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue }
New-Junk $G2 'Zoom cache and logs' 'Zoom data cache and logs. Settings untouched.' 'Medium' $false @("$RA\Zoom\data","$RA\Zoom\logs") { Get-Process Zoom -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue }
New-Junk $G2 'Telegram temp cache' 'Telegram tdata user cache (login/session kept).' 'Medium' $false @("$RA\Telegram Desktop\tdata\user_data\cache") $null
New-Junk $G2 'OBS Studio logs' 'OBS text logs.' 'Safe' $false @("$RA\obs-studio\logs") $null
New-Junk $G2 'Epic Games Launcher webcache + logs' 'Launcher UI cache and logs. Launcher recreates them.' 'Safe' $false @("$LA\Epic Games Launcher\Saved\webcache","$LA\Epic Games Launcher\Saved\Logs") { Get-Process EpicGamesLauncher,EpicWebHelper -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue }
New-Junk $G2 'Steam HTML cache + logs + dumps' 'Steam UI cache, logs, dumps. Not game data.' 'Medium' $false @("$LA\Steam\htmlcache","$STEAM\logs","$STEAM\dumps") { Get-Process steam -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue }
New-Junk $G2 'Riot client logs' 'Riot Client log files.' 'Safe' $false @("$PD\Riot Games\Riot Client\Logs") $null
New-Junk $G2 'Battle.net cache' 'Blizzard launcher cache.' 'Safe' $false @("$PD\Battle.net\Cache","$RA\Blizzard Entertainment\Blizzard Browser\Cache") { Get-Process Battle.net -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue }
New-Junk $G2 'GOG Galaxy webcache' 'GOG Galaxy launcher cache.' 'Safe' $false @("$LA\GOG.com\Galaxy\webcache") { Get-Process GalaxyClient -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue }
New-Junk $G2 'Ubisoft launcher cache' 'Ubisoft Connect cache.' 'Safe' $false @("$LA\Ubisoft Game Launcher\cache") { Get-Process upc,UbisoftConnect -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue }

New-Junk $G2 'Steam shader cache + logs' 'Per-title shader cache and Steam client logs. Games rebuild shaders on next launch.' 'Medium' $false @("$STEAM\steamapps\shadercache","$LA\Steam\logs") { Get-Process steam -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue }
New-Junk $G2 'Discord logs' 'Discord text logs. Recreated on launch.' 'Safe' $false @("$RA\discord\logs") $null
New-Junk $G2 'Slack logs' 'Slack text logs.' 'Safe' $false @("$RA\Slack\logs") $null
New-Junk $G2 'Adobe media cache' 'Adobe Common Media Cache + Media Cache Files. Rebuilds on next media open.' 'Safe' $false @("$RA\Adobe\Common\Media Cache","$RA\Adobe\Common\Media Cache Files") { Get-Process Adobe* -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue }
New-Junk $G2 'Notion cache' 'Notion renderer caches (notes live in your workspace, not the cache).' 'Safe' $false @("$RA\Notion\Cache","$RA\Notion\Code Cache","$RA\Notion\GPUCache") { Get-Process Notion -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue }
New-Junk $G2 'Postman cache' 'Postman renderer caches.' 'Safe' $false @("$RA\Postman\Cache","$RA\Postman\Code Cache","$RA\Postman\GPUCache") { Get-Process Postman -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue }
New-Junk $G2 'WhatsApp cache' 'WhatsApp Desktop media/thumbnail cache. Chats stay synced on the phone/cloud.' 'Medium' $false @("$RA\WhatsApp\Cache","$LA\Packages\5319275A.WhatsAppDesktop_cv1g1gvanyjgm\LocalCache\Roaming\WhatsApp\Cache") $null
New-Junk $G2 'WPS Office caches' 'WPS/Kingsoft renderer caches.' 'Safe' $false @("$RA\Kingsoft\office6\cache") $null

# ---------- DEVELOPER AND BUILD ----------
New-Junk $G3 'npm cache' 'Downloaded package data (npm-cache / npm\cache). npm re-fetches what it needs.' 'Medium' $false @("$LA\npm-cache","$LA\npm\cache") $null
New-Junk $G3 'pnpm store' 'Content-addressable package store. Re-populates on install.' 'Medium' $false @("$LA\pnpm\store") $null
New-Junk $G3 'Yarn cache' 'Yarn download cache. Re-downloads on next install.' 'Medium' $false @("$LA\Yarn\Cache","$RA\Yarn\Cache") $null
New-Junk $G3 'pip cache' 'Python wheel/http cache. Safe to clear.' 'Safe' $false @("$LA\pip\Cache") $null
New-Junk $G3 'uv cache' 'uv package cache (cache clean is a supported operation).' 'Safe' $false @("$LA\uv\cache") $null
New-Junk $G3 'Gradle caches' 'Gradle caches/daemon/workers. Next build re-downloads.' 'Medium' $false @("$HOM\.gradle\caches","$HOM\.gradle\daemon","$HOM\.gradle\workers","$HOM\.gradle\notifications") $null
New-Junk $G3 'Maven local repository' 'Downloaded artifacts (.m2\repository). Locally installed jars may need rebuilding.' 'Medium' $false @("$HOM\.m2\repository") $null
New-Junk $G3 'NuGet caches' 'Global packages + HTTP + plugins caches. Restored on next build.' 'Medium' $false @("$HOM\.nuget\packages","$LA\NuGet\v3-cache","$LA\NuGet\plugins-cache","$LA\NuGet\Scratch") $null
New-Junk $G3 'Cargo + rustup caches' 'Cargo registry/git caches and rustup partial downloads. Toolchains untouched.' 'Medium' $false @("$HOM\.cargo\registry\cache","$HOM\.cargo\registry\src","$HOM\.cargo\git","$HOM\.rustup\downloads") $null
New-Junk $G3 'Go build cache' 'go-build outputs. Regenerated on next build.' 'Safe' $false @("$LA\go-build") $null
New-Junk $G3 'Go module download cache' 'Module zips/checksums under go\pkg\mod\cache\download.' 'Medium' $false @("$HOM\go\pkg\mod\cache\download") $null
New-Junk $G3 'JetBrains IDE caches' 'Per-product "caches" folders (settings/plugins kept).' 'Medium' $false @("$LA\JetBrains\*\caches") $null
New-Junk $G3 'VS Code caches and logs' 'Editor render caches, CachedData and logs.' 'Safe' $false @("$RA\Code\Cache","$RA\Code\CachedData","$RA\Code\Code Cache","$RA\Code\GPUCache","$RA\Code\logs") $null
New-Junk $G3 'Android SDK cache' 'adb/emulator caches.' 'Medium' $false @("$HOM\.android\cache") $null
New-Junk $G3 'Docker build cache' 'Runs "docker builder prune -f" (dangling layers only; images/volumes kept).' 'Medium' $false @() { if (Get-Command docker -ErrorAction SilentlyContinue) { docker builder prune -f | Out-Null; Write-Output 'docker builder cache pruned' } else { Write-Output 'docker not installed' } }

New-Junk $G3 'Bun cache' 'Bun package cache (.bun\install\cache). Re-downloads on install.' 'Safe' $false @("$HOM\.bun\install\cache") $null
New-Junk $G3 'Deno cache' 'Deno module cache. Re-fetches on use.' 'Medium' $false @("$LA\deno","$HOM\.cache\deno") $null
New-Junk $G3 'npx cache' 'npx package cache under npm-cache\_npx.' 'Safe' $false @("$LA\npm-cache\_npx","$RA\npm-cache\_npx") $null
New-Junk $G3 'Conda package cache' 'Conda pkgs tarballs/extracted pkgs. Environments keep working.' 'Medium' $false @("$HOM\anaconda3\pkgs","$HOM\miniconda3\pkgs","$HOM\.conda\pkgs") $null
New-Junk $G3 'Poetry cache' 'Poetry wheel/http caches.' 'Safe' $false @("$LA\pypoetry\Cache","$HOM\.cache\pypoetry") $null
New-Junk $G3 'VS Code extension VSIX cache' 'Downloaded extension packages kept for reinstall. Extensions stay installed.' 'Safe' $false @("$RA\Code\CachedExtensionVSIXs") $null
New-Junk $G3 'Visual Studio component cache' 'VS ComponentModelCache folders. Rebuilt on next IDE start.' 'Medium' $false @("$LA\Microsoft\VisualStudio\*\ComponentModelCache") $null
New-Junk $G3 'Composer cache' 'PHP Composer download cache.' 'Safe' $false @("$LA\Composer\cache") $null
New-Junk $G3 'JetBrains IDE logs' 'JetBrains log folders (caches handled separately).' 'Safe' $false @("$LA\JetBrains\*\log") $null
New-Junk $G3 'Playwright browser downloads' 'Downloaded CI browsers for Playwright. Re-download with playwright install.' 'Medium' $false @("$LA\ms-playwright") $null

# ---------- AI AND MODEL CACHES ----------
New-Junk $G4 'Hugging Face transfer cache (xet)' 'Chunk/shard transfer cache. Models (hub) kept.' 'Medium' $false @("$HOM\.cache\huggingface\xet") $null
New-Junk $G4 'Hugging Face model cache (hub)' 'Downloaded models. Big re-download if you still use them - review size first.' 'Medium' $false @("$HOM\.cache\huggingface\hub") $null
New-Junk $G4 'PyTorch hub cache' 'torch.hub downloads. Re-downloaded on next use.' 'Medium' $false @("$HOM\.cache\torch\hub") $null
New-Junk $G4 'Ollama models' 'Downloaded LLM weights - deleting means re-downloading GBs. Only if unused.' 'Risky' $false @("$HOM\.ollama\models") $null

New-Junk $G4 'Claude desktop caches' 'Claude Desktop renderer caches + logs. Chats are server-side.' 'Safe' $false @("$RA\Claude\Cache","$RA\Claude\Code Cache","$RA\Claude\GPUCache","$RA\Claude\logs") { Get-Process Claude -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue }
New-Junk $G4 'ChatGPT desktop cache' 'ChatGPT Desktop renderer caches.' 'Safe' $false @("$RA\ChatGPT\Cache","$RA\ChatGPT\Code Cache","$RA\ChatGPT\GPUCache") { Get-Process ChatGPT -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue }
New-Junk $G4 'LM Studio caches' 'LM Studio renderer/HTTP caches. Downloaded models are NOT touched.' 'Medium' $false @("$RA\LM Studio\Cache","$RA\LM Studio\GPUCache","$RA\LM Studio\logs") $null

# ---------- DOWNLOADS AND LEFTOVERS ----------
New-Junk $G5 'Stale partial downloads' 'Interrupted browser downloads (*.crdownload/.part) older than 7 days in Downloads.' 'Medium' $false @() $null $dlPartialScan
New-Junk $G5 'Old installers in Downloads' 'EXE/MSI/ISO/ZIP older than 30 days in Downloads. PERMANENT delete - review the size first.' 'Risky' $false @() $null $dlInstallerScan

# ---------- PRIVACY TRACES ----------
New-Junk $G6 'Recent files and jump lists' 'Explorer Recent folder + automatic/custom jump lists. Clears "recently used" tracking.' 'Medium' $false @("$RA\Microsoft\Windows\Recent") $null
New-Junk $G6 'Run dialog history' 'Clears the Win+R history (RunMRU).' 'Safe' $false @() { Remove-Item 'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\RunMRU' -Recurse -Force -ErrorAction SilentlyContinue; Write-Output 'RunMRU cleared' }
New-Junk $G6 'UserAssist activity tracking' 'Clears Windows per-app usage tracking used for the Start menu most-used list.' 'Medium' $false @() { Remove-Item 'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\UserAssist' -Recurse -Force -ErrorAction SilentlyContinue; Write-Output 'UserAssist cleared' }
New-Junk $G6 'Clipboard contents' 'Clears text currently on the clipboard.' 'Safe' $false @() { cmd /c "echo off | clip" | Out-Null; Write-Output 'clipboard cleared' }
New-Junk $G6 'Browser cookies (Chrome/Edge/Brave)' 'SIGNS YOU OUT of websites. Closes browsers first. Passwords are NOT touched.' 'Risky' $false @("$LA\Google\Chrome\User Data\Default\Network\Cookies*","$LA\Microsoft\Edge\User Data\Default\Network\Cookies*","$LA\BraveSoftware\Brave-Browser\User Data\Default\Network\Cookies*") { Get-Process chrome,msedge,brave -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue }
New-Junk $G6 'Browser history (Chrome/Edge/Brave)' 'Browsing history only (not passwords, not bookmarks). Closes browsers first.' 'Risky' $false @("$LA\Google\Chrome\User Data\Default\History*","$LA\Microsoft\Edge\User Data\Default\History*","$LA\BraveSoftware\Brave-Browser\User Data\Default\History*") { Get-Process chrome,msedge,brave -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue }

New-Junk $G6 'Firefox cookies + sessions' 'Firefox cookies and session restore data. Sites log you out; history/bookmarks kept.' 'Medium' $false @("$RA\Mozilla\Firefox\Profiles\*\cookies.sqlite","$LA\Mozilla\Firefox\Profiles\*\sessionstore-backups","$RA\Mozilla\Firefox\Profiles\*\sessionstore-backups") { Get-Process firefox -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue }
New-Junk $G6 'Chrome/Edge session tabs' 'Last/current session snapshots (the restore-tabs data). Closes browsers first.' 'Medium' $false @("$LA\Google\Chrome\User Data\Default\Sessions","$LA\Microsoft\Edge\User Data\Default\Sessions") { Get-Process chrome,msedge -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue }
New-Junk $G6 'WebStorage + IndexedDB (Chrome/Edge)' 'Site storage databases. Logs you out of some web apps; cookies handled separately.' 'Medium' $false @("$LA\Google\Chrome\User Data\Default\Local Storage","$LA\Google\Chrome\User Data\Default\IndexedDB","$LA\Microsoft\Edge\User Data\Default\Local Storage","$LA\Microsoft\Edge\User Data\Default\IndexedDB") { Get-Process chrome,msedge -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue }
New-Junk $G6 'Typed URLs + search box history' 'Explorer typed paths + WordWheelQuery search history.' 'Safe' $false @() { Remove-Item 'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\TypedPaths' -Recurse -Force -ErrorAction SilentlyContinue; Remove-Item 'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\WordWheelQuery' -Recurse -Force -ErrorAction SilentlyContinue; Write-Output 'typed paths + search history cleared' }
New-Junk $G6 'Notification history database' 'wpndatabase: the Action Center notification archive.' 'Medium' $false @("$LA\Microsoft\Windows\Notifications\wpndatabase.db") $null
New-Junk $G6 'Activities timeline database' 'ConnectedDevicesPlatform ActivitiesCache.db (per-user timeline).' 'Medium' $false @("$LA\ConnectedDevicesPlatform\*\ActivitiesCache.db") $null
New-Junk $G6 'Office recent documents (MRU)' 'File/Place MRU lists under every Office version key.' 'Safe' $false @() { Get-ChildItem 'HKCU:\SOFTWARE\Microsoft\Office' -Recurse -ErrorAction SilentlyContinue | Where-Object { $_.PSChildName -in 'File MRU','Place MRU' } | Remove-Item -Recurse -Force -ErrorAction SilentlyContinue; Write-Output 'Office recent lists cleared' }
New-Junk $G6 'Browser cookies (Opera/Vivaldi extras)' 'Cookies for Opera and Vivaldi beyond the Chrome/Edge/Brave entry.' 'Risky' $false @("$RA\Opera Software\Opera Stable\Network\Cookies*","$LA\Vivaldi\User Data\Default\Network\Cookies*") { Get-Process opera,vivaldi -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue }

# ---------- GPU AND GAME FILES ----------
New-Junk $G7 'DirectX shader cache (D3DSCache)' 'First game launches recompile shaders afterwards (one-time hitches).' 'Medium' $false @("$LA\D3DSCache") $null
New-Junk $G7 'NVIDIA shader caches (DX/GL/NV)' 'Per-app and global NV caches. Same one-time rebuild tradeoff.' 'Medium' $false @("$LA\NVIDIA\DXCache","$LA\NVIDIA\GLCache","$LA\NVIDIA Corporation","$PD\NVIDIA Corporation\NV_Cache") $null
New-Junk $G7 'AMD shader caches (DX/GL)' 'AMD per-app shader caches.' 'Medium' $false @("$LA\AMD\DxCache","$LA\AMD\GLCache","$LA\AMD\DxcCache","$LA\AMD\Dx9Cache") $null
New-Junk $G7 'Intel shader caches' 'Intel graphics shader/D3D caches.' 'Medium' $false @("$LA\Intel\ShaderCache","$LA\Intel\D3DSCache") $null
New-Junk $G7 'NVIDIA installer leftovers' 'Extracted driver packages in C:\NVIDIA and the driver download cache.' 'Safe' $false @("$SD\NVIDIA","$PD\NVIDIA Corporation\Downloader") $null

# ---------- SYSTEM MAINTENANCE ----------
New-Junk $G8 'Rebuild icon and thumbnail caches' 'Restarts Explorer so Windows rebuilds icon/thumb caches cleanly.' 'Medium' $false @() { Get-Process explorer -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue; Start-Sleep -Milliseconds 800; if ($env:LOCALAPPDATA -match '^[A-Za-z]:\\.+\\.') { Remove-Item -LiteralPath "$env:LOCALAPPDATA\IconCache.db" -Force -ErrorAction SilentlyContinue; Get-ChildItem -LiteralPath "$env:LOCALAPPDATA\Microsoft\Windows\Explorer" -Filter "iconcache*" -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue; Get-ChildItem -LiteralPath "$env:LOCALAPPDATA\Microsoft\Windows\Explorer" -Filter "thumbcache*" -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue }; Start-Sleep -Milliseconds 700; if (-not (Get-Process explorer -ErrorAction SilentlyContinue)) { Start-Process explorer.exe }; Write-Output 'icon/thumb caches rebuilt (Explorer restarted)' }
New-Junk $G8 'Repair Windows Search index' 'Stops WSearch, deletes the index database, restarts it - fixes broken search; index rebuilds over time.' 'Medium' $false @() { sc.exe stop WSearch 2>$null | Out-Null; for ($w = 0; $w -lt 20; $w++) { $svcNow = Get-Service WSearch -ErrorAction SilentlyContinue; if (-not $svcNow -or $svcNow.Status -eq 'Stopped') { break }; Start-Sleep -Milliseconds 400 }; if ($env:ProgramData -match '^[A-Za-z]:\\.') { Remove-Item -LiteralPath "$env:ProgramData\Microsoft\Search\Data" -Recurse -Force -ErrorAction SilentlyContinue }; Start-Service WSearch -ErrorAction SilentlyContinue; Write-Output 'search index reset (WSearch restarted)' }
New-Junk $G8 'Reset Windows Store cache' 'Clears the Store app cache. Store re-populates it.' 'Safe' $false @() { if ($env:LOCALAPPDATA -match '^[A-Za-z]:\\.+\\.') { Remove-Item -LiteralPath "$env:LOCALAPPDATA\Packages\Microsoft.WindowsStore_8wekyb3d8bbwe\LocalCache" -Recurse -Force -ErrorAction SilentlyContinue; Write-Output 'store cache reset' } else { Write-Output 'LOCALAPPDATA unresolved - skipped' } }
New-Junk $G8 'Clear print queue' 'Stops the spooler, purges stuck print jobs, restarts it.' 'Safe' $false @() { sc.exe stop Spooler 2>$null | Out-Null; for ($w = 0; $w -lt 20; $w++) { $svcNow = Get-Service Spooler -ErrorAction SilentlyContinue; if (-not $svcNow -or $svcNow.Status -eq 'Stopped') { break }; Start-Sleep -Milliseconds 400 }; if ($env:SystemRoot -match '^[A-Za-z]:\\.') { Get-ChildItem -LiteralPath "$env:SystemRoot\System32\spool\PRINTERS" -Force -ErrorAction SilentlyContinue | Remove-Item -Recurse -Force -ErrorAction SilentlyContinue }; Start-Service Spooler -ErrorAction SilentlyContinue; Write-Output 'print queue cleared' }
New-Junk $G8 'Reset Winsock and IP stack' 'netsh winsock reset + netsh int ip reset. REBOOT REQUIRED. Fixes weird network issues.' 'Risky' $false @() { netsh winsock reset | Out-Null; netsh int ip reset | Out-Null; Write-Output 'winsock + TCP/IP reset - reboot required' }
New-Junk $G8 'Sync system clock' 'Forces a time re-sync with the time server (w32tm /resync).' 'Safe' $false @() { w32tm /resync | Out-Null; Write-Output 'clock resync requested' }
New-Junk $G8 'System file check (DISM CheckHealth)' 'Read-only component store health check. No changes made.' 'Safe' $false @() { Dism.exe /Online /Cleanup-Image /CheckHealth | Out-Null; Write-Output 'component store health checked (see Dism log)' }

New-Junk $G8 'Restart Windows Audio' 'Restarts Audiosrv + AudioEndpointBuilder: fixes no-sound glitches.' 'Medium' $false @() { sc.exe stop Audiosrv 2>$null | Out-Null; Start-Sleep -Milliseconds 800; sc.exe start Audiosrv 2>$null | Out-Null; sc.exe stop AudioEndpointBuilder 2>$null | Out-Null; Start-Sleep -Milliseconds 800; sc.exe start AudioEndpointBuilder 2>$null | Out-Null; Write-Output 'audio services restarted' }
New-Junk $G8 'Rebuild performance counters' 'lodctr /R + winmgmt /resyncperf: fixes Task Manager/perf data showing zeros.' 'Medium' $false @() { lodctr /R 2>$null | Out-Null; winmgmt /resyncperf 2>$null | Out-Null; Write-Output 'performance counters resynced' }
New-Junk $G8 'Reset Windows Update components' 'Restarts BITS/cryptsvc/wuauserv and triggers an update scan. Fixes stuck updates.' 'Medium' $false @() { foreach ($s in 'bits','cryptsvc','wuauserv') { sc.exe stop $s 2>$null | Out-Null; Start-Sleep -Milliseconds 800; sc.exe start $s 2>$null | Out-Null }; $u = "$env:SystemRoot\System32\UsoClient.exe"; if (Test-Path $u) { Start-Process $u -ArgumentList StartScan -WindowStyle Hidden -ErrorAction SilentlyContinue }; Write-Output 'update components restarted + scan requested' }
New-Junk $G8 'Restart Explorer' 'Restarts explorer.exe (fixes shell glitches; applies shell tweaks).' 'Safe' $false @() { Stop-Process -Name explorer -Force -ErrorAction SilentlyContinue; Start-Sleep -Milliseconds 1500; if (-not (Get-Process explorer -ErrorAction SilentlyContinue)) { Start-Process explorer.exe }; Write-Output 'Explorer restarted' }
New-Junk $G8 'Check disk (read-only scan)' 'chkdsk C: /scan - online scan, no reboot, no changes.' 'Medium' $false @() { $sysDrv = $env:SystemDrive; if ($sysDrv -notmatch '^[A-Za-z]:$') { $sysDrv = 'C:' }; chkdsk $sysDrv /scan | Out-Null; Write-Output ('disk scan of ' + $sysDrv + ' requested (see the chkdsk output)') }
New-Junk $G8 'DISM component repair (RestoreHealth)' 'Dism /RestoreHealth: repairs the component store. Takes 5-20 min.' 'Medium' $false @() { Dism.exe /Online /Cleanup-Image /RestoreHealth | Out-Null; Write-Output 'component store repair finished' }
New-Junk $G8 'SFC system file scan' 'sfc /scannow: verifies and repairs system files. Takes 5-15 min.' 'Medium' $false @() { sfc /scannow | Out-Null; Write-Output 'system file scan finished' }
New-Junk $G8 'Re-register Start menu shell' 'Re-registers StartMenuExperienceHost + restarts it: fixes a dead Start menu.' 'Medium' $false @() { Get-AppxPackage Microsoft.Windows.StartMenuExperienceHost -ErrorAction SilentlyContinue | ForEach-Object { try { Add-AppxPackage -DisableDevelopmentMode -Register ($_.InstallLocation + '\AppXManifest.xml') -ErrorAction Stop } catch { } }; Stop-Process -Name StartMenuExperienceHost -Force -ErrorAction SilentlyContinue; Write-Output 'Start menu shell re-registered' }

# ---------- EXTREME (READ FIRST) ----------
New-Junk $G9 'Windows.old (previous install)' 'PERMANENTLY removes your previous Windows install - rollback becomes impossible.' 'Risky' $false @("$SD\Windows.old") $null
New-Junk $G9 'Windows upgrade leftovers (ESD)' 'In-place-upgrade images. Breaks "go back to previous build".' 'Medium' $false @("$SD\`$Windows.~BT","$SD\`$Windows.~WS","$SR\ESD") $null
New-Junk $G9 'Recycle Bin (all drives)' 'PERMANENTLY empties the recycle bin.' 'Medium' $false @() { Clear-RecycleBin -Force -ErrorAction SilentlyContinue; Write-Output 'recycle bin emptied' }
New-Junk $G9 'Windows Installer patch cache' 'Deleting breaks uninstall/repair of MSI apps. Only when desperate for disk space.' 'Risky' $false @("$SR\Installer\`$PatchCache`$") $null
New-Junk $G9 'Component cleanup (WinSxS, long-running)' 'DISM /StartComponentCleanup prunes the component store. Takes 5-20 min. Installed updates can no longer be uninstalled afterwards.' 'Medium' $false @() { Dism.exe /Online /Cleanup-Image /StartComponentCleanup | Out-Null; Write-Output 'component cleanup done' }
New-Junk $G9 'ShellBags (folder view tracking)' 'Privacy: clears Windows tracking of folder views/sizes you visited.' 'Medium' $false @() { foreach ($k in "HKCU:\SOFTWARE\Microsoft\Windows\Shell\Bags","HKCU:\SOFTWARE\Microsoft\Windows\Shell\BagMRU","HKCU:\SOFTWARE\Classes\Local Settings\Software\Microsoft\Windows\Shell\Bags","HKCU:\SOFTWARE\Classes\Local Settings\Software\Microsoft\Windows\Shell\BagMRU") { Remove-Item $k -Recurse -Force -ErrorAction SilentlyContinue }; Write-Output 'shellbags cleared' }
New-Junk $G9 'Component store analysis (read-only)' 'Dism /AnalyzeComponentStore: reports reclaimable component-store space. No changes.' 'Safe' $false @() { Dism.exe /Online /Cleanup-Image /AnalyzeComponentStore | Out-Null; Write-Output 'component store analyzed (see the Dism log)' }
)
