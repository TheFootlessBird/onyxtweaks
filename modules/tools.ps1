# EXTERNAL TOOLS - WUB, DControl, CTT OnyxCore, Malwarebytes, DDU, bundled inspector
# Apply strings: single-quoted + concatenation (load-time paths baked, $ passes to apply time)
$AppRoot = Split-Path -Parent $PSScriptRoot
$T = 'External Tools'
$ToolsDir = Join-Path $AppRoot 'tools'
$script:OnyxToolsRoot = $ToolsDir

# ---- shared download helpers (also used by the Design payloads) ----
# Payloads only call these functions, so no download cmdlet ever appears in payload text.
function Get-OnyxToolDir([string]$name) {
    # app folder first; a read-only app folder (zip preview, Program Files without rights) falls back to %TEMP%
    foreach ($base in @($script:OnyxToolsRoot, (Join-Path ([IO.Path]::GetTempPath()) 'ONYX-tools'))) {
        if (-not $base) { continue }
        try {
            $d = [IO.Path]::Combine($base, $name)
            [void][IO.Directory]::CreateDirectory($d)
            $probe = Join-Path $d ('.w' + [guid]::NewGuid().ToString('N'))
            [IO.File]::WriteAllText($probe, '')
            [IO.File]::Delete($probe)
            return $d
        } catch { }
    }
    return $null
}
function Open-OnyxUrl([string]$url) {
    try { Start-Process -FilePath $url -ErrorAction Stop; return $true } catch { }
    try { Start-Process -FilePath 'explorer.exe' -ArgumentList $url -ErrorAction Stop; return $true } catch { }
    return $false
}
function Test-OnyxFileKind([string]$path, [string]$kind) {
    # zip = PK, exe = MZ. A captive portal / changed link returns HTML with status 200: that must never be run.
    try {
        $fs = [IO.File]::OpenRead($path)
        try { $b = New-Object byte[] 2; $n = $fs.Read($b, 0, 2) } finally { $fs.Close() }
        if ($n -lt 2) { return $false }
        $sig = [Text.Encoding]::ASCII.GetString($b)
        return ($sig -eq $(if ($kind -eq 'zip') { 'PK' } else { 'MZ' }))
    } catch { return $false }
}
function Save-OnyxDownload([string]$Url, [string]$Dest, [string]$Kind) {
    # $null = success; otherwise a plain-English reason. Downloads to .part, verifies, then moves into place.
    try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 } catch { }
    $part = $Dest + '.part'
    $resp = $null; $in = $null; $out = $null
    try {
        $rq = [Net.WebRequest]::Create($Url)
        $rq.Timeout = 30000
        if ($rq -is [Net.HttpWebRequest]) { $rq.UserAgent = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64)'; $rq.ReadWriteTimeout = 30000 }
        try { $px = [Net.WebRequest]::GetSystemWebProxy(); $px.Credentials = [Net.CredentialCache]::DefaultNetworkCredentials; $rq.Proxy = $px } catch { }
        $resp = $rq.GetResponse()
        if ([string]$resp.ContentType -like 'text/html*') { return 'the server sent a web page instead of the file (the download link has changed)' }
        $len = [int64]$resp.ContentLength
        $in = $resp.GetResponseStream()
        $out = [IO.File]::Create($part)
        $buf = New-Object byte[] 65536
        $total = [int64]0; $nextPump = [int64]1MB
        while (($n = $in.Read($buf, 0, $buf.Length)) -gt 0) {
            $out.Write($buf, 0, $n); $total += $n
            if ($total -gt 800MB) { return 'the download is far larger than expected - stopped' }
            # keep the window painting during big downloads
            if ($total -ge $nextPump) { $nextPump = $total + 1MB; try { Flush-UI } catch { } }
        }
        $out.Close(); $out = $null
        if ($len -gt 0 -and $total -ne $len) { return ('the download was cut off (' + $total + ' of ' + $len + ' bytes)') }
        if ($total -lt 4096) { return 'the downloaded file is too small to be the real tool' }
        if (-not (Test-OnyxFileKind $part $Kind)) {
            $txt = ''
            try { $txt = [IO.File]::ReadAllText($part) } catch { }
            if ($txt -match '(?i)<(!doctype|html|head|body)') { return 'the server sent a web page instead of the file (the download link has changed)' }
            return ('the downloaded file is not a valid ' + $Kind + ' file')
        }
        if (Test-Path -LiteralPath $Dest) { Remove-Item -LiteralPath $Dest -Force -ErrorAction Stop }
        Move-Item -LiteralPath $part -Destination $Dest -Force -ErrorAction Stop
        Start-Sleep -Milliseconds 400
        if (-not (Test-Path -LiteralPath $Dest)) { return 'the file vanished right after download - your antivirus most likely quarantined it' }
        return $null
    } catch {
        $m = $_.Exception.Message
        if ($_.Exception.InnerException) { $m = $_.Exception.InnerException.Message }
        if ($m -match '(?i)virus|potentially unwanted|0x800700E1') { return 'your antivirus blocked the file' }
        if ($m -match '(?i)remote name could not be resolved|unable to connect|timed out|no such host') { return ('no internet connection or the site is unreachable (' + $m + ')') }
        return $m
    } finally {
        try { if ($out) { $out.Close() } } catch { }
        try { if ($in) { $in.Close() } } catch { }
        try { if ($resp) { $resp.Close() } } catch { }
        try { if (Test-Path -LiteralPath $part) { Remove-Item -LiteralPath $part -Force -ErrorAction SilentlyContinue } } catch { }
    }
}
function Find-OnyxToolExe([string]$dir, [string]$pattern, [string]$prefer) {
    $all = @(Get-ChildItem -LiteralPath $dir -Recurse -Filter '*.exe' -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -match $pattern })
    if ($prefer) { $p = @($all | Where-Object { $_.Name -match $prefer }); if ($p.Count) { return $p[0] } }
    if ($all.Count) { return $all[0] }
    return $null
}
function Invoke-OnyxToolFetch {
    # Kind 'zip': download + unpack, then start the exe matching ExePattern. Kind 'exe': download an installer and start it.
    param([string]$Name, [string]$Folder, [string]$Url, [string]$Kind, [string]$FileName, [string]$ExePattern, [string]$Prefer, [string]$Page, [string]$LaunchNote)
    $dir = Get-OnyxToolDir $Folder
    if (-not $dir) {
        Write-Output ($Name + ': no writable folder for the download. Opening the official download page instead: ' + $Page)
        if (-not (Open-OnyxUrl $Page)) { Write-Output 'No web browser could be opened - copy the link above into one.' }
        return
    }
    $dest = Join-Path $dir $FileName
    $old = $null
    if ($Kind -eq 'zip') { $old = Find-OnyxToolExe $dir $ExePattern $Prefer }
    elseif ((Test-Path -LiteralPath $dest) -and (Test-OnyxFileKind $dest 'exe')) { $old = Get-Item -LiteralPath $dest }
    # run twice: do not start a second copy of something that is already open
    if ($old) {
        $running = @(Get-Process -ErrorAction SilentlyContinue | Where-Object { try { $_.Path -eq $old.FullName } catch { $false } })
        if ($running.Count) { Write-Output ($Name + ' is already running - switch to its window.'); return }
    }
    $why = Save-OnyxDownload $Url $dest $Kind
    $exe = $null
    if (-not $why) {
        if ($Kind -eq 'zip') {
            try {
                Expand-Archive -LiteralPath $dest -DestinationPath $dir -Force -ErrorAction Stop
                $exe = Find-OnyxToolExe $dir $ExePattern $Prefer
                if (-not $exe) { $why = 'the program was not found after unpacking (antivirus removed it, or the zip is password-protected)' }
            } catch { $why = ('could not unpack the zip (' + $_.Exception.Message + ')') }
        } else { $exe = Get-Item -LiteralPath $dest -ErrorAction SilentlyContinue }
    }
    if (-not $exe -and $old -and (Test-Path -LiteralPath $old.FullName)) {
        Write-Output ($Name + ': download failed (' + $why + ') - starting the copy downloaded earlier.')
        $exe = $old
    }
    if (-not $exe) {
        Write-Output ($Name + ': download failed - ' + $why + '. Opening the official download page in your browser: ' + $Page)
        if (-not (Open-OnyxUrl $Page)) { Write-Output 'No web browser could be opened - copy the link above into one.' }
        return
    }
    try {
        Start-Process -FilePath $exe.FullName -WorkingDirectory (Split-Path -Parent $exe.FullName) -ErrorAction Stop
        Write-Output $LaunchNote
    } catch {
        Write-Output ($Name + ' was downloaded to ' + $exe.FullName + ' but could not be started (' + $_.Exception.Message + '). Your antivirus may have blocked it.')
    }
}

$wubApply = 'Invoke-OnyxToolFetch -Name "Windows Update Blocker" -Folder "wub" -Url "https://www.sordum.org/files/download/windows-update-blocker/Wub.zip" -Kind zip -FileName "wub.zip" -ExePattern "^Wub.*\.exe$" -Prefer $(if ([Environment]::Is64BitOperatingSystem) { "x64|64" } else { "" }) -Page "https://www.sordum.org/downloads/?st-windows-update-blocker" -LaunchNote "WUB started - click: Disable Updates."'

$dcApply = 'Invoke-OnyxToolFetch -Name "Defender Control" -Folder "dcontrol" -Url "https://www.sordum.org/files/download/defender-control/dControl.zip" -Kind zip -FileName "dcontrol.zip" -ExePattern "dControl.*\.exe$" -Prefer "" -Page "https://www.sordum.org/downloads/?st-defender-control" -LaunchNote "DControl started. Red icon = protection ON, Green = disabled."'

$inspApply = '$exe = Get-ChildItem -LiteralPath ' + ("'" + $ToolsDir.Replace("'", "''") + "'") + ' -Recurse -Filter nvidiaProfileInspector.exe -ErrorAction SilentlyContinue | Select-Object -First 1; if ($exe) { Start-Process -FilePath $exe.FullName } else { Write-Output "not bundled" }'

Add-Tweak 'tool-wub' $T 'WUB - Windows Update Blocker (Sordum)' 'All' 'All' 'All' 'Medium' 'Downloads and runs Windows Update Blocker: one-click Windows Update service disable that survives reboot and Windows re-enabling attempts - the clean way to kill updates. In the app click "Disable Updates".' $wubApply ''
Add-Tweak 'tool-dcontrol' $T 'DControl - Defender Control (Sordum)' 'All' 'All' 'All' 'Risky' 'Downloads and runs Defender Control: hard-disables Windows Defender (deeper than registry toggles). Use ONLY with a replacement scanner (Malwarebytes below). Red icon = protection ON, Green = OFF.' $dcApply ''

Add-Tweak 'tool-mbam' $T 'Install Malwarebytes (replaces Defender when disabled)' 'All' 'All' 'All' 'Safe' 'Opens the official Malwarebytes download in your browser (run the installer after it finishes). Recommended trio: WUB (kill updates) + DControl (kill Defender) + Malwarebytes (real-time replacement).' 'if (Open-OnyxUrl "https://data-cdn.mbamupdates.com/web/mb5-setup-consumer/MBSetup.exe") { Write-Output "Malwarebytes download opened in your browser - run the installer when it finishes." } else { Write-Output "No web browser could be opened - download it from malwarebytes.com" }' ''
Add-Tweak 'tool-ddu' $T 'Open DDU page (Display Driver Uninstaller)' 'All' 'All' 'All' 'Safe' 'DDU is the clean way to reinstall GPU drivers (safe mode, full wipe). Opens the official page for the latest release.' 'if (-not (Open-OnyxUrl "https://www.wagnardsoft.com/display-driver-uninstaller-DDU-")) { Write-Output "No web browser could be opened - visit wagnardsoft.com for DDU" }' ''
Add-Tweak 'tool-inspector' $T 'Open NVIDIA Profile Inspector (bundled)' 'All' 'NVIDIA' 'All' 'Safe' 'Opens the bundled profile inspector GUI for manual per-game driver tweaks.' $inspApply ''
Add-Tweak 'tool-autoruns' $T 'Open Autoruns (Sysinternals) - deep startup audit' 'All' 'All' 'All' 'Safe' 'Microsoft Sysinternals Autoruns: the Everything tab lists every autostart location Windows knows (services, drivers, Winlogon, shell extensions - far beyond normal startup apps). Perfect companion after the Storage hub DISABLE ALL startup sweep: use it to double-check nothing slipped through.' 'if (-not (Open-OnyxUrl "https://learn.microsoft.com/en-us/sysinternals/downloads/autoruns")) { Write-Output "No web browser could be opened - search for Sysinternals Autoruns" }' ''
