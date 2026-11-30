# =====================================================================
#  OPTIMISER v6 - universal Windows gaming optimiser (Win10/Win11)
#  1040+ tweaks | toggle switches | staged batch runner with ETA
#  App Store (winget) | Apply Recommended | Risk tiers: Safe/Medium/Risky
# =====================================================================
param([switch]$SelfTest, [switch]$StorageTest, [switch]$ElevationProbe, [string]$DumpCatalog, [string]$Snapshot, [switch]$OnyxRelaunched)
# -Snapshot <dir>: dev render harness, implies -SelfTest (never elevates, never applies) - see modules\ui-snapshot.ps1
# -OnyxRelaunched: internal marker set by the launch stages below, so a relaunch can never loop.
# Exit codes: 0 ok / handed off, 1223 admin rights refused, 4 PowerShell locked down (CLM), 5 unusable host, 3 elevation probe.

# ---- Constrained Language Mode (AppLocker / WDAC / Device Guard): nothing below can work, so explain and stop ----
if ($ExecutionContext.SessionState.LanguageMode -ne 'FullLanguage') {
    $clmMsg = 'ONYX Optimiser cannot run on this PC: Windows PowerShell is locked to "' + $ExecutionContext.SessionState.LanguageMode + '" mode by a security policy (AppLocker, Windows Defender Application Control or Device Guard). This is normally set by an administrator, school or employer. Ask them to allow ONYX, or use a PC without this policy. Nothing on this PC was changed.'
    Write-Output $clmMsg
    if (-not ($SelfTest -or $StorageTest -or $Snapshot)) {
        try {
            $clmFile = Join-Path $env:TEMP 'ONYX-Optimiser-cannot-start.txt'
            Set-Content -LiteralPath $clmFile -Value $clmMsg -ErrorAction Stop
            Start-Process -FilePath 'notepad.exe' -ArgumentList ('"' + $clmFile + '"')
        } catch { }
    }
    exit 4
}
if ($Snapshot) { $SelfTest = [switch]$true }
$ErrorActionPreference = 'Continue'
$script:TestMode = [bool]($SelfTest -or $StorageTest)
$script:ScriptPath = $MyInvocation.MyCommand.Path
$script:Root = Split-Path -Parent $script:ScriptPath
$script:RealRoot = $script:Root
$script:BoundArgs = @{}
foreach ($bk in $PSBoundParameters.Keys) { $script:BoundArgs[$bk] = $PSBoundParameters[$bk] }
$script:Admin = $false
try { $script:Admin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator) } catch { }
$script:BootNotes = New-Object System.Collections.ArrayList   # startup warnings, written to the Log page once the UI exists
$script:NL = [string][char]13 + [char]10
# Functions that exist before ONYX defines any. Everything defined later is an ONYX function, and a tweak
# payload that calls one has to run on the UI thread (see Invoke-OnyxPayload).
$script:OnyxBaseFunctions = @{}
foreach ($bf in @(Get-ChildItem function: -ErrorAction SilentlyContinue)) { $script:OnyxBaseFunctions[$bf.Name] = $true }

function Show-OnyxBootMessage([string]$text, [string]$title = 'ONYX Optimiser', [string]$buttons = 'OK', [string]$icon = 'Information') {
    # Message box before the main window exists (topmost, so it is never hidden behind the launcher splash).
    # Test modes print instead. Returns the button pressed as a string ('OK', 'Yes', 'No').
    if ($script:TestMode) { Write-Host ('NOTICE: ' + ($text -replace '\r?\n', ' ')); return 'OK' }
    try {
        Add-Type -AssemblyName PresentationFramework -ErrorAction Stop
        return [string][System.Windows.MessageBox]::Show($text, $title, $buttons, $icon, [System.Windows.MessageBoxResult]::None, [System.Windows.MessageBoxOptions]::DefaultDesktopOnly)
    } catch { }
    try {
        Add-Type -AssemblyName System.Windows.Forms -ErrorAction Stop
        return [string][System.Windows.Forms.MessageBox]::Show($text, $title, $buttons, $icon)
    } catch { }
    Write-Host $text
    return 'OK'
}
function Get-OnyxPsExe {
    # Always the 64-bit Windows PowerShell 5.1 (a 32-bit host would see HKLM\SOFTWARE through WOW6432Node).
    $sub = if ([Environment]::Is64BitOperatingSystem -and -not [Environment]::Is64BitProcess) { 'Sysnative' } else { 'System32' }
    foreach ($cand in @((Join-Path $env:SystemRoot ($sub + '\WindowsPowerShell\v1.0\powershell.exe')), (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'))) {
        if (Test-Path -LiteralPath $cand) { return $cand }
    }
    return 'powershell.exe'
}
function ConvertTo-OnyxArg([string]$s) {
    # Quote one argument for a Windows command line (a trailing backslash would otherwise escape the closing quote).
    if ($s.EndsWith('\')) { $s = $s + '\' }
    return ('"' + $s + '"')
}
function Get-OnyxRelaunchArgs([string]$scriptPath, [bool]$hidden) {
    $a = @('-NoProfile', '-STA', '-ExecutionPolicy', 'Bypass')
    if ($hidden) { $a += @('-WindowStyle', 'Hidden') }
    $a += @('-File', (ConvertTo-OnyxArg $scriptPath))
    foreach ($k in @($script:BoundArgs.Keys)) {
        if ($k -eq 'OnyxRelaunched') { continue }
        $v = $script:BoundArgs[$k]
        if ($v -is [System.Management.Automation.SwitchParameter]) { if ($v.IsPresent) { $a += ('-' + $k) } }
        elseif ($null -ne $v -and [string]$v -ne '') { $a += ('-' + $k); $a += (ConvertTo-OnyxArg ([string]$v)) }
    }
    $a += '-OnyxRelaunched'
    return $a
}
function Get-OnyxLaunchPath([string]$p) {
    # An elevated process does not see the user's mapped network drives (Z:\...), so hand it the UNC path instead.
    try {
        if ($p -match '^([A-Za-z]):\\') {
            $dl = $Matches[1]
            $di = New-Object System.IO.DriveInfo ($dl + ':\')
            if ($di.DriveType -eq [System.IO.DriveType]::Network) {
                $unc = ''
                try { $unc = [string](Get-PSDrive -Name $dl -PSProvider FileSystem -ErrorAction Stop).DisplayRoot } catch { }
                if ($unc -notlike '\\*') { try { $unc = [string](Get-CimInstance Win32_LogicalDisk -Filter ("DeviceID='" + $dl + ":'") -OperationTimeoutSec 5 -ErrorAction Stop).ProviderName } catch { } }
                if ($unc -like '\\*') { return ($unc.TrimEnd('\') + $p.Substring(2)) }
            }
        }
    } catch { }
    return $p
}

# ---- launch stage: host, single instance, elevation (the GUI path only; test modes never elevate) ----
$script:HostIssue = @()
try {
    if ([Environment]::Is64BitOperatingSystem -and -not [Environment]::Is64BitProcess) { $script:HostIssue += '32-bit PowerShell' }
    if ($PSVersionTable.PSEdition -eq 'Core') { $script:HostIssue += 'PowerShell 7' }
    if ([Threading.Thread]::CurrentThread.GetApartmentState() -ne [Threading.ApartmentState]::STA) { $script:HostIssue += 'MTA thread' }
} catch { }
$script:InstanceMutex = $null
if ($ElevationProbe) {
    $probe = 'ELEVATION-PROBE: admin=' + $script:Admin + ' host-issues=' + $(if ($script:HostIssue.Count) { $script:HostIssue -join ',' } else { 'none' }) + ' host=' + (Get-OnyxPsExe) + ' path=' + (Get-OnyxLaunchPath $script:ScriptPath)
    try { $probe | Set-Content -LiteralPath (Join-Path $env:TEMP 'onyx-elev-probe.txt') -Encoding UTF8 } catch { }
    Write-Output $probe
    if (-not $script:Admin -or $script:HostIssue.Count -gt 0) { Write-Output 'ELEVATION-PROBE: would relaunch.'; exit 3 }
    Write-Output 'ELEVATION-PROBE: no relaunch needed.'
    exit 0
}
if ($script:TestMode) {
    if ($script:HostIssue.Count -gt 0 -and -not $OnyxRelaunched) {
        $psExe = Get-OnyxPsExe
        Write-Host ('HOST: ' + ($script:HostIssue -join ', ') + ' - re-running under ' + $psExe)
        try {
            $hp = Start-Process -FilePath $psExe -ArgumentList (Get-OnyxRelaunchArgs $script:ScriptPath $false) -NoNewWindow -Wait -PassThru -ErrorAction Stop
            exit $hp.ExitCode
        } catch { Write-Host ('HOST: relaunch failed (' + $_.Exception.Message + ') - continuing in this host') }
    }
} else {
    # Running straight out of a zip (Explorer / 7-Zip / WinRAR temp extraction): files vanish when that window closes.
    if (-not $OnyxRelaunched -and $script:Root -match '\\(Temp\d+_[^\\]+\.zip|7zO[0-9A-Fa-f]+|Rar\$[A-Za-z]{2,4}[0-9.]+)(\\|$)') {
        $ans = Show-OnyxBootMessage ('ONYX is running from inside the zip file (a temporary folder).' + $script:NL + $script:NL + 'Settings, logs and your undo history would be lost as soon as that folder is cleaned up, and some parts may be missing.' + $script:NL + $script:NL + 'Recommended: click No, right-click the zip > Extract All, then start Optimiser.exe from the extracted folder.' + $script:NL + $script:NL + 'Continue anyway?') 'ONYX Optimiser - extract the zip first' 'YesNo' 'Warning'
        if ($ans -ne 'Yes') { exit 0 }
        [void]$script:BootNotes.Add('Running from a temporary zip folder - extract the zip to keep settings and undo history.')
    }
    # Mark-of-the-Web: files unpacked from a downloaded zip carry Zone.Identifier, which makes Windows block or
    # warn about the bundled tools. Clear it once, only when present (best effort, ignored on read-only folders).
    if (-not $OnyxRelaunched) {
        try {
            $zoneHit = $false
            foreach ($zp in @($script:ScriptPath, (Join-Path $script:Root 'modules\tweaks.ps1'), (Join-Path $script:Root 'Optimiser.exe'))) {
                if ((Test-Path -LiteralPath $zp) -and (Get-Item -LiteralPath $zp -Stream 'Zone.Identifier' -ErrorAction SilentlyContinue)) { $zoneHit = $true; break }
            }
            if ($zoneHit) { Get-ChildItem -LiteralPath $script:Root -Recurse -File -Force -ErrorAction SilentlyContinue | Unblock-File -ErrorAction SilentlyContinue }
        } catch { }
    }
    # Single instance: a second launch focuses the running window instead of opening another copy.
    $miCreated = $false; $miExists = $false
    try {
        $script:InstanceMutex = [System.Threading.Mutex]::new($false, 'Local\ONYX-Optimiser-UI', [ref]$miCreated)
        if (-not $miCreated) { $miExists = $true }
    } catch {
        # access denied = the mutex exists but belongs to an elevated copy that is already running
        if ($_.Exception -is [System.UnauthorizedAccessException] -or $_.Exception.InnerException -is [System.UnauthorizedAccessException]) { $miExists = $true }
    }
    if ($miExists) {
        $focused = $false
        try {
            $other = Get-Process -Name powershell, pwsh -ErrorAction SilentlyContinue | Where-Object { $_.Id -ne $PID -and $_.MainWindowHandle -ne [IntPtr]::Zero -and $_.MainWindowTitle -like 'ONYX*' } | Select-Object -First 1
            if ($other) { Add-Type -AssemblyName Microsoft.VisualBasic -ErrorAction Stop; [Microsoft.VisualBasic.Interaction]::AppActivate($other.Id); $focused = $true }
        } catch { }
        if (-not $focused) { [void](Show-OnyxBootMessage ('ONYX Optimiser is already running (it may still be loading).' + $script:NL + $script:NL + 'Switch to the open ONYX window - only one copy can run at a time.') 'ONYX Optimiser' 'OK' 'Information') }
        exit 0
    }
    if ((-not $script:Admin) -or ($script:HostIssue.Count -gt 0)) {
        if (-not $OnyxRelaunched) {
            # Hand off to 64-bit Windows PowerShell on an STA thread, elevated (UAC) when needed.
            try { if ($script:InstanceMutex) { $script:InstanceMutex.Dispose(); $script:InstanceMutex = $null } } catch { }
            $psExe = Get-OnyxPsExe
            $relArgs = Get-OnyxRelaunchArgs (Get-OnyxLaunchPath $script:ScriptPath) $true
            try {
                if ($script:Admin) { Start-Process -FilePath $psExe -ArgumentList $relArgs -ErrorAction Stop }
                else { Start-Process -FilePath $psExe -ArgumentList $relArgs -Verb RunAs -ErrorAction Stop }
                exit 0
            } catch {
                if (-not $script:Admin) {
                    [void](Show-OnyxBootMessage ('ONYX Optimiser needs administrator rights to tune this PC.' + $script:NL + $script:NL + 'The administrator (UAC) request was cancelled or failed, so the app will now close. Nothing was changed.' + $script:NL + $script:NL + 'Start it again and choose Yes when Windows asks.') 'ONYX Optimiser - administrator required' 'OK' 'Error')
                    exit 1223
                }
                [void]$script:BootNotes.Add('Could not switch to 64-bit Windows PowerShell (' + ($script:HostIssue -join ', ') + ') - some tweaks may misbehave.')
            }
        } elseif (-not $script:Admin) {
            # Relaunched but still not elevated (UAC switched off on a standard account): never loop.
            [void](Show-OnyxBootMessage ('ONYX Optimiser could not get administrator rights.' + $script:NL + $script:NL + 'This Windows account is not an administrator (or UAC is switched off), so Windows started ONYX without admin rights. Sign in with an administrator account, or right-click Optimiser.exe > Run as administrator.') 'ONYX Optimiser - administrator required' 'OK' 'Error')
            exit 1223
        }
    }
    if ($script:HostIssue -contains 'MTA thread') {
        [void](Show-OnyxBootMessage ('ONYX Optimiser could not start: this PowerShell window runs in MTA mode, and the ONYX window needs STA.' + $script:NL + $script:NL + 'Start ONYX with Optimiser.exe or Optimiser.bat instead.') 'ONYX Optimiser' 'OK' 'Error')
        exit 5
    }
    if ($script:HostIssue.Count -gt 0) { [void]$script:BootNotes.Add('Running under ' + ($script:HostIssue -join ', ') + ' - start ONYX with Optimiser.exe for full compatibility.') }
}

# ---- safe root: Windows PowerShell treats [ ] in a path as wildcards (and very long paths break .NET 4), which
# silently breaks module/data loading. Point the app at a short directory junction instead (same files). ----
function Get-OnyxSafeRoot([string]$real) {
    if ($real -notmatch '[\[\]]' -and $real.Length -le 160) { return $real }
    try {
        $sha = New-Object System.Security.Cryptography.SHA1CryptoServiceProvider
        $hb = $sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($real.ToLowerInvariant()))
        $tag = -join ($hb[0..5] | ForEach-Object { $_.ToString('x2') })
    } catch { $tag = 'default' }
    foreach ($base in @($env:LOCALAPPDATA, $env:ProgramData, [IO.Path]::GetTempPath())) {
        if (-not $base -or $base -match '[\[\]]') { continue }
        try {
            $runDir = Join-Path $base 'ONYX-Optimiser\run'
            $link = Join-Path $runDir ('app-' + $tag)
            $probeFile = Join-Path $link 'Optimiser.ps1'
            if (Test-Path -LiteralPath $link) {
                $same = $false
                try { $tgt = [string](@((Get-Item -LiteralPath $link -Force).Target)[0]); if ($tgt -and $tgt.TrimEnd('\') -ieq $real.TrimEnd('\')) { $same = $true } } catch { }
                if ($same -and (Test-Path -LiteralPath $probeFile)) { return $link }
                try { [IO.Directory]::Delete($link, $false) } catch { continue }
            }
            [void][IO.Directory]::CreateDirectory($runDir)
            $null = Start-Process -FilePath (Join-Path $env:SystemRoot 'System32\cmd.exe') -ArgumentList ('/d /s /c "mklink /J "' + $link + '" "' + $real + '" >nul 2>&1"') -WindowStyle Hidden -Wait -PassThru -ErrorAction Stop
            if (Test-Path -LiteralPath $probeFile) { return $link }
        } catch { }
    }
    return $real
}
$script:Root = Get-OnyxSafeRoot $script:RealRoot
if ($script:Root -ne $script:RealRoot) {
    [void]$script:BootNotes.Add('The ONYX folder name contains [ ] or is very long, so ONYX runs through a short link: ' + $script:Root)
} elseif ($script:Root -match '[\[\]]') {
    [void]$script:BootNotes.Add('The ONYX folder name contains [ or ] - some features may not load. Rename the folder (remove the brackets) and restart ONYX.')
}

# ---- state folder: data\ next to the app, or %LOCALAPPDATA%\ONYX-Optimiser\data when that is read-only ----
$script:DataDir = Join-Path $script:Root 'data'
$script:StateDir = $script:DataDir
$script:DataWritable = $false
try {
    [void][IO.Directory]::CreateDirectory($script:DataDir)
    $wp = Join-Path $script:DataDir ('.onyx-write-test-' + $PID + '.tmp')
    [IO.File]::WriteAllText($wp, 'ok')
    [IO.File]::Delete($wp)
    $script:DataWritable = $true
} catch { }
if (-not $script:DataWritable) {
    foreach ($base in @($env:LOCALAPPDATA, [IO.Path]::GetTempPath())) {
        if (-not $base) { continue }
        try { $d = Join-Path $base 'ONYX-Optimiser\data'; [void][IO.Directory]::CreateDirectory($d); $script:StateDir = $d; break } catch { }
    }
    [void]$script:BootNotes.Add('The ONYX folder is read-only (or full), so settings and session history are saved to ' + $script:StateDir + '. Move ONYX to a normal folder such as Documents for full functionality.')
}
$script:ErrorLogPath = Join-Path $script:StateDir 'onyx-errors.log'
$script:StartupLogPath = Join-Path $script:StateDir 'startup-times.log'
foreach ($lp in @($script:ErrorLogPath, $script:StartupLogPath)) {
    # keep the logs from growing forever: roll over at 512 KB
    try { $fi = New-Object System.IO.FileInfo $lp; if ($fi.Exists -and $fi.Length -gt 524288) { $old = $lp + '.old'; if ([IO.File]::Exists($old)) { [IO.File]::Delete($old) }; [IO.File]::Move($lp, $old) } } catch { }
}
$script:ErrSeen = @{}
function Write-OnyxErrorLog([string]$where, $err) {
    # Append one line to onyx-errors.log. Never throws; the same message is written at most 3 times per session.
    try {
        $msg = ''
        if ($err -is [System.Management.Automation.ErrorRecord]) {
            $msg = [string]$err.Exception.Message
            try { if ($err.InvocationInfo -and $err.InvocationInfo.ScriptName) { $msg += ' @ ' + [IO.Path]::GetFileName($err.InvocationInfo.ScriptName) + ':' + $err.InvocationInfo.ScriptLineNumber } } catch { }
        } elseif ($err -is [System.Exception]) {
            $ex = $err
            while ($ex.InnerException -and ($ex -is [System.Reflection.TargetInvocationException] -or $ex -is [System.Management.Automation.MethodInvocationException])) { $ex = $ex.InnerException }
            $msg = $ex.GetType().Name + ': ' + $ex.Message
            try { if ($ex -is [System.Management.Automation.IContainsErrorRecord] -and $ex.ErrorRecord.InvocationInfo -and $ex.ErrorRecord.InvocationInfo.ScriptName) { $msg += ' @ ' + [IO.Path]::GetFileName($ex.ErrorRecord.InvocationInfo.ScriptName) + ':' + $ex.ErrorRecord.InvocationInfo.ScriptLineNumber } } catch { }
        } else { $msg = [string]$err }
        $msg = ($msg -replace '\s*\r?\n\s*', ' | ')
        $n = 0; if ($script:ErrSeen.ContainsKey($msg)) { $n = $script:ErrSeen[$msg] }
        $script:ErrSeen[$msg] = $n + 1
        if ($n -ge 3) { return }
        [IO.File]::AppendAllText($script:ErrorLogPath, ((Get-Date -Format 'yyyy-MM-dd HH:mm:ss') + '  [' + $where + ']  ' + $msg + [Environment]::NewLine))
    } catch { }
}
function Read-OnyxJson([string]$path) {
    # Never throws. Missing/empty -> $null. Corrupt (truncated, hand-edited) -> copied aside as <file>.corrupt and
    # $null, so the caller starts fresh instead of the app failing to open. A locked file is left alone.
    try {
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $null }
        $raw = [IO.File]::ReadAllText($path)
    } catch { Write-OnyxErrorLog 'state' ('could not read ' + $path + ': ' + $_.Exception.Message); return $null }
    if (-not $raw -or $raw.Trim().Length -eq 0) { return $null }
    try { return ($raw | ConvertFrom-Json -ErrorAction Stop) } catch {
        try { [IO.File]::Copy($path, $path + '.corrupt', $true) } catch { }
        Write-OnyxErrorLog 'state' ('unreadable state file reset (backup: ' + $path + '.corrupt): ' + $_.Exception.Message)
        return $null
    }
}

# ---- network defaults for everything in this process (AI assistant, tool downloads) ----
try {
    $spx = [Net.ServicePointManager]::SecurityProtocol
    if ([int]$spx -ne 0 -and (([int]$spx -band 3072) -eq 0)) { [Net.ServicePointManager]::SecurityProtocol = $spx -bor [Net.SecurityProtocolType]::Tls12 }
} catch { }
try { $wpx = [Net.WebRequest]::DefaultWebProxy; if ($wpx) { $wpx.Credentials = [Net.CredentialCache]::DefaultNetworkCredentials } } catch { }
try { $PSDefaultParameterValues['Invoke-WebRequest:UseBasicParsing'] = $true } catch { }   # IE engine is gone on Win11

# ---- signed in as one user, elevated as another? HKCU tweaks would land in the other account's profile ----
function Get-OnyxSessionMismatch {
    try {
        $me = [Security.Principal.WindowsIdentity]::GetCurrent().Name
        $sid = (Get-Process -Id $PID).SessionId
        $users = @(Get-Process -Name explorer -IncludeUserName -ErrorAction Stop | Where-Object { $_.SessionId -eq $sid -and $_.UserName } | ForEach-Object { [string]$_.UserName } | Select-Object -Unique)
        if ($users.Count -eq 0 -or ($users -contains $me)) { return $null }
        return [pscustomobject]@{ Process = $me; Desktop = $users[0] }
    } catch { return $null }
}
$script:SessionMismatch = $null
if (-not $script:TestMode -and $script:Admin) { $script:SessionMismatch = Get-OnyxSessionMismatch }

# ---------------- SPLASH / LOADER (early boot) ----------------
$script:Loader = $null
$script:LoaderPct = 3
if (-not ($SelfTest -or $StorageTest)) {
    try {
        Add-Type -AssemblyName PresentationFramework -ErrorAction SilentlyContinue
        $script:LoaderXaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="ONYX" Width="440" Height="230" WindowStyle="None" ResizeMode="NoResize"
        AllowsTransparency="True" Background="Transparent" WindowStartupLocation="CenterScreen" ShowInTaskbar="False" Topmost="True">
  <Border x:Name="lRoot" Background="#0C0C10" BorderBrush="#26262B" BorderThickness="1" CornerRadius="12" Padding="30" Opacity="0">
    <Border.RenderTransform>
      <ScaleTransform x:Name="lRootT" ScaleX="0.97" ScaleY="0.97" CenterX="220" CenterY="115"/>
    </Border.RenderTransform>
    <Border.Effect><DropShadowEffect Color="#000000" ShadowDepth="0" BlurRadius="34" Opacity="0.85"/></Border.Effect>
    <StackPanel VerticalAlignment="Center">
      <StackPanel Orientation="Horizontal" HorizontalAlignment="Center">
        <Grid x:Name="lGem" Width="22" Height="22" VerticalAlignment="Center">
          <Grid.RenderTransform><TranslateTransform x:Name="lGemT" Y="0"/></Grid.RenderTransform>
          <Grid.Effect><DropShadowEffect Color="#DBE3FB" ShadowDepth="0" BlurRadius="14" Opacity="0.45"/></Grid.Effect>
          <Polygon Points="11,0 22,11 11,22 0,11" Fill="#DBE3FB"/>
          <Polygon Points="11,5 16,11 11,16 6,11" Fill="#0A0A0C"/>
        </Grid>
        <TextBlock x:Name="lTitle" Text="ONYX" FontSize="21" FontWeight="Bold" Foreground="#EEF1FC" Margin="11,0,0,0" VerticalAlignment="Center" Opacity="0">
          <TextBlock.Effect><DropShadowEffect Color="#DBE3FB" ShadowDepth="0" BlurRadius="16" Opacity="0.35"/></TextBlock.Effect>
        </TextBlock>
      </StackPanel>
      <TextBlock x:Name="lStatus" Text="Waking up..." FontSize="12" Foreground="#878DAB" HorizontalAlignment="Center" Margin="0,16,0,0" Opacity="0"/>
      <Border Width="300" Height="8" Background="#1B1B20" CornerRadius="4" HorizontalAlignment="Center" Margin="0,14,0,0">
        <Grid ClipToBounds="True">
          <Border x:Name="lBar" Width="9" Height="8" Background="#DBE3FB" CornerRadius="4" HorizontalAlignment="Left"/>
          <Border x:Name="lShine" Width="70" Height="8" HorizontalAlignment="Left">
            <Border.Background>
              <LinearGradientBrush StartPoint="0,0" EndPoint="1,0">
                <GradientStop Color="#00FFFFFF" Offset="0"/>
                <GradientStop Color="#59FFFFFF" Offset="0.5"/>
                <GradientStop Color="#00FFFFFF" Offset="1"/>
              </LinearGradientBrush>
            </Border.Background>
            <Border.RenderTransform><TranslateTransform x:Name="lShineT" X="-70"/></Border.RenderTransform>
          </Border>
        </Grid>
      </Border>
      <TextBlock x:Name="lPct" Text="3%" FontSize="10.5" Foreground="#565C76" HorizontalAlignment="Center" Margin="0,8,0,0" Opacity="0"/>
    </StackPanel>
  </Border>
</Window>
'@
        Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class OnyxGdi {
    [DllImport("gdi32.dll")] public static extern IntPtr CreateRoundRectRgn(int l, int t, int r, int b, int w, int h);
    [DllImport("gdi32.dll")] public static extern IntPtr CreateRectRgn(int l, int t, int r, int b);
    [DllImport("user32.dll")] public static extern int SetWindowRgn(IntPtr hWnd, IntPtr hRgn, bool redraw);
}
public static class OnyxCrashLog {
    // Last-chance logger for exceptions on non-UI threads (no PowerShell runspace there, so this must be C#).
    public static string LogPath;
    private static bool hooked;
    public static void Install(string path) {
        LogPath = path;
        if (hooked) { return; }
        hooked = true;
        AppDomain.CurrentDomain.UnhandledException += delegate(object s, UnhandledExceptionEventArgs e) {
            try {
                System.IO.File.AppendAllText(LogPath, DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss", System.Globalization.CultureInfo.InvariantCulture) + "  [fatal" + (e.IsTerminating ? ", app closed" : "") + "]  " + Convert.ToString(e.ExceptionObject).Replace("\r", " ").Replace("\n", " | ") + Environment.NewLine);
            } catch { }
        };
    }
}
"@
        try { [OnyxCrashLog]::Install($script:ErrorLogPath) } catch { }
        function Start-LoaderAnim {
            if (-not $script:Loader) { return }
            try {
                $ez = New-Object System.Windows.Media.Animation.CubicEase
                $ez.EasingMode = [System.Windows.Media.Animation.EasingMode]::EaseOut
                $root = $script:Loader.FindName('lRoot')
                $fade = New-Object System.Windows.Media.Animation.DoubleAnimation
                $fade.To = 1.0; $fade.Duration = [TimeSpan]::FromMilliseconds(280); $fade.EasingFunction = $ez
                $root.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $fade)
                $st = $script:Loader.FindName('lRootT')
                $sx = New-Object System.Windows.Media.Animation.DoubleAnimation
                $sx.To = 1.0; $sx.Duration = [TimeSpan]::FromMilliseconds(340); $sx.EasingFunction = $ez
                $st.BeginAnimation([System.Windows.Media.ScaleTransform]::ScaleXProperty, $sx)
                $st.BeginAnimation([System.Windows.Media.ScaleTransform]::ScaleYProperty, $sx)
                foreach ($nm in 'lTitle','lStatus','lPct') {
                    $el = $script:Loader.FindName($nm)
                    if ($el) {
                        $f2 = New-Object System.Windows.Media.Animation.DoubleAnimation
                        $f2.From = 0.0; $f2.To = 1.0; $f2.BeginTime = [TimeSpan]::FromMilliseconds(120); $f2.Duration = [TimeSpan]::FromMilliseconds(340); $f2.EasingFunction = $ez
                        $el.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $f2)
                    }
                }
                $gemT = $script:Loader.FindName('lGemT')
                if ($gemT) {
                    $fl = New-Object System.Windows.Media.Animation.DoubleAnimation
                    $fl.From = 0.0; $fl.To = -3.0; $fl.Duration = [TimeSpan]::FromMilliseconds(1100)
                    $fl.AutoReverse = $true; $fl.RepeatBehavior = [System.Windows.Media.Animation.RepeatBehavior]::Forever; $fl.EasingFunction = $ez
                    $gemT.BeginAnimation([System.Windows.Media.TranslateTransform]::YProperty, $fl)
                }
                $shineT = $script:Loader.FindName('lShineT')
                if ($shineT) {
                    $sv = New-Object System.Windows.Media.Animation.DoubleAnimation
                    $sv.From = -70.0; $sv.To = 300.0; $sv.Duration = [TimeSpan]::FromMilliseconds(1500)
                    $sv.RepeatBehavior = [System.Windows.Media.Animation.RepeatBehavior]::Forever; $sv.EasingFunction = $ez
                    $shineT.BeginAnimation([System.Windows.Media.TranslateTransform]::XProperty, $sv)
                }
                $gem = $script:Loader.FindName('lGem')
                if ($gem -and $gem.Effect) {
                    $gu = New-Object System.Windows.Media.Animation.DoubleAnimation
                    $gu.From = 0.35; $gu.To = 0.7; $gu.Duration = [TimeSpan]::FromMilliseconds(1100)
                    $gu.AutoReverse = $true; $gu.RepeatBehavior = [System.Windows.Media.Animation.RepeatBehavior]::Forever
                    $gem.Effect.BeginAnimation([System.Windows.Media.Effects.DropShadowEffect]::OpacityProperty, $gu)
                }
            } catch { }
        }
        function Update-WindowRegion {
            try {
                $win = $script:window
                if (-not $win) { return }
                $helper = New-Object System.Windows.Interop.WindowInteropHelper $win
                $h = $helper.Handle
                if ($h -eq [IntPtr]::Zero) { return }
                $w = [int]$win.ActualWidth; $ht = [int]$win.ActualHeight
                if ($w -le 10 -or $ht -le 10) { return }
                if ($win.WindowState -eq [System.Windows.WindowState]::Maximized) {
                    $rgn = [OnyxGdi]::CreateRectRgn(0, 0, $w + 8, $ht + 8)
                } else {
                    $rgn = [OnyxGdi]::CreateRoundRectRgn(0, 0, $w + 1, $ht + 1, 26, 26)
                }
                [void][OnyxGdi]::SetWindowRgn($h, $rgn, $true)
            } catch { }
        }
        $script:Loader = [Windows.Markup.XamlReader]::Parse($script:LoaderXaml)
        $script:Loader.Show()
        $script:Loader.Dispatcher.Invoke([action]{}, 'Background')
        Start-LoaderAnim
    } catch { $script:Loader = $null }
}
function Set-LoaderStage([string]$text, [int]$pct) {
    if (-not $script:Loader) { return }
    try { Add-Content -LiteralPath $script:StartupLogPath -Value ((Get-Date -Format 'HH:mm:ss') + '  STAGE ' + $pct + '%  ' + $text) -ErrorAction SilentlyContinue } catch { }
    try {
        ($script:Loader.FindName('lStatus')).Text = $text
        ($script:Loader.FindName('lPct')).Text = ($pct.ToString() + '%')
        $bar = $script:Loader.FindName('lBar')
        $an = New-Object System.Windows.Media.Animation.DoubleAnimation
        $an.From = [double](300 * [int]$script:LoaderPct / 100)
        $an.To = [double](300 * $pct / 100)
        $an.Duration = [TimeSpan]::FromMilliseconds(550)
        $ez = New-Object System.Windows.Media.Animation.CubicEase
        $ez.EasingMode = [System.Windows.Media.Animation.EasingMode]::EaseOut
        $an.EasingFunction = $ez
        $bar.BeginAnimation([System.Windows.FrameworkElement]::WidthProperty, $an)
        $script:LoaderPct = $pct
        $script:Loader.Dispatcher.Invoke([action]{}, 'Background')
    } catch { }
}

# ---------------- DETECTION ----------------
$script:Sys = @{}
$script:CimBroken = $false
function Get-OnyxCim([string]$cls) {
    # WMI can be broken or hung on other people's PCs: time out, never throw, stop asking after the first failure.
    if ($script:CimBroken) { return @() }
    try { return @(Get-CimInstance -ClassName $cls -OperationTimeoutSec 20 -ErrorAction Stop) }
    catch { $script:CimBroken = $true; Write-OnyxErrorLog 'startup' ('WMI query ' + $cls + ' failed - hardware shown as Unknown: ' + $_.Exception.Message); return @() }
}
function Get-SystemInfo {
    $cpu = Get-OnyxCim 'Win32_Processor' | Select-Object -First 1
    # Hybrid laptops list the Intel/AMD iGPU first; prefer the discrete GPU, and skip virtual/remote adapters.
    $gpus = @(Get-OnyxCim 'Win32_VideoController' | Where-Object { $_.Name })
    $gpu = $gpus | Where-Object { $_.Name -match 'NVIDIA|GeForce|Quadro|RTX' } | Select-Object -First 1
    if (-not $gpu) { $gpu = $gpus | Where-Object { $_.Name -match 'Radeon (RX|Pro)|Radeon\(TM\) RX|AMD Radeon RX' } | Select-Object -First 1 }
    if (-not $gpu) { $gpu = $gpus | Where-Object { $_.Name -notmatch 'Microsoft Basic|Remote Display|Hyper-V|VMware|VirtualBox|Parsec|Virtual Display|Citrix|DisplayLink|Meta Virtual|Idd' } | Select-Object -First 1 }
    if (-not $gpu) { $gpu = $gpus | Select-Object -First 1 }
    $os  = Get-OnyxCim 'Win32_OperatingSystem' | Select-Object -First 1
    $mb  = Get-OnyxCim 'Win32_BaseBoard' | Select-Object -First 1
    $bios= Get-OnyxCim 'Win32_BIOS' | Select-Object -First 1
    $sticks = @(Get-OnyxCim 'Win32_PhysicalMemory')
    $cpuName = if ($cpu -and $cpu.Name) { ([string]$cpu.Name).Trim() } else { 'Unknown CPU' }
    $script:Sys.CPU        = $cpuName
    $script:Sys.Vendor     = if ($cpuName -match 'AMD') { 'AMD' } elseif ($cpuName -match 'Intel') { 'Intel' } else { 'Unknown' }
    $script:Sys.GPU        = if ($gpu -and $gpu.Name) { [string]$gpu.Name } else { 'Unknown GPU' }
    $script:Sys.GpuVendor  = if ($script:Sys.GPU -match 'NVIDIA') { 'NVIDIA' } elseif ($script:Sys.GPU -match 'AMD|Radeon') { 'AMD' } elseif ($script:Sys.GPU -match 'Intel|Arc|UHD|Iris') { 'Intel' } else { 'Unknown' }
    $ramGb = 0
    try { if ($os -and $os.TotalVisibleMemorySize) { $ramGb = [double]$os.TotalVisibleMemorySize / 1MB } else { $ramGb = [double]((Get-OnyxCim 'Win32_ComputerSystem' | Select-Object -First 1).TotalPhysicalMemory) / 1GB } } catch { }
    $script:Sys.RAM        = if ($ramGb -gt 0) { "{0:N0} GB" -f $ramGb } else { '? GB' }
    $script:Sys.Channels   = if ($sticks.Count -le 1) { 'single-channel' } else { 'dual-channel+' }
    $script:Sys.OSName     = if ([Environment]::OSVersion.Version.Build -ge 22000) { 'Windows 11' } else { 'Windows 10' }
    $script:Sys.Motherboard= if ($mb) { ("$($mb.Manufacturer) $($mb.Product)").Trim() } else { 'Unknown board' }
    $biosDate = ''
    try { if ($bios -and $bios.ReleaseDate) { $biosDate = ([datetime]$bios.ReleaseDate).ToString('yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture) } } catch { }
    $script:Sys.BIOS       = if ($bios) { "$($bios.SMBIOSBIOSVersion) ($biosDate)" } else { 'unknown' }
    $cpu = [pscustomobject]@{ Name = $cpuName }
    $script:Sys.Socket     = if ($cpu.Name -match 'Ryzen.*[789][0-9]{3}|Ryzen AI') { 'AM5' }
                             elseif ($cpu.Name -match 'Ryzen') { 'AM4' }
                             elseif ($cpu.Name -match 'Core Ultra') { 'LGA1851' }
                             elseif ($cpu.Name -match 'i[3579]-1[0-4]|Core i[3579] 1[0-4]') { 'LGA1700' }
                             else { 'Unknown' }
    $chassis = @()
    $batts  = @()
    try { $chassis = @(Get-OnyxCim 'Win32_SystemEnclosure' | ForEach-Object { @($_.ChassisTypes) } | ForEach-Object { $_ }) } catch { }
    try { $batts = @(Get-OnyxCim 'Win32_Battery' | Where-Object { $_.BatteryStatus -ne 0 }) } catch { }
    # A USB/serial UPS shows up as Win32_Battery on desktops, so a battery only counts when it isn't a UPS
    # and the enclosure doesn't say desktop/tower/all-in-one.
    $batts = @($batts | Where-Object { ([string]$_.Name + ' ' + [string]$_.DeviceID + ' ' + [string]$_.Description) -notmatch '(?i)\bUPS\b|uninterruptible|APC|CyberPower|Eaton|PowerChute' })
    $portable = (@($chassis) | Where-Object { $_ -in 8, 9, 10, 11, 12, 14, 30, 31, 32 }).Count -gt 0
    $desktop  = (@($chassis) | Where-Object { $_ -in 3, 4, 5, 6, 7, 13, 15, 16, 17, 23, 24, 35, 36 }).Count -gt 0
    $script:Sys.IsLaptop = $portable -or ((@($batts).Count -gt 0) -and -not $desktop)
}
Get-SystemInfo
if ($script:Loader) { Set-LoaderStage 'Detecting hardware...' 8 }

# ---------------- CATALOG ----------------
$script:Tweaks = New-Object System.Collections.ArrayList
# The catalog (titles, de-duplication, recommended filters) is built under the invariant culture so it comes out
# identical on every PC - Turkish dotless-i casing rules otherwise mangle ~240 titles and can change which
# tweaks the name filters match. The user's culture is restored before the UI is built.
$script:UserCulture = [Threading.Thread]::CurrentThread.CurrentCulture
try { [Threading.Thread]::CurrentThread.CurrentCulture = [Globalization.CultureInfo]::InvariantCulture } catch { }
$script:MissingModules = New-Object System.Collections.ArrayList
function Test-OnyxModule([string]$name) {
    # Path of modules\<name>.ps1, or $null (logged) when it is missing - e.g. quarantined by antivirus.
    $p = Join-Path $script:Root ('modules\' + $name + '.ps1')
    if (Test-Path -LiteralPath $p -PathType Leaf) { return $p }
    [void]$script:MissingModules.Add($name)
    Write-OnyxErrorLog 'startup' ('module missing or blocked: modules\' + $name + '.ps1 - that feature is disabled')
    return $null
}
# dot-sourced at script scope (a foreach does not create a scope); load order is unchanged so tweak IDs stay stable
foreach ($onyxMod in @('tweaks', 'tweaks2', 'tweaks3', 'tweaks4', 'games', 'tools', 'design', 'aeox', 'fps', 'npi', 'tweaks5', 'tweaks6', 'tweaks7', 'memclean')) {
    $onyxModPath = Test-OnyxModule $onyxMod
    if ($onyxModPath) { . $onyxModPath }
}
if ($script:Loader) { Set-LoaderStage 'Loading optimisation catalog...' 20 }

$script:CoveredPairs = New-Object 'System.Collections.Generic.HashSet[string]'
$script:DupeCount = 0
$script:pkIdx = 0
function ConvertTo-Human([string]$s) {
    if (-not $s) { return '' }
    $x = $s -replace '_', ' '
    # -creplace: case-sensitive, so only real camelCase boundaries split (plain -replace is
    # case-insensitive in PowerShell and shreds names like CreativeId into "C re at iv eI d")
    $x = $x -creplace '([a-z0-9])([A-Z])', '$1 $2'
    $x = $x -creplace '([A-Z]+)([A-Z][a-z])', '$1 $2'
    return $x.Trim()
}
function Get-NormRegPath([string]$p) {
    if (-not $p) { return '' }
    $x = $p.Trim().Trim('"').ToUpper()
    $x = $x -replace '^HKEY_LOCAL_MACHINE', 'HKLM'
    $x = $x -replace '^HKEY_CURRENT_USER', 'HKCU'
    $x = $x -replace '^HKEY_CLASSES_ROOT', 'HKCR'
    $x = $x -replace '^HKEY_CURRENT_CONFIG', 'HKCC'
    $x = $x -replace '\\WOW6432NODE\\', '\'
    $x = $x -replace '\\CURRENTCONTROLSET0\d\d', '\CURRENTCONTROLSET'
    return $x.TrimEnd('\')
}
function Get-TweakOps([string]$s) {
    $ops = New-Object System.Collections.ArrayList
    if (-not $s) { return $ops }
    foreach ($m in [regex]::Matches($s, 'reg(?:\.exe)?\s+add\s+"?([^"\r\n]+?)"?\s+([^\r\n]*)')) {
        $path = $m.Groups[1].Value.Trim()
        $rest = $m.Groups[2].Value
        $vm = [regex]::Match($rest, '/v\s+"?([^"\s/]+)"?')
        if (-not $vm.Success) { continue }
        $dm = [regex]::Match($rest, '/d\s+"?([^"\r\n]+?)"?(?:\s+/|$)')
        $dv = ''
        if ($dm.Success) { $dv = $dm.Groups[1].Value.Trim() }
        $nm = $vm.Groups[1].Value.Trim()
        [void]$ops.Add([pscustomobject]@{ Path = $path; Name = $nm; Data = $dv; Norm = (Get-NormRegPath $path) })
    }
    foreach ($m in [regex]::Matches($s, 'Set-ItemProperty\s+(?:-Path\s+)?"([^"]+)"\s+-Name\s+"?([^"\s]+)"?\s+-Value\s+"?([^"\r\n\)]+?)"?(?:\s|\))')) {
        $path = $m.Groups[1].Value.Trim()
        [void]$ops.Add([pscustomobject]@{ Path = $path; Name = $m.Groups[2].Value.Trim(); Data = $m.Groups[3].Value.Trim(); Norm = (Get-NormRegPath $path) })
    }
    return $ops
}
function Test-MechanicalTweak([string]$name, [string]$desc) {
    if ($name -match '^\s*[\{\(]?[0-9A-Fa-f][0-9A-Fa-f\-\.]{5,}') { return $true }
    if ($name -match 'registry \(values:') { return $true }
    if ($desc -match '^Sets \d+ values under ') { return $true }
    if ($desc -match 'operations from OnyxFine Performance') { return $true }
    return $false
}
$script:SvcPretty = @{
    'diagtrack' = 'DiagTrack (telemetry)'; 'mapsbroker' = 'MapsBroker (Maps)'; 'wsearch' = 'Windows Search'
    'sysmain' = 'SysMain (Superfetch)'; 'spooler' = 'Print Spooler'; 'lfsvc' = 'Location Framework'
    'bcastdvr' = 'Game DVR'; 'bcastdvruserservice' = 'Game DVR'; 'wersvc' = 'Windows Error Reporting'
    'remoteregistry' = 'Remote Registry'; 'fax' = 'Fax'; 'retaildemo' = 'Retail Demo'
    'wmpnetworksvc' = 'Windows Media Player Sharing'; 'ssdpsrv' = 'SSDP Discovery'; 'upnphost' = 'UPnP Host'
    'xblauthmanager' = 'Xbox Live Auth'; 'xblgamesave' = 'Xbox Live Game Save'; 'xboxgipsvc' = 'Xbox GIP'
    'xboxnetapisvc' = 'Xbox Live Networking'; 'dmwappushservice' = 'WAP Push'; 'remoteaccess' = 'Routing and Remote Access'
    'tabletinputservice' = 'Touch Keyboard'; 'themes' = 'Windows Themes'; 'sensorservice' = 'Sensor Service'
    'sensrsvc' = 'Sensor Service'; 'cdpusersvc' = 'Connected Devices Platform'; 'onesyncsvc' = 'OneSync'
    'pimindexmaintenancesvc' = 'People Index'; 'unistoresvc' = 'User Data Storage'; 'userdatasvc' = 'User Data Access'
    'diagsvc' = 'Diagnostic Execution'; 'dps' = 'Diagnostic Policy'; 'wdiservicehost' = 'Diagnostic Service Host'
    'wdisystemhost' = 'Diagnostic System Host'; 'diagnosticshub.standardcollector.service' = 'Diagnostics Hub'
}
function Get-SvcPretty([string]$n) {
    $k = $n.ToLower()
    if ($script:SvcPretty.ContainsKey($k)) { return $script:SvcPretty[$k] }
    return (ConvertTo-Human $n)
}
$script:DrvPretty = @{ nvlddmkm = 'NVIDIA driver'; amdkmdag = 'AMD driver'; amdwddmg = 'AMD driver'; igfx = 'Intel graphics'; mouclass = 'Mouse driver'; kbdclass = 'Keyboard driver'; afd = 'Winsock (AFD)'; tcpip = 'TCP/IP'; tcpip6 = 'TCP/IP v6'; ndis = 'NDIS'; dxgkrnl = 'Graphics kernel'; usbxhci = 'USB controller'; storahci = 'SATA controller'; stornvme = 'NVMe driver'; disk = 'Disk driver'; audiosrv = 'Windows Audio'; lanmanworkstation = 'SMB client'; lanmanserver = 'SMB server'; dnscache = 'DNS client'; kerberos = 'Kerberos'; lsa = 'LSA' }
function Get-TweakScope([string]$pU, [string]$orig = '') {
    if ($pU -match '\\CONSENTSTORE\\') { return 'App permissions' }
    if ($pU -match '\\SERVICES\\([^\\]+)(\\PARAMETERS)?$') {
        $sv = $Matches[1].ToLower()
        if ($script:DrvPretty.ContainsKey($sv)) { return $script:DrvPretty[$sv] }
        $spn = [string](Get-SvcPretty $sv); if ($spn) { $spn = $spn.Substring(0, 1).ToUpper() + $spn.Substring(1) }
        return ($spn + ' service')
    }
    if ($pU -match '\\CLSID\\\{') { return 'Explorer shell' }
    if ($pU -match '\\CONTROL\\CLASS\\\{4D36E968') { return 'GPU driver' }
    if ($pU -match '\\CONTROL\\GRAPHICSDRIVERS') { return 'Graphics driver' }
    if ($pU -match 'NVLDDMKM|NVTWEAK') { return 'NVIDIA driver' }
    if ($pU -match '\\SYSTEMPROFILE') { return 'MMCSS scheduler' }
    if ($pU -match 'MEMORY MANAGEMENT|SESSION MANAGER') { return 'Memory / kernel' }
    if ($pU -match '\\PRIORITYCONTROL') { return 'CPU priority' }
    if ($pU -match 'POWERTHROTTLING|\\POWER') { return 'Power' }
    if ($pU -match '\\FILESYSTEM') { return 'Filesystem' }
    if ($pU -match 'DIRECT3D|DIRECTDRAW') { return 'DirectX' }
    if ($pU -match '\\INTERNET SETTINGS') { return 'WinINet' }
    if ($pU -match 'CONTROL PANEL\\MOUSE') { return 'Mouse' }
    if ($pU -match 'CONTROL PANEL\\KEYBOARD|KBDCLASS') { return 'Keyboard' }
    if ($pU -match 'WINSOCK2') { return 'Network stack' }
    if ($pU -match '\\POLICIES\\') {
        # name the product the policy belongs to: "Edge policy", "Chrome policy", "Windows policy"
        $pm = [regex]::Match([string]$orig, '(?i)\\Policies\\(?:Microsoft\\)?([^\\]+)(?:\\([^\\]+))?')
        if ($pm.Success) {
            $prod = $pm.Groups[1].Value
            if ($prod -match '^(Google|BraveSoftware|Mozilla)$' -and $pm.Groups[2].Value) { $prod = $pm.Groups[2].Value }
            if ($prod -match '^(Windows NT|WindowsStore)$') { $prod = 'Windows' }
            if ($prod -and $prod -notmatch '^(Policies|System|Explorer)$' -and $prod.Length -le 22) { return ((ConvertTo-Human $prod) + ' policy') }
        }
        return 'Policy'
    }
    if ($pU -match '\\TCPIP|\\NDIS|NETWORK') { return 'Network' }
    if ($pU -match 'AUDIO') { return 'Audio' }
    if ($pU -match 'EXPLORER\\') { return 'Explorer' }
    $src = $(if ($orig) { $orig.Trim().Trim('"') } else { $pU })
    $segs = @($src -split '\\' | Where-Object { $_ -ne '' })
    # walk up past generic key names (Parameters, Settings, Options ...) to the meaningful one
    $li = $segs.Count - 1
    while ($li -gt 1 -and $segs[$li] -match '^(?i:parameters|settings|config|configuration|options|preferences|general|default|defaults|global|current|currentversion|\d+(\.\d+)?)$') { $li-- }
    if ($li -ge 0 -and $script:DrvPretty.ContainsKey($segs[$li].ToLower())) { return $script:DrvPretty[$segs[$li].ToLower()] }
    if ($segs.Count -ge 1) {
        $leaf = ConvertTo-Human (($segs[$li] -replace '[\{\}]', '') -replace '[\._]', ' ')
        if ($leaf -match '^[0-9A-Fa-f\-]{8,}$') { return 'Registry' }
        if ($leaf -cmatch '^[A-Z0-9 ]{4,}$') { $leaf = $leaf.Substring(0, 1) + $leaf.Substring(1).ToLower() }
        return $leaf
    }
    return 'Registry'
}
function Get-FriendlyMeta($t) {
    $ops = Get-TweakOps $t.Apply
    $res = @{ Title = ''; Sub = ''; Tech = '' }
    if (-not $ops -or $ops.Count -eq 0) { $ops = Get-DescOps $t.Desc }
    if (-not $ops -or $ops.Count -eq 0) { return $res }
    $first = $ops[0]
    $pri = $first.Path
    $pU = $first.Norm
    $vals = @($ops | Where-Object { $_.Norm -eq $pU })
    $vnames = @($vals | Select-Object -ExpandProperty Name -Unique)
    $n = $vnames.Count
    $res.Tech = ($pri + '  -  ' + $n + ' value(s)')
    if ($pU -match 'CLSID\\\{018D5C66') {
        $res.Title = 'OneDrive: remove from Explorer sidebar'
        $res.Sub = 'Unpins / removes the OneDrive shortcut from the Explorer navigation pane.'
        return $res
    }
    if ($pU -match '\\SERVICES\\([^\\]+)$') {
        $svc = $Matches[1]
        $startOp = @($vals | Where-Object { $_.Name -ieq 'Start' }) | Select-Object -First 1
        if ($startOp) {
            $d = "$($startOp.Data)".Trim()
            $pretty = Get-SvcPretty $svc
            if ($d -eq '4') {
                $res.Title = ('Disable ' + $pretty + ' service')
                $res.Sub = ('Stops the ' + $pretty + ' service from starting with Windows (set to disabled). Re-enable anytime with the switch.')
            } elseif ($d -eq '3') {
                $res.Title = ('Set ' + $pretty + ' to manual start')
                $res.Sub = ('The ' + $pretty + ' service only starts on demand instead of at boot.')
            } else {
                $res.Title = ($pretty + ' service: Start = ' + $d)
                $res.Sub = 'Changes the startup type of the service.'
            }
            $res.Tech = ($pri + '  -  Start = ' + $d)
            return $res
        }
    }
    # Readable title: "<Scope>: <value phrase>" in sentence case, "+N more" for multi-value
    # tweaks. Display only - Id / Apply / Revert are untouched. Raw value names stay in the
    # description + tooltip so the technical detail is still one glance away.
    $qm = [regex]::Match([string]$t.Apply, 'reg(?:\.exe)?\s+add\s+"([^"]+)"')
    if ($qm.Success -and $qm.Groups[1].Value.StartsWith($pri) -and $qm.Groups[1].Value.Length -gt $pri.Length) { $pri = $qm.Groups[1].Value.Trim() }
    $pUd = Get-NormRegPath $pri
    $scope = Get-TweakScope $pUd $pri
    $leafRaw = @($pri.Trim('"').TrimEnd('\') -split '\\')[-1]
    $phrases = New-Object System.Collections.ArrayList
    $numericNames = (@($vnames | Where-Object { "$_" -notmatch '^\d+$' }).Count -eq 0)
    if ($numericNames) {
        # list-style keys (1, 2, 3 ...): name the list itself, e.g. "extension install forcelist (2 entries)"
        $leaf = @($pri.Trim('"').TrimEnd('\') -split '\\')[-1]
        [void]$phrases.Add((ConvertTo-Sentence $leaf) + ' (' + $n + $(if ($n -eq 1) { ' entry)' } else { ' entries)' }))
        $n = 1
    } else {
        foreach ($v in $vnames) {
            $op = @($vals | Where-Object { $_.Name -eq $v }) | Select-Object -First 1
            [void]$phrases.Add((Get-FriendlyPhrase $v "$($op.Data)".Trim() $leafRaw $pUd))
        }
    }
    if ($phrases.Count -eq 0) {
        $res.Title = ($scope + ': settings')
        $res.Sub = ('Registry values under ' + $pri + '.')
        return $res
    }
    $head = [string]$phrases[0]
    if ($n -gt 1) { $head = $head + ' +' + ($n - 1) + ' more' }
    $scopeL = $scope.ToLower()
    if ($head.ToLower().Contains($scopeL) -or $scope -eq 'Registry') {
        $res.Title = $head.Substring(0, 1).ToUpper() + $head.Substring(1)
    } else {
        $res.Title = ($scope + ': ' + $head)
    }
    $intent = ''
    if ($scope -eq 'Policy') { $intent = ' System policy value.' }
    elseif ($scope -eq 'GPU driver' -or $scope -eq 'Graphics driver' -or $scope -eq 'NVIDIA driver') { $intent = ' GPU driver setting - a reboot may be required.' }
    elseif ($scope -eq 'Explorer shell') { $intent = ' Explorer shell entry.' }
    $short = $pri
    $segs = @($pri -split '\\' | Where-Object { $_ -ne '' })
    if ($segs.Count -gt 3) { $short = '...\' + ($segs[($segs.Count - 2)..($segs.Count - 1)] -join '\') }
    $takeV = [Math]::Min(3, $vnames.Count)
    $pairs = New-Object System.Collections.ArrayList
    foreach ($v in $vnames[0..($takeV - 1)]) {
        $op = @($vals | Where-Object { $_.Name -eq $v }) | Select-Object -First 1
        $d = "$($op.Data)".Trim()
        if ($d -eq '') { [void]$pairs.Add([string]$v) }
        else { [void]$pairs.Add([string]$v + ' = ' + $d) }
    }
    $list = (($pairs.ToArray()) -join ', ')
    if ($n -gt $takeV) { $list = $list + ' and ' + ($n - $takeV) + ' more' }
    $res.Sub = ('Sets ' + $list + ' under ' + $short + '.' + $intent)
    return $res
}
$script:TitleAcronyms = @{ cpu = 'CPU'; gpu = 'GPU'; dpc = 'DPC'; dwm = 'DWM'; tcp = 'TCP'; udp = 'UDP'; ip = 'IP'; dns = 'DNS'; usb = 'USB'; ssd = 'SSD'; hdd = 'HDD'; hdr = 'HDR'; vrr = 'VRR'; dvr = 'DVR'; msi = 'MSI'; irq = 'IRQ'; rss = 'RSS'; mmcss = 'MMCSS'; ui = 'UI'; api = 'API'; id = 'ID'; os = 'OS'; pc = 'PC'; nv = 'NV'; amd = 'AMD'; nvidia = 'NVIDIA'; intel = 'Intel'; wifi = 'Wi-Fi'; vbs = 'VBS'; hvci = 'HVCI'; uac = 'UAC'; smb = 'SMB'; ntfs = 'NTFS'; edge = 'Edge'; chrome = 'Chrome'; windows = 'Windows'; xbox = 'Xbox'; cortana = 'Cortana'; onedrive = 'OneDrive'; office = 'Office'; outlook = 'Outlook'; teams = 'Teams' }
function ConvertTo-Sentence([string]$s) {
    # "PowerThrottlingOff" -> "power throttling off"; keeps acronyms (GPU, DWM, TCP...) upper-case.
    $h = ConvertTo-Human ((($s -replace '[\{\}"]', '') -replace '[\._]', ' ') -replace '\s+', ' ')
    $words = foreach ($w in ($h -split '\s+')) {
        $k = $w.ToLower()
        if ($script:TitleAcronyms.ContainsKey($k)) { $script:TitleAcronyms[$k] }
        elseif ($w -cmatch '^[A-Z0-9]{2,}$' -or $w -match '\d') { $w }
        else { $k }
    }
    return (($words | Where-Object { $_ }) -join ' ')
}
function Get-FriendlyPhrase([string]$v, [string]$d, [string]$leafRaw, [string]$pU) {
    # generic value names take their meaning from the key they live in
    $isBool = ($d -eq '0' -or $d -eq '1')
    if ($pU -match '\\CONSENTSTORE\\' -and $v -ieq 'Value') {
        $what = ConvertTo-Sentence $leafRaw
        if ($d -ieq 'Deny') { return ('block access to ' + $what) }
        if ($d -ieq 'Allow') { return ('allow access to ' + $what) }
        return ($what + ' = ' + $d)
    }
    if ($v -ieq 'LoadBehavior' -and $d -eq '0') { return 'disable this add-in' }
    if ($leafRaw -and $v -match '^(?i:value|enabled|enable|state|\(default\))$') {
        if ($v -match '^(?i:enabled|enable)$' -and $isBool) { return $(if ($d -eq '1') { 'enable ' } else { 'disable ' }) + (ConvertTo-Sentence $leafRaw) }
        if ($isBool) { return (Get-ValuePhrase $leafRaw $d) }
        if ($d) { return ((ConvertTo-Sentence $leafRaw) + ' = ' + $d) }
    }
    return (Get-ValuePhrase $v $d)
}
function Get-ValuePhrase([string]$v, [string]$d) {
    # Turns a registry value + data into plain words: DisableOnline=1 -> "disable online",
    # EnableLogging=0 -> "disable logging", HideX=0 -> "show x", GameDVR_Enabled=0 -> "disable game DVR".
    $h = ConvertTo-Sentence $v
    $isBool = ($d -eq '0' -or $d -eq '1')
    $on = ($d -eq '1')
    $m = [regex]::Match($h, '^(disable|enable|allow|hide|show|block|prevent|use|no) (.+)$')
    if ($isBool -and $m.Success) {
        $verb = $m.Groups[1].Value; $rest = $m.Groups[2].Value
        $pair = @{ disable = @('disable', 'enable'); enable = @('enable', 'disable'); allow = @('allow', 'block'); hide = @('hide', 'show'); show = @('show', 'hide'); block = @('block', 'allow'); prevent = @('prevent', 'allow'); use = @('use', "don't use"); no = @('no', 'allow') }
        $vv = $pair[$verb]
        return $(if ($on) { $vv[0] } else { $vv[1] }) + ' ' + $rest
    }
    $m2 = [regex]::Match($h, '^(.+?) (enabled|enable|disabled|disable|allowed|off|on)$')
    if ($isBool -and $m2.Success) {
        $positive = ($m2.Groups[2].Value -in 'enabled', 'enable', 'allowed', 'on')
        $turnOn = $(if ($positive) { $on } else { -not $on })
        return $(if ($turnOn) { 'enable ' } else { 'disable ' }) + $m2.Groups[1].Value
    }
    if ($isBool) { return $(if ($on) { 'turn on ' } else { 'turn off ' }) + $h }
    if ($d -ne '' -and $d.Length -le 14 -and $d -notmatch '[\\/;]') { return $h + ' = ' + $d }
    return $h
}
function Get-DescOps([string]$desc) {
    # When a payload yields no readable ops, the pack DESC still names the key and
    # values ("Sets 3 values under HKLM\...: A, B, C"), which is enough for a readable title.
    $ops = New-Object System.Collections.ArrayList
    $m = [regex]::Match([string]$desc, '^Sets \d+ values? under (.+?):\s*(.+)$')
    if (-not $m.Success) { return $ops }
    $path = $m.Groups[1].Value.Trim()
    foreach ($nm in ($m.Groups[2].Value -split ',\s*')) {
        $nm = $nm.Trim()
        if ($nm) { [void]$ops.Add([pscustomobject]@{ Path = $path; Name = $nm; Data = ''; Norm = (Get-NormRegPath $path) }) }
    }
    return $ops
}
function Get-OnyxFineMeta($t) {
    $ops = Get-TweakOps $t.Apply
    $svcDis = New-Object System.Collections.ArrayList
    $svcMan = 0; $pol = 0; $other = 0
    foreach ($op in $ops) {
        if ($op.Norm -match '\\SERVICES\\[^\\]+$' -and $op.Name -ieq 'Start') {
            if ("$($op.Data)".Trim() -eq '4') { [void]$svcDis.Add(($op.Norm -replace '.*\\SERVICES\\', '')) }
            elseif ("$($op.Data)".Trim() -eq '3') { $svcMan++ }
            else { $other++ }
        } elseif ($op.Norm -match '\\POLICIES\\') { $pol++ }
        else { $other++ }
    }
    $cmdTypes = New-Object System.Collections.ArrayList
    foreach ($pat in @('bcdedit', 'powercfg', 'netsh', 'schtasks', 'fsutil', 'takeown', 'icacls', 'regsvr32', 'taskkill')) {
        if ($t.Apply -match $pat) { [void]$cmdTypes.Add($pat) }
    }
    if ($t.Apply -match 'sc (config|stop|delete|start)') { [void]$cmdTypes.Add('sc') }
    $parts = New-Object System.Collections.ArrayList
    if ($svcDis.Count -gt 0) {
        $ex = @($svcDis | Select-Object -First 4 | ForEach-Object { ConvertTo-Human $_ })
        [void]$parts.Add('disables ' + $svcDis.Count + ' services (' + ($ex -join ', ') + ')')
    }
    if ($svcMan -gt 0) { [void]$parts.Add('sets ' + $svcMan + ' services to manual') }
    if ($pol -gt 0) { [void]$parts.Add('sets ' + $pol + ' policy values') }
    if ($other -gt 0) { [void]$parts.Add('applies ' + $other + ' other registry values') }
    $cmdList = @($cmdTypes | Select-Object -Unique)
    if ($cmdList.Count -gt 0) { [void]$parts.Add('runs system commands (' + ($cmdList -join ', ') + ')') }
    $sub = ''
    if ($parts.Count -gt 0) { $sub = 'Bulk tweak: ' + ($parts -join '; ') + '.' }
    if (-not $t.Revert) { $sub = $sub + ' No automatic revert - it stays ON.' }
    return @{ Sub = $sub.Trim() }
}
function Get-RegPairs([string]$s) {
    $set = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($op in (Get-TweakOps $s)) {
        [void]$set.Add(($op.Norm + '|' + $op.Name.ToUpper()))
    }
    return $set
}
$packDir = Join-Path $Root 'packs'
$packFiles = @()
if (Test-Path -LiteralPath $packDir -PathType Container) {
    # -LiteralPath: [ ] in the folder name must not be read as wildcards. Ordinal sort = same order on every PC.
    $packArr = [System.IO.FileInfo[]]@(Get-ChildItem -LiteralPath $packDir -Filter *.pack -File -ErrorAction SilentlyContinue)
    $packKeys = [string[]]@($packArr | ForEach-Object { $_.Name })
    if ($packArr.Length -gt 1) { [Array]::Sort($packKeys, $packArr, [StringComparer]::OrdinalIgnoreCase) }
    $packFiles = $packArr
} else { [void]$script:MissingModules.Add('packs'); Write-OnyxErrorLog 'startup' 'packs folder missing - only the built-in catalog is available' }
foreach ($pf in $packFiles) {
    $content = ''
    try { $content = [IO.File]::ReadAllText($pf.FullName, [Text.Encoding]::Default) } catch { Write-OnyxErrorLog 'startup' ('could not read pack ' + $pf.Name + ': ' + $_.Exception.Message); continue }
    if (-not $content) { continue }
    $rawIdx = 0
    foreach ($block in ($content -split '### TWEAK')) {
        $curRaw = $rawIdx; $rawIdx++
        if ($block -notmatch '# NAME:') { continue }
        $pkName = ([regex]::Match($block, '# NAME:\s*(.+)').Groups[1].Value.Trim()) -replace '\s*\[[^\]]*\]\s*$', ''
        $pkCat  = [regex]::Match($block, '# CAT:\s*(.+)').Groups[1].Value.Trim()
        $pkRisk = [regex]::Match($block, '# RISK:\s*(\w+)').Groups[1].Value.Trim(); if (-not $pkRisk) { $pkRisk = 'Medium' }
        if ($pkRisk -eq 'Dangerous') { $pkRisk = 'Risky' }
        $pkCpu  = [regex]::Match($block, '# CPU:\s*(\w+)').Groups[1].Value.Trim(); if (-not $pkCpu) { $pkCpu = 'All' }
        $pkGpu  = [regex]::Match($block, '# GPU:\s*(\w+)').Groups[1].Value.Trim(); if (-not $pkGpu) { $pkGpu = 'All' }
        $pkOs   = [regex]::Match($block, '# OS:\s*(.+)').Groups[1].Value.Trim(); if (-not $pkOs) { $pkOs = 'All' }
        $pkDesc = [regex]::Match($block, '# DESC:\s*(.+)').Groups[1].Value.Trim()
        $pkApply = ''; if ($block -match '(?s)# APPLY\r?\n(.*?)\r?\n# REVERT') { $pkApply = $Matches[1].Trim() }
        $pkRevert = ''; if ($block -match '(?s)# REVERT\r?\n(.*?)\r?\n### END') { $pkRevert = $Matches[1].Trim() }
        if (-not $pkName -or -not $pkApply) { continue }
        # duplicate filter: a block whose registry pairs are all set by earlier blocks is dropped. Blocks marked
        # "# DEDUPE: skip" are always kept as their own toggle and do not claim their pairs (keeps tweak IDs stable).
        $pairs = Get-RegPairs $pkApply
        if ($pairs.Count -gt 0 -and $block -notmatch '(?m)^# DEDUPE:\s*skip') {
            $covered = $true
            foreach ($pp in $pairs) { if (-not $script:CoveredPairs.Contains($pp)) { $covered = $false; break } }
            if ($covered) { $script:DupeCount++; continue }
            foreach ($pp in $pairs) { [void]$script:CoveredPairs.Add($pp) }
        }
        $tag = 'All'
        if ($pkCpu -ne 'All') { $tag = "$pkCpu CPU" } elseif ($pkGpu -ne 'All') { $tag = "$pkGpu GPU" } elseif ($pkOs -ne 'All') { $tag = $pkOs }
        $script:Tweaks.Add([pscustomobject]@{
            Id = $pf.BaseName + '-' + $script:pkIdx++; Cat = $pkCat; Name = $pkName
            CpuVendor = $pkCpu; GpuVendor = $pkGpu; OS = $pkOs; Risk = $pkRisk
            Desc = $pkDesc; Apply = $pkApply; Revert = $pkRevert
            Tag = $tag; Applied = $false; Staged = $false; PackFile = $pf.Name; PackIdx = $curRaw
        }) | Out-Null
    }
}

# Feature modules: a missing/quarantined file disables just that feature (safe stand-ins below), never the app.
$onyxModPath = Test-OnyxModule 'junk'
$script:Junk       = if ($onyxModPath) { @(& $onyxModPath) } else { @() }
$onyxModPath = Test-OnyxModule 'apps'
$script:AppsModule = if ($onyxModPath) { & $onyxModPath } else { $null }
if (-not ($script:AppsModule -is [hashtable] -and $script:AppsModule.Scan)) {
    $script:AppsModule = @{ Scan = { param($list) Write-Log 'App remover is unavailable: modules\apps.ps1 is missing (antivirus?). Re-extract ONYX from the zip to restore it.' '#F87171' }; Remove = { param($a, $traces) throw 'modules\apps.ps1 is missing' } }
}
$onyxModPath = Test-OnyxModule 'bios'
$script:BiosModule = if ($onyxModPath) { & $onyxModPath } else { $null }
if (-not ($script:BiosModule -is [hashtable] -and $script:BiosModule.Build)) {
    $script:BiosModule = @{ Build = { param($sys, $panel, $root) $tb = New-Object System.Windows.Controls.TextBlock; $tb.Text = 'BIOS adviser is unavailable: modules\bios.ps1 is missing. Re-extract ONYX from the zip to restore it.'; $tb.TextWrapping = 'Wrap'; $tb.Margin = '2,10,0,0'; [void]$panel.Children.Add($tb) } }
}
$onyxModPath = Test-OnyxModule 'store'
$script:StoreApps  = if ($onyxModPath) { @(& $onyxModPath) } else { @() }
$onyxModPath = Test-OnyxModule 'network'
if ($onyxModPath) { . $onyxModPath }
$onyxModPath = Test-OnyxModule 'network-pro'
$script:NetPro = if ($onyxModPath) { & $onyxModPath } else { $null }
if ($script:Loader) { Set-LoaderStage 'Preparing catalog data...' 30 }

# ---------------- NORMALIZE PACK NAMES ----------------
foreach ($t in $script:Tweaks) {
    if (-not $t.PSObject.Properties['RawName']) { $t | Add-Member NoteProperty RawName $t.Name -Force }
    if (-not $t.PSObject.Properties['RawDesc']) { $t | Add-Member NoteProperty RawDesc $t.Desc -Force }
    if (-not $t.PSObject.Properties['Tech'])     { $t | Add-Member NoteProperty Tech '' -Force }
    if ($t.Cat -eq 'External Tools' -or $t.Cat -eq 'Design') { continue }
    $isMech = Test-MechanicalTweak $t.Name $t.Desc
    if (-not $isMech) { continue }
    if ($t.Desc -match 'operations from OnyxFine Performance') {
        $clean = $t.Name -replace '\s*\([^)]*\)\s*$', ''
        if ($clean) { $t.Name = $clean.Trim() }
        $am = Get-OnyxFineMeta $t
        if ($am.Sub) { $t.Desc = $am.Sub }
        $t.Tech = 'OnyxFine Performance Batch - original detail in tooltip'
        continue
    }
    $meta = Get-FriendlyMeta $t
    if ($meta.Title) { $t.Name = $meta.Title }
    if ($meta.Sub)   { $t.Desc = $meta.Sub }
    if ($meta.Tech)  { $t.Tech = $meta.Tech }
}

$script:GameTweaks    = @($script:Tweaks | Where-Object { $_.Cat -like 'Game:*' })
$script:VisibleTweaks = @($script:Tweaks | Where-Object {
    ($_.Cat -notlike 'Game:*') -and
    ($_.Cat -ne 'External Tools') -and
    ($_.Cat -ne 'Design') -and
    ($_.CpuVendor -eq 'All' -or $_.CpuVendor -eq $script:Sys.Vendor) -and
    ($_.GpuVendor -eq 'All' -or $_.GpuVendor -eq $script:Sys.GpuVendor) -and
    ($_.OS -eq 'All' -or $_.OS -eq $script:Sys.OSName)
})
$script:ToolTweaks = @($script:Tweaks | Where-Object { $_.Cat -eq 'External Tools' })
$script:DesignItems = @($script:Tweaks | Where-Object { $_.Cat -eq 'Design' })
$script:RiskColor = @{ Safe = '#4ADE80'; Medium = '#FBBF24'; Risky = '#F87171' }
$script:RiskDim   = @{ Safe = '#122115'; Medium = '#241E12'; Risky = '#241213' }

# Recommended = the unobtrusive essentials: Safe tier only, minus categories that change
# the feel of the system (customisation, debloat, services, browser policy, extreme sets).
# Bigger tweaks stay opt-in for the user to flip by hand. Process Lasso/Park Control still
# runs (deferred to the end of the queue) and the run now starts with a startup-app sweep.
$script:RecommendedExcludeRx = 'Print|Xbox|Xbl|Game Pass|Windows Search|Bluetooth|OneDrive|Teams|Toast|Notification|Remote Desktop|Hyper-V|WinRM|Biometric|File History|Parental|LanmanServer|IPv6|IP Helper|Modules Installer|Storage Sense|Wallpaper|Cross-?device|Speech'
$script:RecommendedBigCatRx = 'Customize Preferences|z__Advanced|Browser Config|Service Decreaser|Services \(opt-in\)|Services Debloat|OnyxBatch: Debloater|Windows 1[01]'
$script:RecommendedBigNameRx = 'Hibernation|Widgets|Bing|clipboard|Store auto-updates|lock screen|legacy'
# Laptop-unsafe patterns: heat/battery killers (min CPU state, idle/C-state off, throttling off, USB hub power, cooling)
$script:LaptopUnsafeRx = 'minimum state|min state|C-state|idle disable|Idle Disable|USB hub power|cooling policy|undervolt|Turbo Boost|power throttling|PowerThrottling|Power throttling|Ultimate Performance|never off - DC|unpark|core parking|ASPM|Link State|selective suspend|Allow Deep Sleep|Dynamic Pstate|RC6|Runtime Power Management|PowerMizer'
function Invoke-OnyxInvariant([scriptblock]$sb) {
    # run $sb with the invariant culture (case-insensitive -match must not depend on Turkish/Azeri casing rules)
    $prevCulture = [Threading.Thread]::CurrentThread.CurrentCulture
    try { [Threading.Thread]::CurrentThread.CurrentCulture = [Globalization.CultureInfo]::InvariantCulture; & $sb }
    finally { [Threading.Thread]::CurrentThread.CurrentCulture = $prevCulture }
}
function Get-Recommended {
    Invoke-OnyxInvariant {
        @($script:VisibleTweaks | Where-Object {
            ($_.Risk -eq 'Safe') -and
            ($_.Cat -notmatch $script:RecommendedBigCatRx) -and
            ($_.Name -notmatch $script:RecommendedBigNameRx) -and
            ($_.Name -notmatch $script:RecommendedExcludeRx)
        })
    }
}
function Get-LaptopRecommended {
    $recAll = @(Get-Recommended)
    Invoke-OnyxInvariant { @($recAll | Where-Object { $_.Name -notmatch $script:LaptopUnsafeRx }) }
}
# catalog done: back to the user's own culture for everything the user sees
try { if ($script:UserCulture) { [Threading.Thread]::CurrentThread.CurrentCulture = $script:UserCulture } } catch { }

# ---------------- ENGINE ----------------
$script:ManifestPath = Join-Path $script:StateDir ('session-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '.json')
$script:Applied = New-Object System.Collections.ArrayList
function Flush-UI { $window.Dispatcher.Invoke([action]{}, 'Background') | Out-Null }
function Write-Log([string]$msg, [string]$color = '#CDD4EE') {
    try {
        if ($script:txtLog.Text.Length -gt 220000) {
            # txtLog is a plain TextBox (no .Document) - keep the newest ~60k characters
            $keep = $script:txtLog.Text.Substring($script:txtLog.Text.Length - 60000)
            $script:txtLog.Text = "[log trimmed to keep the app fast]`r`n" + $keep
        }
    } catch { }
    try { $script:txtLog.AppendText("$msg`r`n"); $script:txtLog.ScrollToEnd(); Flush-UI } catch { }
}
# ---- busy state: one long operation at a time; amber chip in the header while busy ----
$script:BusyCount = 0
$script:Preloading = $false
function Enter-Busy([string]$label) {
    $script:BusyCount++
    try {
        $chip = Get-Control 'bdBusyChip'
        if ($chip) { $chip.Visibility = 'Visible' }
        $txt = Get-Control 'txtBusyChip'
        if ($txt) { $txt.Text = ($label + '...') }
    } catch { }
}
function Exit-Busy {
    $script:BusyCount = [Math]::Max(0, $script:BusyCount - 1)
    if ($script:BusyCount -eq 0) {
        try { $chip = Get-Control 'bdBusyChip'; if ($chip) { $chip.Visibility = 'Collapsed' } } catch { }
    }
}
function Test-Busy { return (($script:BusyCount -gt 0) -or ($null -ne $script:ApplyRun) -or ($null -ne $script:BatchRun)) }
# Cross-scope accessors for script state (closures can't read $script: vars directly).
function Get-ScriptVar([string]$name) { return (Get-Variable -Name $name -Scope Script -ValueOnly -ErrorAction SilentlyContinue) }
function Set-ScriptVar([string]$name, $value) { Set-Variable -Name $name -Scope Script -Value $value -ErrorAction SilentlyContinue }
function Write-OnyxPayloadOutput($Out) {
    # Logs what a payload printed (capped) and returns the first explicit failure line, if any.
    # Only lines that START with FAILED: / ERROR: count as failure (the NPI/refresh helpers use that
    # convention); ordinary chatter such as "Could not find X - skipped" stays informational.
    $fail = $null; $n = 0
    foreach ($o in @($Out)) {
        if ($null -eq $o) { continue }
        $line = ([string]$o).Trim()
        if (-not $line) { continue }
        if (-not $fail -and $line -match '^(?i)(FAILED|ERROR)\s*:') { $fail = $line }
        if ($n -lt 6) { try { Write-Log ('       ' + $(if ($line.Length -gt 300) { $line.Substring(0, 300) + '...' } else { $line })) '#878DAB' } catch { } }
        $n++
    }
    return $fail
}
# ---------------- tweak payload runner ----------------
# Payloads run in a background runspace, so a slow or stuck one (an installer, DISM, a service that never
# answers, a hidden confirm prompt) can't freeze the window. The UI keeps pumping while we wait, and a
# per-tweak timeout ends the wait. Payloads that call ONYX functions, touch the UI, or read ONYX objects
# from script scope still run inline on the UI thread, exactly as before.
$script:TweakInFlight = $false
$script:TweakRunner = $null
$script:TweakZombies = New-Object System.Collections.ArrayList
$script:TweakPlanCache = @{}
$script:TweakFnRx = $null
$script:TweakFnCount = -1
$script:TweakTimeoutSec = 120
$script:TweakHeavyTimeoutSec = 900
$script:TweakHeavyRx = '(?i)processlassosetup|parkcontrolsetup|onyx-bitsum|winget|\bdism\b|sfc(\.exe)?\s+/scannow|chkdsk|\bcompact(\.exe)?\s|Optimize-Volume|defrag|Checkpoint-Computer|Expand-Archive|DownloadFile|WebClient|HttpWebRequest|Start-BitsTransfer|Add-AppxPackage|Remove-AppxPackage|Remove-AppxProvisionedPackage|Get-AppxPackage|Install-Package|Install-Module|WindowsOptionalFeature|WindowsCapability|setup\.exe|msiexec|\.msi\b|cleanmgr|Get-WindowsUpdate|UsoClient'
$script:TweakUiRx = '(?i)\$(script|global|using):|\$window\b|\$this\b|\$PSScriptRoot|\$MyInvocation|\$PSCmdlet|Dispatcher|MessageBox|ShowDialog|System\.Windows\.|\bGet-Control\b|\bWrite-Log\b|\bFlush-UI\b'
$script:TweakAutoVars = @{}
foreach ($av in '_','PSItem','args','input','this','null','true','false','Matches','LASTEXITCODE','?','^','$','Error','ErrorActionPreference','WarningPreference','VerbosePreference','DebugPreference','ProgressPreference','ConfirmPreference','WhatIfPreference','InformationPreference','PSVersionTable','Host','HOME','PID','PWD','ExecutionContext','PSCulture','PSUICulture','ShellId','PSHOME','foreach','switch','StackTrace','OFS','PSBoundParameters','PSCommandPath','NestedPromptLevel','PSDefaultParameterValues','MaximumHistoryCount','Event','EventArgs','Sender','EventSubscriber','SourceArgs','SourceEventArgs','PSEdition','IsWindows','PSItem') { $script:TweakAutoVars[$av] = $true }
$script:TweakWrapper = @'
param($__onyxCode, $__onyxLoc, $__onyxEap)
[Threading.Thread]::CurrentThread.CurrentCulture = [Globalization.CultureInfo]::InvariantCulture
if ($__onyxLoc) { try { Set-Location -LiteralPath $__onyxLoc -ErrorAction Stop } catch { } }
if ($__onyxEap) { $ErrorActionPreference = $__onyxEap }
$ProgressPreference = 'SilentlyContinue'
Invoke-Expression $__onyxCode
'@
function Get-OnyxAppFunctionRx {
    $base = $script:OnyxBaseFunctions
    # ONYX functions only: cmdlet-module functions auto-loaded later (ScheduledTasks, NetAdapter...) are not ONYX code
    $fns = @(Get-ChildItem function: -ErrorAction SilentlyContinue | Where-Object { -not $_.ModuleName -and -not ($base -and $base.ContainsKey($_.Name)) } | ForEach-Object { $_.Name })
    if ($fns.Count -ne $script:TweakFnCount) {
        $script:TweakFnCount = $fns.Count
        $script:TweakPlanCache = @{}   # a module can add functions later: re-plan everything
        if ($fns.Count -eq 0) { $script:TweakFnRx = $null }
        else {
            $alt = (@($fns | Sort-Object Length -Descending | ForEach-Object { [regex]::Escape($_) })) -join '|'
            $script:TweakFnRx = New-Object System.Text.RegularExpressions.Regex (('(?<![\w-])(' + $alt + ')(?![\w-])'), [System.Text.RegularExpressions.RegexOptions]'IgnoreCase')
        }
    }
    return $script:TweakFnRx
}
function Get-OnyxPayloadPlan([string]$Code) {
    # @{ Bg = run in the background runspace; Why = reason it stays on the UI thread; Vars = simple values to copy over }
    $fnRx = Get-OnyxAppFunctionRx
    $hit = $script:TweakPlanCache[$Code]
    if ($hit) { return $hit }
    $plan = @{ Bg = $false; Why = ''; Vars = @{}; Free = @() }
    $m = [regex]::Match($Code, $script:TweakUiRx)
    if ($m.Success) { $plan.Why = 'touches the UI session (' + $m.Value + ')' }
    elseif ($fnRx -and $fnRx.IsMatch($Code)) { $plan.Why = 'calls ONYX function ' + $fnRx.Match($Code).Value }
    else {
        $tk = $null; $pe = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseInput($Code, [ref]$tk, [ref]$pe)
        if ($pe -and $pe.Count -gt 0) { $plan.Why = 'does not parse' }
        else {
            $assigned = @{}
            foreach ($a in @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.AssignmentStatementAst] }, $true))) {
                foreach ($v in @($a.Left.FindAll({ param($n) $n -is [System.Management.Automation.Language.VariableExpressionAst] }, $true))) { $assigned[$v.VariablePath.UserPath] = $true }
            }
            foreach ($f in @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.ForEachStatementAst] }, $true))) { $assigned[$f.Variable.VariablePath.UserPath] = $true }
            foreach ($p in @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.ParameterAst] }, $true))) { $assigned[$p.Name.VariablePath.UserPath] = $true }
            foreach ($v in @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.VariableExpressionAst] }, $true))) {
                $vp = $v.VariablePath
                if ($vp.DriveName -and $vp.DriveName -ne 'variable') { continue }   # $env:X and friends
                $n = [string]$vp.UserPath
                if ($n -like 'variable:*') { $n = $n.Substring(9) }
                if (-not $n -or $assigned.ContainsKey($n) -or $script:TweakAutoVars.ContainsKey($n) -or $plan.Vars.ContainsKey($n)) { continue }
                $gv = $null
                foreach ($sc in 'Script', 'Global') { $gv = Get-Variable -Name $n -Scope $sc -ErrorAction SilentlyContinue; if ($gv) { break } }
                if (-not $gv) { if ($plan.Free -notcontains $n) { $plan.Free += $n }; continue }   # unset in ONYX too: $null either way
                $val = $gv.Value
                if ($null -eq $val -or $val -is [string] -or $val -is [ValueType] -or $val -is [string[]]) { $plan.Vars[$n] = $val }
                else { $plan.Why = 'reads ONYX variable $' + $n; break }
            }
            if (-not $plan.Why) { $plan.Bg = $true }
        }
    }
    $script:TweakPlanCache[$Code] = $plan
    return $plan
}
function Get-OnyxTweakRunspace {
    $r = $script:TweakRunner
    if ($r -and $r.Rs) {
        try { if ($r.Rs.RunspaceStateInfo.State -eq 'Opened' -and $r.Rs.RunspaceAvailability -eq 'Available') { return $r.Rs } } catch { }
        [void]$script:TweakZombies.Add(@{ Ps = $null; Rs = $r.Rs })
    }
    $iss = [System.Management.Automation.Runspaces.InitialSessionState]::CreateDefault()
    try { $iss.ExecutionPolicy = [Microsoft.PowerShell.ExecutionPolicy]::Bypass } catch { }
    $rs = [System.Management.Automation.Runspaces.RunspaceFactory]::CreateRunspace($iss)
    $rs.ApartmentState = [System.Threading.ApartmentState]::STA
    $rs.ThreadOptions = [System.Management.Automation.Runspaces.PSThreadOptions]::ReuseThread
    $rs.Open()
    $script:TweakRunner = @{ Rs = $rs }
    return $rs
}
function Clear-OnyxTweakZombies([bool]$All = $false) {
    # Timed-out payloads keep running; dispose their runspace once they end. On exit just ask them to stop.
    for ($i = $script:TweakZombies.Count - 1; $i -ge 0; $i--) {
        $z = $script:TweakZombies[$i]
        $ended = $true
        try { if ($z.Ps) { $ended = ([string]$z.Ps.InvocationStateInfo.State) -in 'Stopped', 'Completed', 'Failed' } } catch { }
        if ($ended) {
            try { if ($z.Ps) { $z.Ps.Dispose() } } catch { }
            try { $z.Rs.Dispose() } catch { }
            $script:TweakZombies.RemoveAt($i)
        } elseif ($All) { try { [void]$z.Ps.BeginStop($null, $null) } catch { } }
    }
}
function Stop-OnyxTweakRunner {
    $script:OnyxShuttingDown = $true
    Clear-OnyxTweakZombies $true
    $r = $script:TweakRunner; $script:TweakRunner = $null
    if ($r -and $r.Rs) { try { if ($r.Rs.RunspaceAvailability -eq 'Available') { $r.Rs.Dispose() } } catch { } }
}
function Wait-OnyxPayload($Async, [int]$TimeoutMs) {
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    while (-not $Async.IsCompleted) {
        if ($sw.ElapsedMilliseconds -ge $TimeoutMs -or $script:OnyxShuttingDown) { return $false }
        if (-not $script:TestMode) { try { if ($window -and -not $window.Dispatcher.HasShutdownStarted) { Flush-UI } } catch { } }
        [void]$Async.AsyncWaitHandle.WaitOne(25)
    }
    return $true
}
function Invoke-OnyxPayload([string]$Code) {
    # Returns what the payload printed; throws on a terminating error or a timeout (callers log [FAIL]).
    # The caller sets the invariant culture for the inline path; the runspace sets its own.
    if (-not $Code) { return @() }
    if ($script:TweakInFlight) { throw 'another tweak is still running - try again in a moment' }
    $script:TweakInFlight = $true
    try {
        $plan = Get-OnyxPayloadPlan $Code
        if (-not $plan.Bg -or $script:TweakForceInline) { return @(Invoke-Expression $Code) }
        Clear-OnyxTweakZombies
        $rs = Get-OnyxTweakRunspace
        foreach ($k in @($plan.Vars.Keys)) { try { $rs.SessionStateProxy.SetVariable($k, $plan.Vars[$k]) } catch { } }
        $loc = $null
        try { $pl = Get-Location; if ($pl.Provider.Name -eq 'FileSystem') { $loc = $pl.ProviderPath } } catch { }
        $limit = $(if ($Code -match $script:TweakHeavyRx) { $script:TweakHeavyTimeoutSec } else { $script:TweakTimeoutSec })
        $ps = [System.Management.Automation.PowerShell]::Create()
        $ps.Runspace = $rs
        [void]$ps.AddScript($script:TweakWrapper, $true).AddArgument($Code).AddArgument($loc).AddArgument([string]$ErrorActionPreference)
        $async = $ps.BeginInvoke()
        if (-not (Wait-OnyxPayload $async ($limit * 1000))) {
            try { [void]$ps.BeginStop($null, $null) } catch { }
            [void]$script:TweakZombies.Add(@{ Ps = $ps; Rs = $rs })
            $script:TweakRunner = $null   # the next tweak gets a fresh runspace
            if ($script:OnyxShuttingDown) { throw 'stopped because ONYX is closing' }
            throw ('timed out after {0} s. It may still finish in the background; check the result and re-run it if needed' -f $limit)
        }
        $res = $null
        try { $res = $ps.EndInvoke($async) }
        catch {
            $ex = $_.Exception
            while ($ex.InnerException -and ($ex -is [System.Management.Automation.MethodInvocationException] -or $ex -is [System.Management.Automation.CmdletInvocationException])) { $ex = $ex.InnerException }
            try { $ps.Dispose() } catch { }
            throw $ex.Message
        }
        $warn = 0
        foreach ($er in @($ps.Streams.Error)) {
            if ($warn -ge 2) { break }
            try { Write-Log ('       note: ' + ([string]$er).Trim()) '#878DAB' } catch { }
            $warn++
        }
        try { $ps.Dispose() } catch { }
        return @($res)
    } finally { $script:TweakInFlight = $false }
}
function Invoke-Tweak($t) {
    Write-Log ("[RUN ] {0}" -f $t.Name) '#DBE3FB'
    # payloads run with the invariant culture: numbers they format (-f, ToString) for reg/powercfg/bcdedit must
    # never come out as "0,5" on a German or French PC
    $prevCulture = [Threading.Thread]::CurrentThread.CurrentCulture
    try {
        [Threading.Thread]::CurrentThread.CurrentCulture = [Globalization.CultureInfo]::InvariantCulture
        $out = @(Invoke-OnyxPayload $t.Apply)
        [Threading.Thread]::CurrentThread.CurrentCulture = $prevCulture
        # payload output goes to the log, never into the return value (callers test it as a bool)
        $failMsg = Write-OnyxPayloadOutput $out
        if ($failMsg) { Write-Log ("[FAIL] {0}: {1}" -f $t.Name, $failMsg) '#F87171'; return $false }
        Write-Log ("[ OK ] {0}" -f $t.Name) '#4ADE80'
        $t.Applied = $true
        [void]$script:Applied.Add($t)
        return $true
    } catch {
        [Threading.Thread]::CurrentThread.CurrentCulture = $prevCulture
        Write-Log ("[FAIL] {0}: {1}" -f $t.Name, $_.Exception.Message) '#F87171'
        return $false
    } finally { [Threading.Thread]::CurrentThread.CurrentCulture = $prevCulture }
}
function Revert-Tweak($t) {
    if (-not $t.Revert) {
        Write-Log ("{0} has no automatic revert - it stays ON." -f $t.Name) '#FBBF24'
        return $false
    }
    Write-Log ("[REVERT] {0}" -f $t.Name) '#FBBF24'
    $prevCulture = [Threading.Thread]::CurrentThread.CurrentCulture
    try {
        [Threading.Thread]::CurrentThread.CurrentCulture = [Globalization.CultureInfo]::InvariantCulture
        $out = @(Invoke-OnyxPayload $t.Revert)
        [Threading.Thread]::CurrentThread.CurrentCulture = $prevCulture
        $failMsg = Write-OnyxPayloadOutput $out
        if ($failMsg) { Write-Log ("[FAIL] revert {0}: {1}" -f $t.Name, $failMsg) '#F87171'; return $false }
        $t.Applied = $false
        [void]$script:Applied.Remove($t)
        Write-Log ("[ OK ] reverted {0}" -f $t.Name) '#4ADE80'
        return $true
    } catch {
        [Threading.Thread]::CurrentThread.CurrentCulture = $prevCulture
        Write-Log ("[FAIL] revert {0}: {1}" -f $t.Name, $_.Exception.Message) '#F87171'
        return $false
    } finally { [Threading.Thread]::CurrentThread.CurrentCulture = $prevCulture }
}
function Invoke-Toggle($t, [bool]$want) {
    if ($want -and -not $t.Applied) {
        $t.Applied = $false
        $ok = Invoke-Tweak $t
        if (-not $ok) { $t.Applied = $false; return $false }
        $t.Staged = $false
        return $true
    }
    if (-not $want -and $t.Applied) { return (Revert-Tweak $t) }
    return $true
}
function Save-Manifest {
    # never throws (read-only folder, disk full, file locked): warn once in the log instead
    try {
        $json = [string]($script:Applied | ForEach-Object { @{ id=$_.Id; name=$_.Name; revert=$_.Revert } } | ConvertTo-Json)
        [IO.File]::WriteAllText($script:ManifestPath, $json, (New-Object System.Text.UTF8Encoding $true))
    } catch {
        Write-OnyxErrorLog 'manifest' $_
        if (-not $script:ManifestWarned) { $script:ManifestWarned = $true; try { Write-Log ('[warn] Could not save the session manifest (' + $_.Exception.Message + '). Reverting from this window still works.') '#FBBF24' } catch { } }
    }
}
$script:Ctl = @{}
function Init-Ctls {
    foreach ($n in 'txtSafeCount','txtMedCount','txtRiskCount','txtStaged','txtApplied','btnRun','bdStagedInfo','txtStagedInfo','pbApply','bdProgress','txtProgTitle','txtProgEta','txtProgCurrent','rowBottom','txtApplyInfo','pnlTweaks','scvTweaks','bdBusyChip','txtBusyChip') {
        $script:Ctl[$n] = $window.FindName($n)
    }
}
function Update-Stats {
    $s = 0; $m = 0; $r = 0; $st = 0; $ap = 0
    foreach ($t in $script:VisibleTweaks) {
        if ($t.Risk -eq 'Safe') { $s++ } elseif ($t.Risk -eq 'Medium') { $m++ } else { $r++ }
        if ($t.Staged) { $st++ }
        if ($t.Applied) { $ap++ }
    }
    $script:Ctl['txtSafeCount'].Text = "Safe $s"
    $script:Ctl['txtMedCount'].Text  = "Medium $m"
    $script:Ctl['txtRiskCount'].Text = "Risky $r"
    $script:Ctl['txtStaged'].Text    = "staged $st"
    $script:Ctl['txtApplied'].Text   = "applied $ap"
    $script:Ctl['btnRun'].IsEnabled = ($st -gt 0)
    $script:Ctl['btnRun'].Content   = if ($st -gt 0) { "Run $st staged" } else { "Run staged" }
}
function Split-HeavyQueue($queue) {
    # Installer/download items: skip when already installed, defer the rest to the end of the queue.
    $heavyRx = 'Invoke-WebRequest|processlassosetup|parkcontrolsetup|onyx-bitsum|-Wait'
    $heavy = @($queue | Where-Object { $_.Apply -match $heavyRx })
    $light = @($queue | Where-Object { $_.Apply -notmatch $heavyRx })
    foreach ($h in $heavy) {
        $installed = $false
        try {
            $pfDir = if ($env:ProgramW6432) { $env:ProgramW6432 } elseif ($env:ProgramFiles) { $env:ProgramFiles } else { 'C:\Program Files' }
            if ($h.Apply -match 'onyx-bitsum|processlassosetup') { $installed = Test-Path -LiteralPath (Join-Path $pfDir 'Process Lasso\ProcessLasso.exe') }
            elseif ($h.Apply -match 'parkcontrolsetup') { $installed = Test-Path -LiteralPath (Join-Path $pfDir 'ParkControl\ParkControl.exe') }
        } catch { }
        if ($installed) { try { Write-Log ("Skipped - already installed: {0}" -f $h.Name) '#FBBF24' } catch { } }
        else { $light += $h }
    }
    return @{ Light = $light; HeavyRx = $heavyRx }
}

$script:BatchRun = $null
function Finish-BatchRun {
    $run = $script:BatchRun
    if (-not $run) { return }
    $script:BatchRun = $null
    try { $run.Timer.Stop() } catch { }
    try {
        $pb = $script:Ctl['pbApply']
        $pb.BeginAnimation([System.Windows.Controls.ProgressBar]::ValueProperty, $null)
        $pb.Value = $run.Ok + $run.Fail
        $script:Ctl['txtProgTitle'].Text = "Done - {0} applied" -f $run.Ok
        $script:Ctl['txtProgEta'].Text = "total {0:mm\:ss}" -f $run.Sw.Elapsed
        $script:Ctl['txtProgCurrent'].Text = "Manifest saved: $($script:ManifestPath)"
    } catch { }
    Save-Manifest
    Write-Log ("=== Batch done: {0} applied, {1} failed in {2:mm\:ss} ===" -f $run.Ok, $run.Fail, $run.Sw.Elapsed) '#4ADE80'
    Exit-Busy
    Show-TweakList
    try { $script:Ctl['rowBottom'].Visibility = 'Visible' } catch { }
}

function Run-Batch($sel) {
    if ($sel.Count -eq 0) { Write-Log 'Nothing staged.' '#FBBF24'; return }
    if (Test-Busy) { Write-Log 'Another operation is running - try again in a moment.' '#FBBF24'; return }
    # claim the busy slot BEFORE anything pumps the dispatcher (Write-Log), or a double-click starts two batches
    Enter-Busy 'Preparing batch'
    try {
    $split = Split-HeavyQueue @($sel)
    $queue = @($split.Light)
    $pb = $script:Ctl['pbApply']; $bd = $script:Ctl['bdProgress']
    $bd.Visibility = 'Visible'
    $script:Ctl['rowBottom'].Visibility = 'Collapsed'
    $pb.Maximum = [Math]::Max(1, $queue.Count)
    $pb.BeginAnimation([System.Windows.Controls.ProgressBar]::ValueProperty, $null)
    $pb.Value = 0
    $script:Ctl['txtProgTitle'].Text = "Applying 0 / $($queue.Count)"
    $script:Ctl['txtProgEta'].Text = 'ETA ...'
    $script:Ctl['txtProgCurrent'].Text = 'Preparing...'
    $script:BatchRun = @{ Queue = $queue; Index = 0; Ok = 0; Fail = 0; Timer = $null; HeavyRx = $split.HeavyRx; Sw = [System.Diagnostics.Stopwatch]::StartNew() }
    try { $bcTxt = Get-Control 'txtBusyChip'; if ($bcTxt) { $bcTxt.Text = ('Applying batch (' + $queue.Count + ')...') } } catch { }
    Write-Log ("=== Running batch: {0} tweak(s) (sequential, UI stays live) ===" -f $queue.Count) '#FBBF24'
    if ($queue.Count -eq 0) { Finish-BatchRun; return }
    $tm = New-Object System.Windows.Threading.DispatcherTimer
    $tm.Interval = [TimeSpan]::FromMilliseconds(40)
    $script:BatchRun.Timer = $tm
    $tm.Add_Tick({
        try {
            $run = $script:BatchRun
            if (-not $run) { try { $this.Stop() } catch { }; return }
            if ($run.InTick) { return }   # Write-Log and the payload wait pump the dispatcher: never two items at once
            $run.InTick = $true
            if ($run.Index -ge $run.Queue.Count) { Finish-BatchRun; return }
            $t = $run.Queue[$run.Index]
            $cur = $t.Name; if ($cur.Length -gt 95) { $cur = $cur.Substring(0,95) + '...' }
            if ($run.HeavyRx -and ($t.Apply -match $run.HeavyRx)) { $cur = $cur + ' - installer running, this can take a minute...' }
            $script:Ctl['txtProgCurrent'].Text = $cur
            $script:Ctl['txtProgTitle'].Text = ("Applying {0} / {1}" -f ($run.Index + 1), $run.Queue.Count)
            if ($run.Index -ge 1) {
                $avg = $run.Sw.Elapsed.TotalSeconds / $run.Index
                $eta = [TimeSpan]::FromSeconds([math]::Round($avg * ($run.Queue.Count - $run.Index)))
                $script:Ctl['txtProgEta'].Text = "ETA {0:mm\:ss}" -f $eta
            }
            $ok = Invoke-Tweak $t
            if ($ok) { $run.Ok++; $t.Staged = $false } else { $run.Fail++ }
            $run.Index++
            if ($ok -and ($run.Ok % 10) -eq 0) { Save-Manifest }   # a crash/power cut mid-run still leaves an undo record
            $anim = New-Object System.Windows.Media.Animation.DoubleAnimation
            $anim.To = [double]$run.Index
            $anim.Duration = [TimeSpan]::FromMilliseconds(220)
            $anim.EasingFunction = New-Object System.Windows.Media.Animation.QuadraticEase
            $script:Ctl['pbApply'].BeginAnimation([System.Windows.Controls.ProgressBar]::ValueProperty, $anim)
        } catch { } finally { if ($run) { $run.InTick = $false } }
    })
    $tm.Start()
    } catch {
        # never leave the app stuck in "busy" because the batch failed to start
        Write-OnyxErrorLog 'batch' $_
        $script:BatchRun = $null
        Exit-Busy
        try { Write-Log ('Could not start the batch: ' + $_.Exception.Message) '#F87171' } catch { }
    }
}

# ---------------- RESTORE POINTS ----------------
function ConvertTo-SRDate($v) {
    # WMI DMTF string -> DateTime (CreationTime arrives as String per root\default:SystemRestore).
    if ($v -is [datetime]) { return $v }
    try { return [Management.ManagementDateTimeConverter]::ToDateTime([string]$v) } catch { }
    try { return [datetime]::Parse([string]$v) } catch { }
    return $null
}
function Get-SRPointState {
    # Read-only, never throws. HasPoints/LastCreated/LastDescription/Note.
    $st = [pscustomobject]@{ HasPoints = $false; LastCreated = $null; LastDescription = ''; Note = '' }
    try {
        $pts = @(Get-ComputerRestorePoint -ErrorAction Stop)
        if ($pts.Count -gt 0) {
            $st.HasPoints = $true
            $last = $pts | Sort-Object { $_.SequenceNumber } -Descending | Select-Object -First 1
            $st.LastCreated = ConvertTo-SRDate $last.CreationTime
            $st.LastDescription = [string]$last.Description
        } else {
            $st.Note = 'No restore points yet (System Protection may be off or newly enabled).'
        }
    } catch {
        $st.Note = 'Could not query restore points: ' + $_.Exception.Message
    }
    return $st
}
function Enable-SRProtectionIfNeeded {
    # Enable System Protection on C:\ when it looks off. $null on success/no-op, else message.
    if ($script:Admin -ne $true) {
        return 'Administrator rights are required - start Optimiser via Optimiser.exe and accept UAC.'
    }
    try {
        if (@(Get-ComputerRestorePoint -ErrorAction SilentlyContinue).Count -gt 0) { return $null }
    } catch { }
    try {
        $sysDrv = if ($env:SystemDrive) { $env:SystemDrive.TrimEnd('\') + '\' } else { 'C:\' }   # Windows is not always on C:
        Enable-ComputerRestore -Drive $sysDrv -ErrorAction Stop
        return $null
    } catch {
        return 'Could not enable System Protection: ' + $_.Exception.Message
    }
}
function New-OptimiserRestorePoint([string]$Description = 'Optimiser v6.6 before tuning') {
    # Synchronous. $null on success, otherwise a friendly message string.
    if ($script:Admin -ne $true) {
        return 'Restore points need administrator rights - start via Optimiser.exe and accept UAC.'
    }
    # 1) Lift the 24h throttle (REG_DWORD minutes; 0 = no limit). Same value the OnyxCore pack sets.
    try {
        $k = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\SystemRestore'
        if (-not (Test-Path $k)) { New-Item -Path $k -Force | Out-Null }
        Set-ItemProperty -Path $k -Name 'SystemRestorePointCreationFrequency' -Value 0 -Type DWord -Force
    } catch { }
    # 2) Make sure protection is on for C:\.
    $e = Enable-SRProtectionIfNeeded
    if ($e) { return $e }
    # 3) Create the checkpoint.
    try {
        Checkpoint-Computer -Description $Description -RestorePointType 'MODIFY_SETTINGS' -ErrorAction Stop
        return $null
    } catch {
        $m = $_.Exception.Message
        if ($m -match 'created in the last|24 hours|frequency|throttl') {
            return 'Windows is throttling restore points (one per 24h). The throttle override is now set - try again shortly.'
        }
        if ($m -match 'VSS|Shadow|0x800423') {
            return 'Volume Shadow Copy problem. Make sure the "Volume Shadow Copy" service is running, then retry.'
        }
        if ($m -match 'RPC|0x800706|0x800410|WMI|service') {
            return 'System Protection did not respond (WMI/RPC). A reboot usually fixes it - you can skip and continue.'
        }
        return 'Restore point failed: ' + $m
    }
}

# ---------------- XAML ----------------
[void][System.Reflection.Assembly]::LoadWithPartialName('PresentationFramework')
[void][System.Reflection.Assembly]::LoadWithPartialName('PresentationCore')
[void][System.Reflection.Assembly]::LoadWithPartialName('WindowsBase')

$xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        xmlns:sys="clr-namespace:System;assembly=mscorlib"
        Title="ONYX Optimiser" Height="920" Width="1420" MinHeight="720" MinWidth="1150"
        WindowStartupLocation="CenterScreen" FontFamily="Segoe UI" UseLayoutRounding="True" TextOptions.TextFormattingMode="Display">
  <Window.Background>
    <LinearGradientBrush StartPoint="0,0" EndPoint="0.4,1">
      <GradientStop Color="#0B0B0F" Offset="0"/>
      <GradientStop Color="#0A0A0C" Offset="0.55"/>
      <GradientStop Color="#0B0B0E" Offset="1"/>
    </LinearGradientBrush>
  </Window.Background>
  <Window.Resources>
    <!-- ===== design tokens (v6.6 UI pass) =====
         surfaces #0A0A0C / #0C0C10 / #111116, hairlines #1B1B20 / #26262B, text #EEF1FC / #CDD4EE / #878DAB / #565C76,
         one accent #B9A8FF (focus, selection). Spacing scale 4 / 8 / 12 / 16 / 24. -->
    <SolidColorBrush x:Key="AccentBrush" Color="#B9A8FF"/>
    <SolidColorBrush x:Key="AccentDimBrush" Color="#1A1726"/>
    <SolidColorBrush x:Key="HairlineBrush" Color="#26262B"/>
    <SolidColorBrush x:Key="SurfaceBrush" Color="#0C0C10"/>
    <!-- adaptive tile widths: recomputed from the content width on resize (Update-TileWidths) -->
    <sys:Double x:Key="TweakCardW">352</sys:Double>
    <sys:Double x:Key="ToolCardW">428</sys:Double>
    <sys:Double x:Key="StoreCardW">300</sys:Double>
    <sys:Double x:Key="PresetW">300</sys:Double>
    <Style x:Key="FocusRing">
      <Setter Property="Control.Template">
        <Setter.Value>
          <ControlTemplate>
            <Border Margin="-3" CornerRadius="10" BorderBrush="#B9A8FF" BorderThickness="1.5" SnapsToDevicePixels="True"/>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style x:Key="PageTitle" TargetType="TextBlock">
      <Setter Property="FontSize" Value="22"/>
      <Setter Property="FontWeight" Value="SemiBold"/>
      <Setter Property="Foreground" Value="#EEF1FC"/>
    </Style>
    <Style x:Key="PageSub" TargetType="TextBlock">
      <Setter Property="FontSize" Value="12.5"/>
      <Setter Property="Foreground" Value="#878DAB"/>
      <Setter Property="TextWrapping" Value="Wrap"/>
      <Setter Property="MaxWidth" Value="820"/>
      <Setter Property="HorizontalAlignment" Value="Left"/>
      <Setter Property="Margin" Value="0,4,0,0"/>
    </Style>
    <Style x:Key="SectionLabel" TargetType="TextBlock">
      <Setter Property="FontSize" Value="10.5"/>
      <Setter Property="FontWeight" Value="Bold"/>
      <Setter Property="Foreground" Value="#6F7590"/>
      <Setter Property="Margin" Value="0,0,0,8"/>
    </Style>
    <Style x:Key="FieldShell" TargetType="Border">
      <Setter Property="Background" Value="#0C0C10"/>
      <Setter Property="BorderBrush" Value="#26262B"/>
      <Setter Property="BorderThickness" Value="1"/>
      <Setter Property="CornerRadius" Value="7"/>
      <Style.Triggers>
        <Trigger Property="IsMouseOver" Value="True"><Setter Property="BorderBrush" Value="#34343D"/></Trigger>
        <Trigger Property="IsKeyboardFocusWithin" Value="True"><Setter Property="BorderBrush" Value="#B9A8FF"/></Trigger>
      </Style.Triggers>
    </Style>
    <Style x:Key="Field" TargetType="TextBox">
      <Setter Property="Foreground" Value="#EEF1FC"/>
      <Setter Property="Background" Value="#0C0C10"/>
      <Setter Property="BorderBrush" Value="#26262B"/>
      <Setter Property="BorderThickness" Value="1"/>
      <Setter Property="CaretBrush" Value="#EEF1FC"/>
      <Setter Property="SelectionBrush" Value="#B9A8FF"/>
      <Setter Property="Padding" Value="9,0"/>
      <Setter Property="Height" Value="34"/>
      <Setter Property="FontSize" Value="12.5"/>
      <Setter Property="VerticalContentAlignment" Value="Center"/>
      <Setter Property="FocusVisualStyle" Value="{x:Null}"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="TextBox">
            <Border x:Name="bd" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="{TemplateBinding BorderThickness}" CornerRadius="7">
              <Grid>
                <ScrollViewer x:Name="PART_ContentHost" Margin="{TemplateBinding Padding}" VerticalAlignment="Center" Focusable="False" HorizontalScrollBarVisibility="Hidden" VerticalScrollBarVisibility="Hidden"/>
                <TextBlock x:Name="hint" Text="{TemplateBinding Tag}" Foreground="#565C76" Margin="{TemplateBinding Padding}" Padding="2,0,0,0" VerticalAlignment="Center" IsHitTestVisible="False" Visibility="Collapsed"/>
              </Grid>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="Text" Value=""><Setter TargetName="hint" Property="Visibility" Value="Visible"/></Trigger>
              <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="bd" Property="BorderBrush" Value="#34343D"/></Trigger>
              <Trigger Property="IsKeyboardFocused" Value="True"><Setter TargetName="bd" Property="BorderBrush" Value="#B9A8FF"/></Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style x:Key="Switch" TargetType="CheckBox">
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="FocusVisualStyle" Value="{StaticResource FocusRing}"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="CheckBox">
            <Grid Width="48" Height="22">
              <Border x:Name="track" Background="#232328" CornerRadius="4"/>
              <TextBlock x:Name="onT" Text="ON" FontSize="9" FontWeight="Bold" Foreground="#0A0A0C" HorizontalAlignment="Left" Margin="9,0,0,0" VerticalAlignment="Center" Visibility="Collapsed"/>
              <TextBlock x:Name="offT" Text="OFF" FontSize="9" FontWeight="Bold" Foreground="#878DAB" HorizontalAlignment="Right" Margin="0,0,9,0" VerticalAlignment="Center"/>
              <Border x:Name="thumb" Width="16" Height="16" Background="#C9CEEC" CornerRadius="8" HorizontalAlignment="Left" Margin="3,0,0,0">
                <Border.RenderTransform><TranslateTransform x:Name="tt" X="0"/></Border.RenderTransform>
              </Border>
            </Grid>
            <ControlTemplate.Triggers>
              <Trigger Property="IsChecked" Value="True">
                <Setter TargetName="track" Property="Background" Value="#DBE3FB"/>
                <Setter TargetName="onT" Property="Visibility" Value="Visible"/>
                <Setter TargetName="offT" Property="Visibility" Value="Collapsed"/>
                <Setter TargetName="thumb" Property="Background" Value="#ffffff"/>
                <Setter TargetName="thumb" Property="Effect"><Setter.Value><DropShadowEffect Color="#FFFFFF" ShadowDepth="0" BlurRadius="8" Opacity="0.5"/></Setter.Value></Setter>
                <Trigger.EnterActions>
                  <BeginStoryboard><Storyboard>
                    <DoubleAnimation Storyboard.TargetName="tt" Storyboard.TargetProperty="X" To="26" Duration="0:0:0.14"/>
                  </Storyboard></BeginStoryboard>
                </Trigger.EnterActions>
                <Trigger.ExitActions>
                  <BeginStoryboard><Storyboard>
                    <DoubleAnimation Storyboard.TargetName="tt" Storyboard.TargetProperty="X" To="0" Duration="0:0:0.14"/>
                  </Storyboard></BeginStoryboard>
                </Trigger.ExitActions>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style x:Key="NavDockBtn" TargetType="Button">
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="FocusVisualStyle" Value="{StaticResource FocusRing}"/>
      <Setter Property="Foreground" Value="#878DAB"/>
      <Setter Property="Background" Value="Transparent"/>
      <Setter Property="Margin" Value="2,0,2,0"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="bd" Background="{TemplateBinding Background}" CornerRadius="21" Padding="13,7">
              <StackPanel Orientation="Horizontal">
                <ContentPresenter VerticalAlignment="Center"/>
                <TextBlock x:Name="lbl" Text="{TemplateBinding Tag}" FontSize="12.5" FontWeight="SemiBold" Foreground="{TemplateBinding Foreground}" VerticalAlignment="Center" Opacity="0" MaxWidth="0" Margin="0"/>
              </StackPanel>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="bd" Property="Background" Value="#1E1E24"/>
                <Trigger.EnterActions>
                  <BeginStoryboard><Storyboard>
                    <DoubleAnimation Storyboard.TargetName="lbl" Storyboard.TargetProperty="MaxWidth" To="150" Duration="0:0:0.18"/>
                    <DoubleAnimation Storyboard.TargetName="lbl" Storyboard.TargetProperty="Opacity" To="1" Duration="0:0:0.18"/>
                    <ThicknessAnimation Storyboard.TargetName="lbl" Storyboard.TargetProperty="Margin" To="8,0,2,0" Duration="0:0:0.18"/>
                  </Storyboard></BeginStoryboard>
                </Trigger.EnterActions>
                <Trigger.ExitActions>
                  <BeginStoryboard><Storyboard>
                    <DoubleAnimation Storyboard.TargetName="lbl" Storyboard.TargetProperty="MaxWidth" To="0" Duration="0:0:0.15"/>
                    <DoubleAnimation Storyboard.TargetName="lbl" Storyboard.TargetProperty="Opacity" To="0" Duration="0:0:0.12"/>
                    <ThicknessAnimation Storyboard.TargetName="lbl" Storyboard.TargetProperty="Margin" To="0,0,0,0" Duration="0:0:0.15"/>
                  </Storyboard></BeginStoryboard>
                </Trigger.ExitActions>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style x:Key="NavBtn" TargetType="Button">
      <Setter Property="Background" Value="Transparent"/>
      <Setter Property="Foreground" Value="#878DAB"/>
      <Setter Property="FontSize" Value="14"/>
      <Setter Property="Height" Value="40"/>
      <Setter Property="HorizontalAlignment" Value="Stretch"/>
      <Setter Property="HorizontalContentAlignment" Value="Left"/>
      <Setter Property="Padding" Value="14,0,0,0"/>
      <Setter Property="BorderThickness" Value="0"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="bd" Background="{TemplateBinding Background}" CornerRadius="7" Margin="8,1,8,1">
              <ContentPresenter VerticalAlignment="Center" Margin="{TemplateBinding Padding}"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="bd" Property="Background" Value="#131316"/>
                <Setter Property="Foreground" Value="#EEF1FC"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style x:Key="Card" TargetType="Border">
      <Setter Property="Background" Value="#0C0C10"/>
      <Setter Property="BorderBrush" Value="#1B1B20"/>
      <Setter Property="BorderThickness" Value="1"/>
      <Setter Property="CornerRadius" Value="8"/>
      <Setter Property="Padding" Value="16"/>
    </Style>
    <Style x:Key="TweakCard" TargetType="Border">
      <Setter Property="Background" Value="#0C0C10"/>
      <Setter Property="BorderBrush" Value="#1B1B20"/>
      <Setter Property="BorderThickness" Value="1"/>
      <Setter Property="CornerRadius" Value="8"/>
      <Setter Property="Width" Value="{DynamicResource TweakCardW}"/>
      <Setter Property="Height" Value="132"/>
      <Setter Property="Padding" Value="14,12,14,11"/>
      <Setter Property="Margin" Value="0,0,12,12"/>
      <Style.Triggers>
        <Trigger Property="IsMouseOver" Value="True">
          <Setter Property="BorderBrush" Value="#34343D"/>
          <Setter Property="Background" Value="#101015"/>
        </Trigger>
      </Style.Triggers>
    </Style>
    <Style x:Key="AccentBtn" TargetType="Button">
      <Setter Property="FocusVisualStyle" Value="{StaticResource FocusRing}"/>
      <Setter Property="Foreground" Value="#0A0A0C"/>
      <Setter Property="FontSize" Value="13"/>
      <Setter Property="FontWeight" Value="SemiBold"/>
      <Setter Property="Padding" Value="18,9"/>
      <Setter Property="BorderThickness" Value="0"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Background">
        <Setter.Value>
          <LinearGradientBrush StartPoint="0,0" EndPoint="1,1">
            <GradientStop Color="#DBE3FB" Offset="0"/>
            <GradientStop Color="#DBE3FB" Offset="1"/>
          </LinearGradientBrush>
        </Setter.Value>
      </Setter>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="bd" Background="{TemplateBinding Background}" CornerRadius="8" Padding="{TemplateBinding Padding}">
              <ContentPresenter VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="bd" Property="Background">
                  <Setter.Value>
                    <LinearGradientBrush StartPoint="0,0" EndPoint="1,1">
                      <GradientStop Color="#E7EDFF" Offset="0"/>
                      <GradientStop Color="#E7EDFF" Offset="1"/>
                    </LinearGradientBrush>
                  </Setter.Value>
                </Setter>
              </Trigger>
        <Trigger Property="IsPressed" Value="True"><Setter Property="Opacity" Value="0.88"/></Trigger>
              <Trigger Property="IsEnabled" Value="False">
                <Setter TargetName="bd" Property="Background" Value="#131316"/>
                <Setter Property="Foreground" Value="#6F7590"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style x:Key="BlueBtn" TargetType="Button" BasedOn="{StaticResource AccentBtn}">
      <Setter Property="Foreground" Value="#EEF1FC"/>
      <Setter Property="Background">
        <Setter.Value>
          <LinearGradientBrush StartPoint="0,0" EndPoint="1,1">
            <GradientStop Color="#17171C" Offset="0"/>
            <GradientStop Color="#17171C" Offset="1"/>
          </LinearGradientBrush>
        </Setter.Value>
      </Setter>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="bd" Background="{TemplateBinding Background}" CornerRadius="8" Padding="{TemplateBinding Padding}">
              <ContentPresenter VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="bd" Property="Background">
                  <Setter.Value>
                    <LinearGradientBrush StartPoint="0,0" EndPoint="1,1">
                      <GradientStop Color="#1F1F25" Offset="0"/>
                      <GradientStop Color="#1F1F25" Offset="1"/>
                    </LinearGradientBrush>
                  </Setter.Value>
                </Setter>
              </Trigger>
              <Trigger Property="IsEnabled" Value="False">
                <Setter TargetName="bd" Property="Background" Value="#131316"/>
                <Setter Property="Foreground" Value="#6F7590"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style x:Key="GhostBtn" TargetType="Button">
      <Setter Property="Background" Value="#131316"/>
      <Setter Property="Foreground" Value="#CDD4EE"/>
      <Setter Property="FontSize" Value="12.5"/>
      <Setter Property="Padding" Value="13,7"/>
      <Setter Property="MinHeight" Value="33"/>
      <Setter Property="BorderThickness" Value="0"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="FocusVisualStyle" Value="{StaticResource FocusRing}"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="bd" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="{TemplateBinding BorderThickness}" CornerRadius="8" Padding="{TemplateBinding Padding}">
              <ContentPresenter VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="bd" Property="Background" Value="#1E1E24"/>
                <Setter Property="Foreground" Value="White"/>
              </Trigger>
        <Trigger Property="IsPressed" Value="True"><Setter TargetName="bd" Property="Background" Value="#0F0F12"/><Setter Property="Opacity" Value="0.85"/></Trigger>
              <Trigger Property="IsEnabled" Value="False"><Setter Property="Opacity" Value="0.45"/></Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style x:Key="HomeBtn" TargetType="Button">
      <Setter Property="Background" Value="#0C0C10"/>
      <Setter Property="Foreground" Value="#CDD4EE"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="FocusVisualStyle" Value="{StaticResource FocusRing}"/>
      <Setter Property="HorizontalContentAlignment" Value="Stretch"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="bd" Background="{TemplateBinding Background}" BorderBrush="#1B1B20" BorderThickness="1" CornerRadius="8" Padding="16,14">
              <ContentPresenter/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="bd" Property="Background" Value="#101015"/>
                <Setter TargetName="bd" Property="BorderBrush" Value="#34343D"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style TargetType="ScrollBar">
      <Setter Property="Width" Value="10"/>
      <Setter Property="Background" Value="Transparent"/>
      <Setter Property="FocusVisualStyle" Value="{x:Null}"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="ScrollBar">
            <Grid Background="Transparent">
              <Track x:Name="PART_Track" IsDirectionReversed="True" Orientation="{TemplateBinding Orientation}">
                <Track.DecreaseRepeatButton>
                  <RepeatButton x:Name="decBtn" Command="{x:Static ScrollBar.PageUpCommand}" Opacity="0" Focusable="False"/>
                </Track.DecreaseRepeatButton>
                <Track.Thumb>
                  <Thumb>
                    <Thumb.Template>
                      <ControlTemplate TargetType="Thumb">
                        <Border x:Name="thbd" Background="#2A2A31" CornerRadius="4" Margin="2"/>
                        <ControlTemplate.Triggers>
                          <Trigger Property="IsMouseOver" Value="True">
                            <Setter TargetName="thbd" Property="Background" Value="#3A3A44"/>
                          </Trigger>
                        </ControlTemplate.Triggers>
                      </ControlTemplate>
                    </Thumb.Template>
                  </Thumb>
                </Track.Thumb>
                <Track.IncreaseRepeatButton>
                  <RepeatButton x:Name="incBtn" Command="{x:Static ScrollBar.PageDownCommand}" Opacity="0" Focusable="False"/>
                </Track.IncreaseRepeatButton>
              </Track>
            </Grid>
            <ControlTemplate.Triggers>
              <Trigger Property="Orientation" Value="Horizontal">
                <Setter TargetName="decBtn" Property="Command" Value="{x:Static ScrollBar.PageLeftCommand}"/>
                <Setter TargetName="incBtn" Property="Command" Value="{x:Static ScrollBar.PageRightCommand}"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style TargetType="ComboBox">
      <Setter Property="Background" Value="#0C0C10"/>
      <Setter Property="Foreground" Value="#EEF1FC"/>
      <Setter Property="BorderBrush" Value="#1B1B20"/>
      <Setter Property="BorderThickness" Value="1"/>
      <Setter Property="Height" Value="34"/>
      <Setter Property="FontSize" Value="13"/>
      <Setter Property="Padding" Value="10,0,30,0"/>
      <Setter Property="VerticalContentAlignment" Value="Center"/>
      <Setter Property="HorizontalContentAlignment" Value="Left"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="FocusVisualStyle" Value="{StaticResource FocusRing}"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="ComboBox">
            <Grid>
              <ToggleButton Focusable="False" ClickMode="Press"
                            IsChecked="{Binding IsDropDownOpen, Mode=TwoWay, RelativeSource={RelativeSource TemplatedParent}}">
                <ToggleButton.Template>
                  <ControlTemplate TargetType="ToggleButton">
                    <Border x:Name="chrome" Background="#0C0C10" BorderBrush="#26262B" BorderThickness="1" CornerRadius="7">
                      <Path x:Name="chev" Data="M 0 0 L 4.5 4.5 L 9 0" Stroke="#878DAB" StrokeThickness="1.6"
                            HorizontalAlignment="Right" VerticalAlignment="Center" Margin="0,0,12,0"/>
                    </Border>
                    <ControlTemplate.Triggers>
                      <Trigger Property="IsMouseOver" Value="True">
                        <Setter TargetName="chrome" Property="BorderBrush" Value="#34343D"/>
                        <Setter TargetName="chev" Property="Stroke" Value="#EEF1FC"/>
                      </Trigger>
                      <Trigger Property="IsChecked" Value="True">
                        <Setter TargetName="chrome" Property="BorderBrush" Value="#B9A8FF"/>
                      </Trigger>
                    </ControlTemplate.Triggers>
                  </ControlTemplate>
                </ToggleButton.Template>
              </ToggleButton>
              <ContentPresenter Content="{TemplateBinding SelectionBoxItem}"
                                ContentTemplate="{TemplateBinding SelectionBoxItemTemplate}"
                                Margin="{TemplateBinding Padding}" VerticalAlignment="Center"
                                HorizontalAlignment="Left" IsHitTestVisible="False"/>
              <Popup x:Name="PART_Popup" Placement="Bottom" IsOpen="{TemplateBinding IsDropDownOpen}"
                     AllowsTransparency="True" PopupAnimation="Slide" Focusable="False">
                <Border Background="#0C0C10" BorderBrush="#262A36" BorderThickness="1" CornerRadius="5"
                        Padding="4" Margin="0,4,0,0" MinWidth="{TemplateBinding ActualWidth}" MaxHeight="320">
                  <ScrollViewer VerticalScrollBarVisibility="Auto">
                    <ItemsPresenter/>
                  </ScrollViewer>
                </Border>
              </Popup>
            </Grid>
            <ControlTemplate.Triggers>
              <Trigger Property="IsEnabled" Value="False">
                <Setter Property="Opacity" Value="0.55"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style TargetType="ComboBoxItem">
      <Setter Property="Foreground" Value="#EEF1FC"/>
      <Setter Property="Padding" Value="10,7"/>
      <Setter Property="FocusVisualStyle" Value="{x:Null}"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="ComboBoxItem">
            <Border x:Name="bd" Background="Transparent" CornerRadius="4" Padding="{TemplateBinding Padding}">
              <ContentPresenter/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsHighlighted" Value="True">
                <Setter TargetName="bd" Property="Background" Value="#0E0E13"/>
              </Trigger>
              <Trigger Property="IsSelected" Value="True">
                <Setter TargetName="bd" Property="Background" Value="#1A1726"/>
                <Setter Property="Foreground" Value="#B9A8FF"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style TargetType="CheckBox">
      <Setter Property="Foreground" Value="#EEF1FC"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="FocusVisualStyle" Value="{StaticResource FocusRing}"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="CheckBox">
            <StackPanel Orientation="Horizontal" Background="Transparent">
              <Border x:Name="box" Width="18" Height="18" CornerRadius="4" Background="#0E0E12"
                      BorderBrush="#262A36" BorderThickness="1.4" VerticalAlignment="Center">
                <Path x:Name="check" Data="M 3.5 9 L 7 12.5 L 13.5 4.5" Stroke="#0C0C10" StrokeThickness="2"
                      Visibility="Collapsed" HorizontalAlignment="Center" VerticalAlignment="Center"
                      Stretch="None"/>
              </Border>
              <ContentPresenter Margin="9,0,0,0" VerticalAlignment="Center" RecognizesAccessKey="True"/>
            </StackPanel>
            <ControlTemplate.Triggers>
              <Trigger Property="IsChecked" Value="True">
                <Setter TargetName="box" Property="Background" Value="#DBE3FB"/>
                <Setter TargetName="box" Property="BorderBrush" Value="#DBE3FB"/>
                <Setter TargetName="check" Property="Visibility" Value="Visible"/>
              </Trigger>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="box" Property="BorderBrush" Value="#DBE3FB"/>
              </Trigger>
              <Trigger Property="IsEnabled" Value="False">
                <Setter Property="Opacity" Value="0.55"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style TargetType="ToolTip">
      <Setter Property="Background" Value="#0C0C10"/>
      <Setter Property="Foreground" Value="#EEF1FC"/>
      <Setter Property="BorderBrush" Value="#262A36"/>
      <Setter Property="BorderThickness" Value="1"/>
      <Setter Property="Padding" Value="10,8"/>
      <Setter Property="MaxWidth" Value="420"/>
      <Setter Property="HasDropShadow" Value="False"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="ToolTip">
            <Border Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}"
                    BorderThickness="1" CornerRadius="5" Padding="{TemplateBinding Padding}">
              <ContentPresenter/>
            </Border>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style TargetType="TextBox">
      <Setter Property="Foreground" Value="#EEF1FC"/>
      <Setter Property="Background" Value="Transparent"/>
      <Setter Property="BorderThickness" Value="0"/>
      <Setter Property="CaretBrush" Value="#EEF1FC"/>
      <Setter Property="SelectionBrush" Value="#DBE3FB"/>
      <Setter Property="FocusVisualStyle" Value="{x:Null}"/>
    </Style>
    <Style TargetType="ProgressBar">
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="ProgressBar">
            <Grid>
              <Border Background="#1B1B20" CornerRadius="4"/>
              <Border x:Name="PART_Indicator" Background="#DBE3FB" CornerRadius="4" HorizontalAlignment="Left"/>
            </Grid>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
  </Window.Resources>
  <Grid>
    <Grid.RowDefinitions>
      <RowDefinition Height="62"/>
      <RowDefinition Height="Auto"/>
      <RowDefinition Height="*"/>
    </Grid.RowDefinitions>
    <Border Grid.Row="0" Background="#0A0A0C" BorderBrush="#1B1B20" BorderThickness="0,0,1,1">
      <Grid Margin="20,0">
        <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
          <Button x:Name="btnHeaderLogo" Background="Transparent" BorderThickness="0" Padding="0" Cursor="Hand" ToolTip="Back to the welcome screen" VerticalAlignment="Center">
            <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
              <Grid Width="18" Height="18" VerticalAlignment="Center">
                <Polygon Points="9,0 18,9 9,18 0,9" Fill="#DBE3FB"/>
                <Polygon Points="9,4 14,9 9,14 4,9" Fill="#0A0A0C"/>
              </Grid>
              <TextBlock Text="ONYX" FontSize="18" FontWeight="Bold" Foreground="#EEF1FC" Margin="9,0,0,0" VerticalAlignment="Center"/>
            </StackPanel>
          </Button>
          <TextBlock Text="system optimiser" FontSize="12" Foreground="#565C76" VerticalAlignment="Center" Margin="10,0,0,0"/>
          <Border Background="#0C0C10" BorderBrush="#1B1B20" BorderThickness="1" CornerRadius="4" Margin="18,0,0,0" Padding="10,4">
            <TextBlock x:Name="txtHeaderSys" FontSize="11.5" Foreground="#878DAB" VerticalAlignment="Center"/>
          </Border>
        </StackPanel>
        <StackPanel Orientation="Horizontal" HorizontalAlignment="Right" VerticalAlignment="Center">
          <Border x:Name="bdTopUser" Background="#0C0C10" BorderBrush="#1B1B20" BorderThickness="1" CornerRadius="4" Padding="10,4" Margin="0,0,8,0" Visibility="Collapsed">
            <TextBlock x:Name="txtTopUser" FontSize="11.5" Foreground="#CDD4EE" VerticalAlignment="Center"/>
          </Border>
          <Border x:Name="bdBusyChip" Background="#241E12" BorderBrush="#FBBF24" BorderThickness="1" CornerRadius="4" Padding="10,4" Margin="0,0,8,0" Visibility="Collapsed" VerticalAlignment="Center">
            <TextBlock x:Name="txtBusyChip" Text="working..." FontSize="11.5" FontWeight="SemiBold" Foreground="#FBBF24" VerticalAlignment="Center"/>
          </Border>
          <Border x:Name="bdAdmin" Background="#0C0C10" BorderBrush="#1B1B20" BorderThickness="1" CornerRadius="4" Padding="10,4" VerticalAlignment="Center" ToolTip="Running with administrator rights">
            <StackPanel Orientation="Horizontal">
              <Ellipse x:Name="dotAdmin" Width="6" Height="6" Fill="#4ADE80" VerticalAlignment="Center" Margin="0,0,7,0"/>
              <TextBlock x:Name="txtAdmin" Text="Admin" FontSize="11.5" FontWeight="SemiBold" Foreground="#CDD4EE" VerticalAlignment="Center"/>
            </StackPanel>
          </Border>
        </StackPanel>
      </Grid>
    </Border>
    <Border Grid.Row="1" Height="0"/>
    <Grid Grid.Row="2">
      <Grid.ColumnDefinitions>
        <ColumnDefinition Width="0"/>
        <ColumnDefinition Width="*"/>
      </Grid.ColumnDefinitions>
      <Border Grid.Column="0" Background="#0A0A0C" BorderBrush="#1B1B20" BorderThickness="0,0,1,0" Visibility="Collapsed">
        <StackPanel Margin="0,14,0,0">
          <TextBlock Text="OVERVIEW" Foreground="#565C76" FontSize="10" FontWeight="Bold" Margin="22,0,0,8"/>
          <Button x:Name="sbNavHome" Style="{StaticResource NavBtn}" AutomationProperties.Name="Home">
            <StackPanel Orientation="Horizontal"><TextBlock Text="&#xE80F;" FontFamily="Segoe MDL2 Assets" FontSize="14" Margin="0,0,10,0" VerticalAlignment="Center"/><TextBlock Text="Home" VerticalAlignment="Center"/></StackPanel>
          </Button>
          <TextBlock Text="OPTIMISE" Foreground="#565C76" FontSize="10" FontWeight="Bold" Margin="22,18,0,8"/>
          <Button x:Name="sbNavTweaks" Style="{StaticResource NavBtn}" AutomationProperties.Name="Optimisations">
            <StackPanel Orientation="Horizontal"><TextBlock Text="&#xE9E9;" FontFamily="Segoe MDL2 Assets" FontSize="14" Margin="0,0,10,0" VerticalAlignment="Center"/><TextBlock Text="Optimisations" VerticalAlignment="Center"/></StackPanel>
          </Button>
          <Button x:Name="sbNavGames" Style="{StaticResource NavBtn}" AutomationProperties.Name="Game Profiles">
            <StackPanel Orientation="Horizontal"><TextBlock Text="&#xE7FC;" FontFamily="Segoe MDL2 Assets" FontSize="14" Margin="0,0,10,0" VerticalAlignment="Center"/><TextBlock Text="Game Profiles" VerticalAlignment="Center"/></StackPanel>
          </Button>
          <Button x:Name="sbNavBios" Style="{StaticResource NavBtn}" AutomationProperties.Name="BIOS Advisor">
            <StackPanel Orientation="Horizontal"><TextBlock Text="&#xE950;" FontFamily="Segoe MDL2 Assets" FontSize="14" Margin="0,0,10,0" VerticalAlignment="Center"/><TextBlock Text="BIOS Advisor" VerticalAlignment="Center"/></StackPanel>
          </Button>
          <TextBlock Text="CLEANUP" Foreground="#565C76" FontSize="10" FontWeight="Bold" Margin="22,18,0,8"/>
          <Button x:Name="sbNavJunk" Style="{StaticResource NavBtn}" AutomationProperties.Name="Storage">
            <StackPanel Orientation="Horizontal"><TextBlock Text="&#xE74D;" FontFamily="Segoe MDL2 Assets" FontSize="14" Margin="0,0,10,0" VerticalAlignment="Center"/><TextBlock Text="Storage" VerticalAlignment="Center"/></StackPanel>
          </Button>
          <Button x:Name="sbNavApps" Style="{StaticResource NavBtn}" AutomationProperties.Name="App Remover">
            <StackPanel Orientation="Horizontal"><TextBlock Text="&#xE71D;" FontFamily="Segoe MDL2 Assets" FontSize="14" Margin="0,0,10,0" VerticalAlignment="Center"/><TextBlock Text="App Remover" VerticalAlignment="Center"/></StackPanel>
          </Button>
          <Button x:Name="sbNavStore" Style="{StaticResource NavBtn}" AutomationProperties.Name="App Store">
            <StackPanel Orientation="Horizontal"><TextBlock Text="&#xE719;" FontFamily="Segoe MDL2 Assets" FontSize="14" Margin="0,0,10,0" VerticalAlignment="Center"/><TextBlock Text="App Store" VerticalAlignment="Center"/></StackPanel>
          </Button>
          <TextBlock Text="TOOLS" Foreground="#565C76" FontSize="10" FontWeight="Bold" Margin="22,18,0,8"/>
          <Button x:Name="sbNavTools" Style="{StaticResource NavBtn}" AutomationProperties.Name="External Tools">
            <StackPanel Orientation="Horizontal"><TextBlock Text="&#xE90F;" FontFamily="Segoe MDL2 Assets" FontSize="14" Margin="0,0,10,0" VerticalAlignment="Center"/><TextBlock Text="External Tools" VerticalAlignment="Center"/></StackPanel>
          </Button>
          <Button x:Name="sbNavDesign" Style="{StaticResource NavBtn}" AutomationProperties.Name="Design Studio">
            <StackPanel Orientation="Horizontal"><TextBlock Text="&#xE790;" FontFamily="Segoe MDL2 Assets" FontSize="14" Margin="0,0,10,0" VerticalAlignment="Center"/><TextBlock Text="Design Studio" VerticalAlignment="Center"/></StackPanel>
          </Button>
          <Button x:Name="sbNavLog" Style="{StaticResource NavBtn}" AutomationProperties.Name="Log / Revert">
            <StackPanel Orientation="Horizontal"><TextBlock Text="&#xE7C3;" FontFamily="Segoe MDL2 Assets" FontSize="14" Margin="0,0,10,0" VerticalAlignment="Center"/><TextBlock Text="Log / Revert" VerticalAlignment="Center"/></StackPanel>
          </Button>
          <TextBlock Text="SESSION" Foreground="#565C76" FontSize="10" FontWeight="Bold" Margin="22,26,0,6"/>
          <Border Background="#0C0C10" BorderBrush="#1B1B20" BorderThickness="1" CornerRadius="5" Margin="16,0,16,8" Padding="12,11">
            <StackPanel>
              <TextBlock x:Name="txtApplied" Text="applied 0" Foreground="#4ADE80" FontSize="11.5" Margin="4,0,0,4"/>
              <TextBlock x:Name="txtStaged" Text="staged 0" Foreground="#FBBF24" FontSize="11.5" Margin="4,0,0,0"/>
            </StackPanel>
          </Border>

        </StackPanel>
      </Border>
      <Grid Grid.Column="1" Margin="28,22,28,78" x:Name="contentHost">
        <!-- HOME -->
        <Grid x:Name="pageHome">
          <Grid.RowDefinitions>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="*"/>
          </Grid.RowDefinitions>
          <Grid>
            <Grid.ColumnDefinitions>
              <ColumnDefinition Width="*"/>
              <ColumnDefinition Width="16"/>
              <ColumnDefinition Width="380"/>
            </Grid.ColumnDefinitions>
            <Border Style="{StaticResource Card}" Padding="24,20">
              <StackPanel VerticalAlignment="Center">
                <TextBlock Text="RECOMMENDED SETUP" Style="{StaticResource SectionLabel}"/>
                <TextBlock Text="Tune this PC in one click" Style="{StaticResource PageTitle}"/>
                <TextBlock Style="{StaticResource PageSub}" Margin="0,6,0,0" MaxWidth="620" Text="Turns off startup apps, then applies the Safe essentials with live progress. Debloat, services and customisation stay opt-in on Optimisations."/>
                <StackPanel Orientation="Horizontal" Margin="0,18,0,0">
                  <Button x:Name="btnRecommended" Style="{StaticResource AccentBtn}" Content="Apply recommended" FontSize="13.5" Padding="20,10"/>
                  <Button x:Name="btnLaptopRecommended" Style="{StaticResource GhostBtn}" Content="Laptop version" FontSize="12.5" Padding="16,9" Margin="10,0,0,0" ToolTip="Same run without the heat and battery-hostile tweaks (CPU min state, idle disable, power throttling off). Use this on notebooks."/>
                </StackPanel>
                <TextBlock x:Name="txtRecCount" FontSize="12" Foreground="#878DAB" Margin="0,12,0,0" TextWrapping="Wrap"/>
              </StackPanel>
            </Border>
            <Border Grid.Column="2" Style="{StaticResource Card}" Padding="20,18">
              <StackPanel x:Name="homeMonHost">
                <TextBlock Text="LIVE SYSTEM" Style="{StaticResource SectionLabel}"/>
              </StackPanel>
            </Border>
          </Grid>
          <Border Grid.Row="1" x:Name="ossCard" Style="{StaticResource Card}" Padding="24,18" Margin="0,16,0,0">
            <Grid>
              <Grid.ColumnDefinitions>
                <ColumnDefinition Width="*"/>
                <ColumnDefinition Width="Auto"/>
              </Grid.ColumnDefinitions>
              <StackPanel Margin="0,0,24,0">
                <StackPanel Orientation="Horizontal">
                  <TextBlock Text="Free and open source" FontSize="15" FontWeight="SemiBold" Foreground="#EEF1FC" VerticalAlignment="Center"/>
                  <Border Background="#1B1B20" CornerRadius="4" Padding="7,2" Margin="10,0,0,0" VerticalAlignment="Center">
                    <TextBlock Text="MIT LICENCE" FontSize="10" FontWeight="Bold" Foreground="#CDD4EE"/>
                  </Border>
                </StackPanel>
                <TextBlock Text="Every tweak, module and payload ONYX runs is in the public repository - read exactly what a switch does before you flip it." FontSize="12" Foreground="#878DAB" Margin="0,8,0,0" TextWrapping="Wrap"/>
              </StackPanel>
              <StackPanel Grid.Column="1" Orientation="Horizontal" VerticalAlignment="Center">
                <Button x:Name="btnOssSource" Style="{StaticResource AccentBtn}" Content="View source" FontSize="12.5" Padding="16,8"/>
                <Button x:Name="btnOssIssue" Content="Report an issue" Style="{StaticResource GhostBtn}" FontSize="12" Padding="12,6" Margin="8,0,0,0"/>
              </StackPanel>
            </Grid>
          </Border>
          <StackPanel Grid.Row="2" Orientation="Horizontal" Margin="0,26,0,12">
            <TextBlock Text="Quick presets" FontSize="15" FontWeight="SemiBold" Foreground="#EEF1FC" VerticalAlignment="Bottom"/>
            <TextBlock Text="Stages a focused set on Optimisations - review it, then run." FontSize="12" Foreground="#6F7590" Margin="12,0,0,1" VerticalAlignment="Bottom"/>
          </StackPanel>
          <ScrollViewer Grid.Row="3" VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled">
            <WrapPanel x:Name="pnlPresets"/>
          </ScrollViewer>
        </Grid>
        <!-- OPTIMISATIONS -->
        <Grid x:Name="pageTweaks" Visibility="Collapsed">
          <Grid.RowDefinitions>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="*"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
          </Grid.RowDefinitions>
          <StackPanel>
          <TextBlock Text="Optimisations" Style="{StaticResource PageTitle}"/>
          <TextBlock Text="Every tweak matched to this PC. Flip a switch to apply it now, or stage a batch and run it with progress." Style="{StaticResource PageSub}"/>
          <Grid Margin="0,16,0,0">
            <Grid.ColumnDefinitions>
              <ColumnDefinition Width="*"/>
              <ColumnDefinition Width="Auto"/>
              <ColumnDefinition Width="Auto"/>
              <ColumnDefinition Width="Auto"/>
            </Grid.ColumnDefinitions>
            <Border Style="{StaticResource FieldShell}" Height="36">
              <Grid>
                <TextBlock Text="&#xE721;" FontFamily="Segoe MDL2 Assets" FontSize="13" Foreground="#6F7590" VerticalAlignment="Center" Margin="12,0,0,0" IsHitTestVisible="False"/>
                <TextBlock x:Name="txtSearchHint" Text="Search tweaks, categories or registry names" Foreground="#565C76" FontSize="13" VerticalAlignment="Center" Margin="36,0,0,0" IsHitTestVisible="False"/>
                <TextBox x:Name="txtSearch" Background="Transparent" Foreground="#EEF1FC" BorderThickness="0" Height="34" VerticalContentAlignment="Center" FontSize="13" Margin="33,0,34,0" AutomationProperties.Name="Search tweaks"/>
                <TextBlock x:Name="txtSearchClear" Text="&#xE711;" FontFamily="Segoe MDL2 Assets" FontSize="11" Foreground="#878DAB" Cursor="Hand" HorizontalAlignment="Right" VerticalAlignment="Center" Margin="0,0,13,0" Visibility="Collapsed" ToolTip="Clear search"/>
              </Grid>
            </Border>
            <ComboBox x:Name="cmbCat" Grid.Column="1" Width="200" Height="36" VerticalContentAlignment="Center" FontSize="13" Margin="10,0,0,0" SelectedIndex="0" ToolTip="Filter by category" AutomationProperties.Name="Category filter"/>
            <ComboBox x:Name="cmbQuick" Grid.Column="2" Width="168" Height="36" VerticalContentAlignment="Center" FontSize="13" Margin="10,0,0,0" SelectedIndex="0" ToolTip="Stage a whole risk tier in one go" AutomationProperties.Name="Quick stage">
              <ComboBoxItem Content="Quick stage..."/>
              <ComboBoxItem Content="Stage all Safe"/>
              <ComboBoxItem Content="Stage all Medium"/>
              <ComboBoxItem Content="Stage all Risky"/>
              <ComboBoxItem Content="Stage everything"/>
              <ComboBoxItem Content="Clear staged"/>
            </ComboBox>
            <Button Grid.Column="3" x:Name="btnRun" Style="{StaticResource AccentBtn}" Content="Run staged" Padding="18,9" Margin="10,0,0,0" IsEnabled="False"/>
          </Grid>
          <StackPanel Orientation="Horizontal" Margin="0,12,0,0">
            <Border Background="#0C0C10" BorderBrush="#1B1B20" BorderThickness="1" CornerRadius="5" Padding="9,3" VerticalAlignment="Center">
              <StackPanel Orientation="Horizontal"><Ellipse Width="6" Height="6" Fill="#4ADE80" VerticalAlignment="Center" Margin="0,0,6,0"/><TextBlock x:Name="txtSafeCount" FontSize="11.5" Foreground="#CDD4EE"/></StackPanel>
            </Border>
            <Border Background="#0C0C10" BorderBrush="#1B1B20" BorderThickness="1" CornerRadius="5" Padding="9,3" Margin="6,0,0,0" VerticalAlignment="Center">
              <StackPanel Orientation="Horizontal"><Ellipse Width="6" Height="6" Fill="#FBBF24" VerticalAlignment="Center" Margin="0,0,6,0"/><TextBlock x:Name="txtMedCount" FontSize="11.5" Foreground="#CDD4EE"/></StackPanel>
            </Border>
            <Border Background="#0C0C10" BorderBrush="#1B1B20" BorderThickness="1" CornerRadius="5" Padding="9,3" Margin="6,0,0,0" VerticalAlignment="Center">
              <StackPanel Orientation="Horizontal"><Ellipse Width="6" Height="6" Fill="#F87171" VerticalAlignment="Center" Margin="0,0,6,0"/><TextBlock x:Name="txtRiskCount" FontSize="11.5" Foreground="#CDD4EE"/></StackPanel>
            </Border>
            <TextBlock x:Name="txtApplyInfo" VerticalAlignment="Center" Margin="14,0,0,0" FontSize="12" Foreground="#6F7590"/>
          </StackPanel>
          </StackPanel>
          <Border Grid.Row="1" Background="#1A1726" BorderBrush="#3B3360" BorderThickness="1" CornerRadius="7" Padding="12,8" Margin="0,12,0,0" x:Name="bdStagedInfo" Visibility="Collapsed">
            <TextBlock x:Name="txtStagedInfo" Foreground="#D9D0FF" FontSize="12" TextWrapping="Wrap"/>
          </Border>
          <ScrollViewer Grid.Row="2" VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled" Margin="0,14,0,0" x:Name="scvTweaks">
            <WrapPanel x:Name="pnlTweaks"/>
          </ScrollViewer>
          <Border x:Name="bdProgress" Grid.Row="3" Style="{StaticResource Card}" Visibility="Collapsed" Margin="0,10,0,0" Padding="14,10">
            <StackPanel>
              <Grid Margin="0,0,0,7">
                <TextBlock x:Name="txtProgTitle" Text="Applying..." FontWeight="Bold" FontSize="13.5" Foreground="#EEF1FC"/>
                <TextBlock x:Name="txtProgEta" Text="ETA --" HorizontalAlignment="Right" Foreground="#DBE3FB" FontWeight="Bold" FontSize="13.5"/>
              </Grid>
              <ProgressBar x:Name="pbApply" Height="12" Minimum="0" Maximum="100"/>
              <TextBlock x:Name="txtProgCurrent" Text="" Margin="0,7,0,0" FontSize="11.5" Foreground="#878DAB"/>
            </StackPanel>
          </Border>
          <StackPanel Grid.Row="4" Orientation="Horizontal" Margin="0,10,0,0" x:Name="rowBottom">
            <Button x:Name="btnStageView" Style="{StaticResource GhostBtn}" Content="Stage all in view" ToolTip="Stage every unlocked tweak that is not applied yet"/>
            <Button x:Name="btnClearStaged" Style="{StaticResource GhostBtn}" Content="Clear staged" Margin="8,0,0,0"/>
          </StackPanel>
        </Grid>
        <!-- STORAGE HUB -->
        <Grid x:Name="pageJunk" Visibility="Collapsed">
          <Grid.RowDefinitions>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="*"/>
            <RowDefinition Height="150"/>
          </Grid.RowDefinitions>
          <StackPanel>
            <TextBlock Text="Storage" Style="{StaticResource PageTitle}"/>
            <TextBlock Text="Cleanup, analysis and privacy tools in one place. Every scan runs first - nothing is removed until you confirm." Style="{StaticResource PageSub}"/>
            <TextBlock x:Name="txtStRecovered" Text="" FontSize="12" Foreground="#4ADE80" Margin="0,2,0,0"/>
          </StackPanel>
          <StackPanel x:Name="pnlStorageTabs" Orientation="Horizontal" Margin="0,12,0,0" Grid.Row="1"/>
          <Grid Grid.Row="2" Margin="0,10,0,0">
            <Grid x:Name="stPanelDeep">
              <Grid.RowDefinitions>
                <RowDefinition Height="Auto"/>
                <RowDefinition Height="*"/>
              </Grid.RowDefinitions>
              <StackPanel Orientation="Horizontal">
                <Button x:Name="btnJunkScan" Style="{StaticResource GhostBtn}" Content="Scan sizes"/>
                <Button x:Name="btnJunkSafe" Style="{StaticResource GhostBtn}" Content="Select safe items" Margin="8,0,0,0"/>
                <Button x:Name="btnJunkNone" Style="{StaticResource GhostBtn}" Content="Clear selection" Margin="8,0,0,0"/>
                <Button x:Name="btnJunkClean" Style="{StaticResource AccentBtn}" Content="CLEAN SELECTED" Margin="10,0,0,0"/>
                <TextBlock x:Name="txtJunkTotal" VerticalAlignment="Center" Margin="16,0,0,0" Foreground="#DBE3FB" FontSize="13" FontWeight="SemiBold"/>
              </StackPanel>
              <ScrollViewer Grid.Row="1" VerticalScrollBarVisibility="Auto" Margin="0,10,0,0">
                <StackPanel x:Name="pnlJunk"/>
              </ScrollViewer>
            </Grid>
            <Grid x:Name="stPanelPrivacy" Visibility="Collapsed"/>
            <Grid x:Name="stPanelLarge" Visibility="Collapsed"/>
            <Grid x:Name="stPanelDup" Visibility="Collapsed"/>
            <Grid x:Name="stPanelAnalyzer" Visibility="Collapsed"/>
            <Grid x:Name="stPanelProjects" Visibility="Collapsed"/>
            <Grid x:Name="stPanelStartup" Visibility="Collapsed"/>
            <Grid x:Name="stPanelMaint" Visibility="Collapsed"/>
            <Grid x:Name="stPanelHistory" Visibility="Collapsed"/>
          </Grid>
          <Border Grid.Row="3" x:Name="bdJunkLog" Style="{StaticResource Card}" Margin="0,10,0,0" Background="#0A0A0C" Padding="12,10">
            <TextBox x:Name="txtJunkLog" Background="Transparent" Foreground="#878DAB" BorderThickness="0" IsReadOnly="True"
                     VerticalScrollBarVisibility="Auto" TextWrapping="Wrap" FontFamily="Consolas" FontSize="11.5"/>
          </Border>
        </Grid>
        <!-- APP REMOVER -->
        <Grid x:Name="pageApps" Visibility="Collapsed">
          <Grid.RowDefinitions>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="*"/>
            <RowDefinition Height="Auto"/>
          </Grid.RowDefinitions>
          <StackPanel>
            <TextBlock Text="App Remover" Style="{StaticResource PageTitle}"/>
            <TextBlock Text="Scan installed programs and Store apps, then remove what you do not want. Check the risk badge on each row first." Style="{StaticResource PageSub}"/>
            <StackPanel Orientation="Horizontal" Margin="0,16,0,0">
              <Button x:Name="btnAppScan" Style="{StaticResource AccentBtn}" Content="Scan installed apps" Padding="16,8"/>
              <CheckBox x:Name="chkTraces" Content="Also remove traces (registry, folders, run keys, services, tasks)" VerticalAlignment="Center" Margin="14,0,0,0"/>
              <TextBlock x:Name="txtAppInfo" VerticalAlignment="Center" Margin="14,0,0,0" Foreground="#878DAB"/>
            </StackPanel>
          </StackPanel>
          <ScrollViewer Grid.Row="1" VerticalScrollBarVisibility="Auto" Margin="0,10,0,0">
            <StackPanel x:Name="pnlApps"/>
          </ScrollViewer>
          <Button x:Name="btnAppRemove" Grid.Row="2" Style="{StaticResource GhostBtn}" Content="Remove selected" HorizontalAlignment="Left" Margin="0,10,0,0" Padding="16,8"/>
        </Grid>
        <!-- APP STORE -->
        <Grid x:Name="pageStore" Visibility="Collapsed">
          <Grid.RowDefinitions>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="*"/>
          </Grid.RowDefinitions>
          <StackPanel>
            <TextBlock Text="App Store" Style="{StaticResource PageTitle}"/>
            <TextBlock Text="Install trusted apps through winget - one click per app, silent and in the background." Style="{StaticResource PageSub}"/>
          </StackPanel>
          <StackPanel Grid.Row="1" Margin="0,16,0,0">
            <Grid>
              <Grid.ColumnDefinitions>
                <ColumnDefinition Width="*"/>
                <ColumnDefinition Width="Auto"/>
              </Grid.ColumnDefinitions>
              <Border Style="{StaticResource FieldShell}" Height="36">
                <Grid>
                  <TextBlock Text="&#xE721;" FontFamily="Segoe MDL2 Assets" FontSize="13" Foreground="#6F7590" VerticalAlignment="Center" Margin="12,0,0,0" IsHitTestVisible="False"/>
                  <TextBlock x:Name="txtStoreHint" Text="Search apps" Foreground="#565C76" FontSize="13" VerticalAlignment="Center" Margin="36,0,0,0" IsHitTestVisible="False"/>
                  <TextBox x:Name="txtStoreSearch" Background="Transparent" Foreground="#EEF1FC" BorderThickness="0" Height="34" VerticalContentAlignment="Center" FontSize="13" Margin="33,0,34,0" AutomationProperties.Name="Search apps"/>
                  <TextBlock x:Name="txtStoreClear" Text="&#xE711;" FontFamily="Segoe MDL2 Assets" FontSize="11" Foreground="#878DAB" Cursor="Hand" HorizontalAlignment="Right" VerticalAlignment="Center" Margin="0,0,13,0" Visibility="Collapsed" ToolTip="Clear search"/>
                </Grid>
              </Border>
              <TextBlock x:Name="txtStoreCount" Grid.Column="1" VerticalAlignment="Center" Margin="14,0,0,0" Foreground="#6F7590" FontSize="12"/>
            </Grid>
            <WrapPanel x:Name="pnlStoreCats" Margin="0,12,0,0"/>
          </StackPanel>
          <ScrollViewer Grid.Row="2" VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled" Margin="0,6,0,0" x:Name="scvStore">
            <WrapPanel x:Name="pnlStore"/>
          </ScrollViewer>
        </Grid>
        <!-- GAMES -->
        <Grid x:Name="pageGames" Visibility="Collapsed">
          <Grid.RowDefinitions>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="*"/>
            <RowDefinition Height="Auto"/>
          </Grid.RowDefinitions>
          <StackPanel>
            <TextBlock Text="Game Profiles" Style="{StaticResource PageTitle}"/>
            <TextBlock Text="Per-game tweaks matched to your hardware. Pick a game, then flip a switch to apply - flip it back to revert." Style="{StaticResource PageSub}"/>
            <WrapPanel x:Name="pnlGameChips" Margin="0,16,0,0"/>
            <TextBlock x:Name="txtGameInfo" FontSize="12" Foreground="#6F7590" Margin="0,4,0,0" TextWrapping="Wrap"/>
          </StackPanel>
          <ScrollViewer Grid.Row="1" VerticalScrollBarVisibility="Auto" Margin="0,4,0,0">
            <WrapPanel x:Name="pnlGame" Margin="0,10,0,0"/>
          </ScrollViewer>
          <Button x:Name="btnGameApply" Grid.Row="2" Style="{StaticResource GhostBtn}" Content="Save session manifest" HorizontalAlignment="Left" Margin="0,10,0,0"/>
        </Grid>
        <!-- TOOLS -->
        <Grid x:Name="pageTools" Visibility="Collapsed">
          <Grid.RowDefinitions>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="*"/>
          </Grid.RowDefinitions>
          <StackPanel>
            <TextBlock Text="External Tools" Style="{StaticResource PageTitle}"/>
            <TextBlock Text="Standalone utilities that run outside the switch system. Some change protection settings - read the card before you run it." Style="{StaticResource PageSub}"/>
          </StackPanel>
          <ScrollViewer Grid.Row="1" VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled" Margin="0,16,0,0">
            <WrapPanel x:Name="pnlTools"/>
          </ScrollViewer>
        </Grid>
        <!-- DESIGN -->
        <Grid x:Name="pageDesign" Visibility="Collapsed">
          <Grid.RowDefinitions>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="*"/>
          </Grid.RowDefinitions>
          <StackPanel>
            <TextBlock Text="Design Studio" Style="{StaticResource PageTitle}"/>
            <TextBlock Text="Ad-free Spotify, a dock, live wallpapers and desktop widgets. Run a card and follow its installer window." Style="{StaticResource PageSub}"/>
          </StackPanel>
          <ScrollViewer Grid.Row="1" VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled" Margin="0,16,0,0">
            <StackPanel>
              <TextBlock Text="INSTALLERS" Style="{StaticResource SectionLabel}"/>
              <WrapPanel x:Name="pnlDesign"/>
              <TextBlock Text="DESKTOP CLEANUP  -  SWITCHABLE, REVERSIBLE (RESTART EXPLORER AFTER)" Style="{StaticResource SectionLabel}" Margin="0,12,0,8"/>
              <WrapPanel x:Name="pnlDesignSwitch" Margin="0,0,0,10"/>
            </StackPanel>
          </ScrollViewer>
        </Grid>
        <!-- BIOS -->
        <Grid x:Name="pageBios" Visibility="Collapsed">
          <Grid.RowDefinitions>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="*"/>
          </Grid.RowDefinitions>
          <StackPanel>
            <TextBlock Text="BIOS Advisor" Style="{StaticResource PageTitle}"/>
            <TextBlock x:Name="txtBiosInfo" Style="{StaticResource PageSub}" MaxWidth="1100"/>
          </StackPanel>
          <ScrollViewer Grid.Row="1" VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled" Margin="0,6,0,0">
            <StackPanel x:Name="pnlBios"/>
          </ScrollViewer>
        </Grid>
        <!-- LOG -->
        <Grid x:Name="pageLog" Visibility="Collapsed">
          <Grid.RowDefinitions>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="*"/>
          </Grid.RowDefinitions>
          <StackPanel>
            <TextBlock Text="Log &amp; Revert" Style="{StaticResource PageTitle}"/>
            <TextBlock Text="Every apply, revert and tool run in this session. Roll changes back from here." Style="{StaticResource PageSub}"/>
            <StackPanel Orientation="Horizontal" Margin="0,16,0,0">
              <Button x:Name="btnRevertLast" Style="{StaticResource GhostBtn}" Content="Revert last applied"/>
              <Button x:Name="btnRevertAll" Style="{StaticResource GhostBtn}" Content="Revert everything this session" Margin="8,0,0,0"/>
              <Button x:Name="btnCopyLog" Style="{StaticResource GhostBtn}" Content="Copy log" Margin="8,0,0,0"/>
            </StackPanel>
          </StackPanel>
          <Border Grid.Row="1" Style="{StaticResource Card}" Margin="0,14,0,0" Background="#08080A" Padding="16,14">
            <TextBox x:Name="txtLog" Background="Transparent" Foreground="#CDD4EE" BorderThickness="0" IsReadOnly="True"
                     VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Auto" FontFamily="Consolas" FontSize="12"/>
          </Border>
        </Grid>
      <Grid x:Name="pageNet" Visibility="Collapsed"/>
      <Grid x:Name="pageAI" Visibility="Collapsed"/>
      </Grid>
    </Grid>
    <Grid x:Name="welcomeLayer" Grid.RowSpan="3" Panel.ZIndex="90" Visibility="Collapsed">
      <Grid.Background>
        <RadialGradientBrush Center="0.5,1.04" GradientOrigin="0.5,1.04" RadiusX="0.75" RadiusY="1.0">
          <GradientStop Color="#1C1C22" Offset="0"/>
          <GradientStop Color="#0E0E12" Offset="0.45"/>
          <GradientStop Color="#0A0A0C" Offset="1"/>
        </RadialGradientBrush>
      </Grid.Background>
      <Grid.RowDefinitions>
        <RowDefinition Height="62"/>
        <RowDefinition Height="*"/>
      </Grid.RowDefinitions>
      <Border x:Name="welcomeGlow" Width="1400" Height="680" Grid.RowSpan="2" IsHitTestVisible="False" HorizontalAlignment="Center" VerticalAlignment="Bottom" Margin="0,0,0,-240">
        <Border.Background>
          <RadialGradientBrush Center="0.5,0.5" GradientOrigin="0.5,0.5" RadiusX="0.5" RadiusY="0.5">
            <GradientStop Color="#50FFFFFF" Offset="0"/>
            <GradientStop Color="#28FFFFFF" Offset="0.45"/>
            <GradientStop Color="#00FFFFFF" Offset="1"/>
          </RadialGradientBrush>
        </Border.Background>
      </Border>
      <Grid x:Name="welcomeLine" Height="3" Grid.RowSpan="2" VerticalAlignment="Top" ClipToBounds="True">
        <Border Background="#1B1B21"/>
        <Border x:Name="welcomeShine" Width="220" HorizontalAlignment="Left">
          <Border.Background>
            <LinearGradientBrush StartPoint="0,0" EndPoint="1,0">
              <GradientStop Color="#00DBE3FB" Offset="0"/>
              <GradientStop Color="#FFDBE3FB" Offset="0.5"/>
              <GradientStop Color="#00DBE3FB" Offset="1"/>
            </LinearGradientBrush>
          </Border.Background>
          <Border.RenderTransform><TranslateTransform X="-220"/></Border.RenderTransform>
        </Border>
      </Grid>
      <Grid Grid.Row="0" Margin="20,0">
        <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
          <Grid Width="18" Height="18" VerticalAlignment="Center">
            <Polygon Points="9,0 18,9 9,18 0,9" Fill="#DBE3FB"/>
            <Polygon Points="9,4 14,9 9,14 4,9" Fill="#0A0A0C"/>
          </Grid>
          <TextBlock Text="ONYX" FontSize="18" FontWeight="Bold" Foreground="#EEF1FC" Margin="9,0,0,0" VerticalAlignment="Center"/>
        </StackPanel>
        <StackPanel Orientation="Horizontal" HorizontalAlignment="Right" VerticalAlignment="Center">
          <TextBlock Text="v6.6" FontSize="12" Foreground="#878DAB" VerticalAlignment="Center"/>
          <Border Background="Transparent" BorderBrush="#2A2A31" BorderThickness="1" CornerRadius="4" Padding="10,3" Margin="10,0,0,0">
            <TextBlock Text="OPEN SOURCE" FontSize="10" FontWeight="Bold" Foreground="#878DAB" VerticalAlignment="Center"/>
          </Border>
        </StackPanel>
      </Grid>
      <StackPanel Grid.Row="1" VerticalAlignment="Center" Margin="80,0,0,32">
        <TextBlock x:Name="welcomeTitle" Text="Welcome Back," FontSize="44" FontWeight="Bold" Foreground="#EEF1FC">
          <TextBlock.Effect>
            <DropShadowEffect Color="#DBE3FB" ShadowDepth="0" BlurRadius="22" Opacity="0.28"/>
          </TextBlock.Effect>
        </TextBlock>
        <StackPanel x:Name="welcomeUserWrap" Orientation="Vertical" Margin="0,14,0,0" HorizontalAlignment="Left">
          <TextBox x:Name="txtUserName" FontSize="30" FontWeight="SemiBold" FontStyle="Italic" Foreground="#EEF1FC" Background="Transparent" BorderThickness="0" Width="420" HorizontalAlignment="Left" MaxLength="24" Padding="0" CaretBrush="#EEF1FC" IsReadOnly="True" Cursor="Hand" IsUndoEnabled="False">
            <TextBox.Effect>
              <DropShadowEffect Color="#FFFFFF" ShadowDepth="0" BlurRadius="18" Opacity="0.55"/>
            </TextBox.Effect>
          </TextBox>
        </StackPanel>
        <TextBlock x:Name="welcomeTag" Text="Free, open-source Windows optimizations for a flawless, high-framerate experience. Every change reversible." FontSize="14.5" Foreground="#878DAB" MaxWidth="560" TextWrapping="Wrap" HorizontalAlignment="Left" Margin="0,24,0,0"/>
        <StackPanel x:Name="welcomeRow" Orientation="Horizontal" HorizontalAlignment="Left" Margin="0,30,0,0">
          <Grid>
            <Border Width="196" Height="76" Background="#DBE3FB" CornerRadius="30" HorizontalAlignment="Center" VerticalAlignment="Center" IsHitTestVisible="False" Opacity="0.4">
              <Border.Effect><BlurEffect Radius="26"/></Border.Effect>
            </Border>
            <Button x:Name="btnWelcomeOpen" Style="{StaticResource AccentBtn}" FontSize="14" Padding="22,10">
              <Button.Effect>
                <DropShadowEffect Color="#DBE3FB" ShadowDepth="0" BlurRadius="34" Opacity="0.75"/>
              </Button.Effect>
              <StackPanel Orientation="Horizontal">
                <TextBlock Text="Open tweaks" VerticalAlignment="Center"/>
                <Path x:Name="welcomeArrow" Data="M5 12h14 M12 5 L19 12 L12 19" Stroke="#0A0A0C" StrokeThickness="2" StrokeStartLineCap="Round" StrokeEndLineCap="Round" StrokeLineJoin="Round" Width="16" Height="16" Stretch="Uniform" VerticalAlignment="Center" Margin="10,1,0,0"/>
              </StackPanel>
            </Button>
          </Grid>
          <Button x:Name="btnWelcomeRestore" Style="{StaticResource GhostBtn}" Content="Create restore point" FontSize="14" Padding="22,10" Margin="12,0,0,0" Background="Transparent" BorderBrush="#3A3A44" BorderThickness="1"/>
        </StackPanel>
        <TextBlock x:Name="txtWelcomeStatus" FontSize="12" Foreground="#878DAB" TextWrapping="Wrap" MaxWidth="620" HorizontalAlignment="Left" Margin="2,16,0,0"/>
      </StackPanel>
    </Grid>
    <Grid x:Name="navDockWrap" Grid.RowSpan="3" Panel.ZIndex="85" HorizontalAlignment="Center" VerticalAlignment="Bottom" Margin="0,0,0,14">
      <Border Background="#0C0C10" BorderBrush="#26262B" BorderThickness="1" CornerRadius="27" Padding="6">
        <Border.Effect><DropShadowEffect Color="#000000" ShadowDepth="0" BlurRadius="26" Opacity="0.75"/></Border.Effect>
        <StackPanel x:Name="navDockRow" Orientation="Horizontal">
          <Button x:Name="navDockLogo" Style="{StaticResource NavDockBtn}" AutomationProperties.Name="ONYX" Tag="ONYX">
            <Grid Width="18" Height="18" VerticalAlignment="Center">
              <Polygon Points="9,0 18,9 9,18 0,9" Fill="#DBE3FB"/>
              <Polygon Points="9,4 14,9 9,14 4,9" Fill="#0A0A0C"/>
            </Grid>
          </Button>
          <Button x:Name="navHome" Style="{StaticResource NavDockBtn}" AutomationProperties.Name="Home" Tag="Home"><TextBlock Text="&#x1F3E0;" FontSize="15"/></Button>
          <Button x:Name="navAI" Style="{StaticResource NavDockBtn}" AutomationProperties.Name="AI Assistant" Tag="AI Assistant"><TextBlock Text="&#x2728;" FontSize="15"/></Button>
          <Button x:Name="navTweaks" Style="{StaticResource NavDockBtn}" AutomationProperties.Name="Optimisations" Tag="Optimisations"><TextBlock Text="&#x1F680;" FontSize="15"/></Button>
          <Button x:Name="navGames" Style="{StaticResource NavDockBtn}" AutomationProperties.Name="Game Profiles" Tag="Game Profiles"><TextBlock Text="&#x1F3AE;" FontSize="15"/></Button>
          <Button x:Name="navBios" Style="{StaticResource NavDockBtn}" AutomationProperties.Name="BIOS Advisor" Tag="BIOS Advisor"><TextBlock Text="&#x1F9E9;" FontSize="15"/></Button>
          <Button x:Name="navJunk" Style="{StaticResource NavDockBtn}" AutomationProperties.Name="Storage" Tag="Storage"><TextBlock Text="&#x1F4BE;" FontSize="15"/></Button>
          <Button x:Name="navApps" Style="{StaticResource NavDockBtn}" AutomationProperties.Name="App Remover" Tag="App Remover"><TextBlock Text="&#x1F5D1;" FontSize="15"/></Button>
          <Button x:Name="navStore" Style="{StaticResource NavDockBtn}" AutomationProperties.Name="App Store" Tag="App Store"><TextBlock Text="&#x1F6D2;" FontSize="15"/></Button>
          <Button x:Name="navTools" Style="{StaticResource NavDockBtn}" AutomationProperties.Name="External Tools" Tag="External Tools"><TextBlock Text="&#x1F9F0;" FontSize="15"/></Button>
          <Button x:Name="navDesign" Style="{StaticResource NavDockBtn}" AutomationProperties.Name="Design Studio" Tag="Design Studio"><TextBlock Text="&#x1F3A8;" FontSize="15"/></Button>
          <Button x:Name="navNet" Style="{StaticResource NavDockBtn}" AutomationProperties.Name="Network" Tag="Network"><TextBlock Text="&#x1F310;" FontSize="15"/></Button>
          <Button x:Name="navLog" Style="{StaticResource NavDockBtn}" AutomationProperties.Name="Log / Revert" Tag="Log &amp; Revert"><TextBlock Text="&#x1F4DC;" FontSize="15"/></Button>
        </StackPanel>
      </Border>
    </Grid>
    <Grid x:Name="confirmLayer" Grid.RowSpan="3" Panel.ZIndex="96" Background="#B3000000" Visibility="Collapsed">
      <Border Background="#0C0C10" BorderBrush="#26262B" BorderThickness="1" CornerRadius="10" Width="460" VerticalAlignment="Center" HorizontalAlignment="Center" Padding="24">
        <Border.Effect><DropShadowEffect Color="#000000" ShadowDepth="0" BlurRadius="30" Opacity="0.85"/></Border.Effect>
        <StackPanel>
          <TextBlock x:Name="txtConfirmTitle" Text="Confirm" FontSize="16" FontWeight="Bold" Foreground="#EEF1FC"/>
          <TextBlock x:Name="txtConfirmText" Text="" FontSize="12.5" Foreground="#CDD4EE" TextWrapping="Wrap" Margin="0,10,0,0" MaxWidth="412"/>
          <StackPanel Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,18,0,0">
            <Button x:Name="btnConfirmNo" Style="{StaticResource GhostBtn}" Content="Cancel" FontSize="12.5" Padding="16,7"/>
            <Button x:Name="btnConfirmYes" Style="{StaticResource AccentBtn}" Content="Yes" FontSize="12.5" Padding="16,7" Margin="10,0,0,0"/>
          </StackPanel>
        </StackPanel>
      </Border>
    </Grid>
    <Grid x:Name="applyLayer" Grid.RowSpan="3" Panel.ZIndex="97" Background="#B3000000" Visibility="Collapsed">
      <Border Background="#0C0C10" BorderBrush="#26262B" BorderThickness="1" CornerRadius="10" Width="560" VerticalAlignment="Center" HorizontalAlignment="Center" Padding="26">
        <Border.Effect><DropShadowEffect Color="#000000" ShadowDepth="0" BlurRadius="30" Opacity="0.85"/></Border.Effect>
        <StackPanel>
          <TextBlock x:Name="apTitle" Text="Applying recommended setup" FontSize="16" FontWeight="Bold" Foreground="#EEF1FC"/>
          <TextBlock x:Name="apCurrent" Text="Preparing..." FontSize="12.5" Foreground="#CDD4EE" TextWrapping="NoWrap" TextTrimming="CharacterEllipsis" Margin="0,10,0,0"/>
          <TextBlock x:Name="apDone" Text="Done." FontSize="13.5" FontWeight="Bold" Foreground="#4ADE80" Visibility="Collapsed" Margin="0,8,0,0"/>
          <Border Width="360" Height="8" Background="#1B1B20" CornerRadius="4" HorizontalAlignment="Left" Margin="0,12,0,0">
            <Grid ClipToBounds="True">
              <Border x:Name="apBar" Width="0" Height="8" Background="#DBE3FB" CornerRadius="4" HorizontalAlignment="Left"/>
              <Border x:Name="apShine" Width="70" Height="8" HorizontalAlignment="Left">
                <Border.Background>
                  <LinearGradientBrush StartPoint="0,0" EndPoint="1,0">
                    <GradientStop Color="#00FFFFFF" Offset="0"/>
                    <GradientStop Color="#59FFFFFF" Offset="0.5"/>
                    <GradientStop Color="#00FFFFFF" Offset="1"/>
                  </LinearGradientBrush>
                </Border.Background>
                <Border.RenderTransform><TranslateTransform x:Name="apShineT" X="-70"/></Border.RenderTransform>
              </Border>
            </Grid>
          </Border>
          <TextBlock x:Name="apCount" Text="0 / 0" FontSize="11" Foreground="#565C76" Margin="0,8,0,0"/>
        </StackPanel>
      </Border>
    </Grid>
  </Grid>
</Window>
'@

$window = $null
try { $window = [Windows.Markup.XamlReader]::Parse($xaml) } catch { Write-OnyxErrorLog 'startup' $_ }
if (-not $window) {
    try { if ($script:Loader) { $script:Loader.Close() } } catch { }
    [void](Show-OnyxBootMessage ('ONYX Optimiser could not build its window on this PC.' + $script:NL + $script:NL + 'Make sure Windows Update has installed .NET Framework 4.7.2 or newer, then start ONYX again. Details: ' + $script:ErrorLogPath) 'ONYX Optimiser' 'OK' 'Error')
    exit 1
}
$script:window = $window
function Get-Control($name) { $window.FindName($name) }
# ---- last line of defence: an exception in any click/timer handler is logged and the app keeps running ----
# (without this, one throw inside a WPF event handler ends ShowDialog and the whole window disappears)
$script:UiErrCount = 0
$script:UiErrShown = $false
try {
    $window.Dispatcher.Add_UnhandledException({
        param($sender, $e)
        try {
            $e.Handled = $true
            $script:UiErrCount++
            Write-OnyxErrorLog 'ui' $e.Exception
            if ($script:UiErrCount -le 5) { try { $script:txtLog.AppendText('[error] Something went wrong (' + $e.Exception.Message + '). ONYX kept running - details in ' + $script:ErrorLogPath + "`r`n") } catch { } }
            if (-not $script:UiErrShown -and -not $script:TestMode) {
                $script:UiErrShown = $true
                [void][System.Windows.MessageBox]::Show($window, ('Something went wrong, but ONYX is still running.' + $script:NL + $script:NL + 'If something looks stuck, check the Log page or restart ONYX. Details were saved to:' + $script:NL + $script:ErrorLogPath), 'ONYX Optimiser', 'OK', 'Warning')
            }
        } catch { }
    })
} catch { }
try {
    $icoPath = Join-Path $Root 'logo.ico'
    if (Test-Path -LiteralPath $icoPath) {
        # load from a stream: a '#' or '%' in the folder name breaks a file Uri
        $icoStream = [IO.File]::OpenRead($icoPath)
        try { $window.Icon = [Windows.Media.Imaging.BitmapFrame]::Create($icoStream, [Windows.Media.Imaging.BitmapCreateOptions]::None, [Windows.Media.Imaging.BitmapCacheOption]::OnLoad) } finally { $icoStream.Dispose() }
    }
} catch { }
# ---- fit the window on small / high-DPI screens (1366x768 at 125% leaves ~1090x580 usable) ----
try {
    $wa = [System.Windows.SystemParameters]::WorkArea
    if ($wa.Width -gt 300 -and $wa.Height -gt 300) {
        $fitW = [Math]::Floor($wa.Width - 8); $fitH = [Math]::Floor($wa.Height - 8)
        if ($window.MinWidth -gt $fitW) { $window.MinWidth = [Math]::Max(640, $fitW) }
        if ($window.MinHeight -gt $fitH) { $window.MinHeight = [Math]::Max(460, $fitH) }
        if ($window.Width -gt $fitW) { $window.Width = $fitW }
        if ($window.Height -gt $fitH) { $window.Height = $fitH }
    }
} catch { }
Init-Ctls
if ($script:Loader) { Set-LoaderStage 'Building interface...' 45 }

$script:txtLog       = Get-Control 'txtLog'
$script:pnlTweaks    = Get-Control 'pnlTweaks'
$script:scvTweaks    = Get-Control 'scvTweaks'
$script:pnlJunk      = Get-Control 'pnlJunk'
$script:pnlApps      = Get-Control 'pnlApps'
$script:pnlGame      = Get-Control 'pnlGame'
$script:pnlBios = Get-Control 'pnlBios'
$script:pnlTools     = Get-Control 'pnlTools'
$script:pnlDesign    = Get-Control 'pnlDesign'
$script:pnlDesignSwitch = Get-Control 'pnlDesignSwitch'
$script:pnlStore     = Get-Control 'pnlStore'
$script:txtJunkLog   = Get-Control 'txtJunkLog'
$script:txtJunkTotal = Get-Control 'txtJunkTotal'
$script:txtApplyInfo = Get-Control 'txtApplyInfo'
$script:txtGameInfo  = Get-Control 'txtGameInfo'
$script:txtAppInfo   = Get-Control 'txtAppInfo'
$script:txtBiosInfo  = Get-Control 'txtBiosInfo'
$script:txtSearch    = Get-Control 'txtSearch'
$script:cmbQuick     = Get-Control 'cmbQuick'
$script:txtRecCount  = Get-Control 'txtRecCount'
$script:txtSearchHint = Get-Control 'txtSearchHint'
$script:txtStoreHint  = Get-Control 'txtStoreHint'
$script:txtStoreCount = Get-Control 'txtStoreCount'
$script:txtSearchClear = Get-Control 'txtSearchClear'
$script:txtStoreClear  = Get-Control 'txtStoreClear'
$script:cmbCat        = Get-Control 'cmbCat'
$script:pnlStoreCats  = Get-Control 'pnlStoreCats'
$script:pnlGameChips  = Get-Control 'pnlGameChips'

# Brush cache (lazy, crash-proof)
$script:BR = @{}
$script:BR['Transparent'] = [System.Windows.Media.Brushes]::Transparent
$script:Brc = New-Object System.Windows.Media.BrushConverter
function Br($hex) {
    if (-not $script:BR.ContainsKey($hex)) {
        $b = [System.Windows.Media.Brushes]::Transparent
        if ($hex -ne 'Transparent') {
            try { $b = $script:Brc.ConvertFromString("#$hex") } catch { $b = [System.Windows.Media.Brushes]::Gray }
        }
        $script:BR[$hex] = $b
    }
    return $script:BR[$hex]
}
foreach ($r in 'Safe','Medium','Risky') { $script:BR[$r] = $script:Brc.ConvertFromString($script:RiskColor[$r]) }
foreach ($r in 'Safe','Medium','Risky') { $script:BR['Dim' + $r] = $script:Brc.ConvertFromString($script:RiskDim[$r]) }
# ---- adaptive tile widths: every card grid fills the content width instead of leaving a gutter ----
function Update-TileWidths {
    try {
        $hostEl = Get-Control 'contentHost'
        $w = [double]$hostEl.ActualWidth
        if ($w -lt 300) { return }
        $avail = $w - 24
        $res = $window.Resources
        foreach ($spec in @(@('TweakCardW', 320), @('StoreCardW', 280), @('ToolCardW', 380), @('PresetW', 250))) {
            $cols = [Math]::Max(1, [Math]::Floor($avail / ([double]$spec[1] + 12)))
            $cw = [Math]::Floor($avail / $cols) - 12
            if ([double]$res[$spec[0]] -ne $cw) { $res[$spec[0]] = [double]$cw }
        }
        $res['ContentW'] = [double]($avail - 12)
    } catch { }
}
$window.Resources['ContentW'] = [double]1300
try { (Get-Control 'contentHost').Add_SizeChanged({ Update-TileWidths }) } catch { }

(Get-Control 'txtHeaderSys').Text = "$($script:Sys.CPU)   |   $($script:Sys.GPU)   |   $($script:Sys.RAM) $($script:Sys.Channels)   |   $($script:Sys.OSName)"
if (-not $script:Admin) {
    try { (Get-Control 'dotAdmin').Fill = [System.Windows.Media.BrushConverter]::new().ConvertFromString('#FBBF24') } catch { }
    (Get-Control 'txtAdmin').Text = 'Not admin'
    try { (Get-Control 'bdAdmin').ToolTip = 'Not elevated - run Optimiser.exe and accept UAC for full functionality' } catch { }
}

# ---------------- WELCOME / PROFILE ----------------
$script:ProfilePath = Join-Path $script:StateDir 'profile.json'
$script:Profile = @{ username = '' }
try {
    $profSrc = $script:ProfilePath
    if (-not (Test-Path -LiteralPath $profSrc)) { $profAlt = Join-Path $script:DataDir 'profile.json'; if (Test-Path -LiteralPath $profAlt) { $profSrc = $profAlt } }
    $pj = Read-OnyxJson $profSrc   # corrupt/hand-edited file -> backed up as .corrupt, start fresh
    if ($pj -and $pj.username) { $un = ([string]$pj.username).Trim(); if ($un.Length -gt 24) { $un = $un.Substring(0, 24) }; $script:Profile.username = $un }
} catch { }
function Save-Profile {
    try {
        [void][IO.Directory]::CreateDirectory((Split-Path -Parent $script:ProfilePath))
        $pjson = ConvertTo-Json -Compress -InputObject @{ username = [string]$script:Profile.username }
        [IO.File]::WriteAllText($script:ProfilePath, $pjson, (New-Object System.Text.UTF8Encoding $true))
    } catch { Write-OnyxErrorLog 'state' $_ }
}
if (-not $script:Profile.username -or $script:Profile.username.Trim().Length -eq 0) {
    $det = ''
    try { $det = [string]$env:USERNAME } catch { }
    try { if ($script:SessionMismatch -and $script:SessionMismatch.Desktop) { $det = ([string]$script:SessionMismatch.Desktop -split '\\')[-1] } } catch { }
    if (-not $det -or $det.Trim().Length -eq 0) { try { $det = Split-Path $env:USERPROFILE -Leaf } catch { } }
    if (-not $det) { $det = 'User' }
    if ($det.Length -gt 24) { $det = $det.Substring(0, 24) }
    $script:Profile.username = $det
    Save-Profile
}
function Update-UserChip {
    try {
        $chip = Get-Control 'bdTopUser'
        $txt = Get-Control 'txtTopUser'
        if ($script:Profile.username -and $script:Profile.username.Trim().Length -gt 0) {
            $txt.Text = $script:Profile.username.Trim()
            $chip.Visibility = 'Visible'
        } else {
            $chip.Visibility = 'Collapsed'
        }
    } catch { }
}
function Update-WelcomeStatus {
    $line = Get-Control 'txtWelcomeStatus'
    if ($null -eq $line) { return }
    $st = Get-SRPointState
    if ($st.HasPoints -and $st.LastCreated) {
        $line.Text = ("Last restore point: {0:yyyy-MM-dd HH:mm} - {1}" -f $st.LastCreated, $st.LastDescription)
    } elseif ($st.Note) {
        $line.Text = $st.Note
    } else {
        $line.Text = 'No restore points yet - use "Create restore point" before big changes.'
    }
    $line.Foreground = Br '878DAB'
}
function Hide-Welcome {
    (Get-Control 'welcomeLayer').Visibility = 'Collapsed'
    try { $g = Get-Control 'welcomeGlow'; if ($g) { $g.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $null) } } catch { }
    try { $sh = Get-Control 'welcomeShine'; if ($sh -and $sh.RenderTransform) { $sh.RenderTransform.BeginAnimation([System.Windows.Media.TranslateTransform]::XProperty, $null) } } catch { }
    try { $fx2 = (Get-Control 'btnWelcomeOpen').Effect; if ($fx2 -is [System.Windows.Media.Effects.DropShadowEffect]) { $fx2.BeginAnimation([System.Windows.Media.Effects.DropShadowEffect]::OpacityProperty, $null); $fx2.BeginAnimation([System.Windows.Media.Effects.DropShadowEffect]::BlurRadiusProperty, $null) } } catch { }
    Flush-UI
}
function Show-Welcome {
    (Get-Control 'welcomeLayer').Visibility = 'Visible'
    Update-WelcomeStatus
    try {
        $fx = (Get-Control 'btnWelcomeOpen').Effect
        if ($fx -is [System.Windows.Media.Effects.DropShadowEffect]) {
            $pu = New-Object System.Windows.Media.Animation.DoubleAnimation
            `$fx.BlurRadius = 34.0; `$pu.From = 0.7; `$pu.To = 0.95; `$pu.Duration = [TimeSpan]::FromMilliseconds(1600)
            $pu.AutoReverse = $true; $pu.RepeatBehavior = [System.Windows.Media.Animation.RepeatBehavior]::Forever
            $fx.BeginAnimation([System.Windows.Media.Effects.DropShadowEffect]::OpacityProperty, $pu)
        }
    } catch { }
    Flush-UI
}
$script:txtUserName = Get-Control 'txtUserName'
$script:txtUserName.Text = $script:Profile.username
function Set-UserGlow([double]$to) {
    try {
        $fx = $script:txtUserName.Effect
        if ($fx) { $an = New-Object System.Windows.Media.Animation.DoubleAnimation; $an.To = $to; $an.Duration = [TimeSpan]::FromMilliseconds(180); $fx.BeginAnimation([System.Windows.Media.Effects.DropShadowEffect]::OpacityProperty, $an) }
    } catch { }
}
$script:txtUserName.Add_PreviewMouseDown({
    if ($script:txtUserName.IsReadOnly) {
        $script:txtUserName.IsReadOnly = $false
        $script:txtUserName.Focus() | Out-Null
        Set-UserGlow 0.95
    }
})
$script:txtUserName.Add_MouseEnter({ if ($script:txtUserName.IsReadOnly) { Set-UserGlow 0.8 } })
$script:txtUserName.Add_MouseLeave({ if ($script:txtUserName.IsReadOnly) { Set-UserGlow 0.55 } })
$script:txtUserName.Add_TextChanged({
    $script:Profile.username = $script:txtUserName.Text
    Update-UserChip
})
$script:txtUserName.Add_LostFocus({
    if (-not $script:txtUserName.IsReadOnly) {
        $script:txtUserName.IsReadOnly = $true
        Set-UserGlow 0.55
        Save-Profile
    }
})
$script:txtUserName.Add_KeyDown({
    param($sender, $e)
    if ($e.Key -eq [System.Windows.Input.Key]::Return) {
        $script:txtUserName.IsReadOnly = $true
        Set-UserGlow 0.55
        Save-Profile
        Hide-Welcome
        Show-Page 'Home'
        $e.Handled = $true
    }
})
$script:welcomeArrow = Get-Control 'welcomeArrow'
$script:btnWelcomeOpen = Get-Control 'btnWelcomeOpen'
$script:btnWelcomeOpen.Add_MouseEnter({
    try {
        $a = $script:welcomeArrow.RenderTransform
        if ($a -isnot [System.Windows.Media.TranslateTransform]) { $a = New-Object System.Windows.Media.TranslateTransform; $script:welcomeArrow.RenderTransform = $a }
        $an = New-Object System.Windows.Media.Animation.DoubleAnimation
        $an.To = 3.0; $an.Duration = [TimeSpan]::FromMilliseconds(140)
        $a.BeginAnimation([System.Windows.Media.TranslateTransform]::XProperty, $an)
    } catch { }
})
$script:btnWelcomeOpen.Add_MouseLeave({
    try {
        $a = $script:welcomeArrow.RenderTransform
        if ($a -is [System.Windows.Media.TranslateTransform]) {
            $an = New-Object System.Windows.Media.Animation.DoubleAnimation
            $an.To = 0.0; $an.Duration = [TimeSpan]::FromMilliseconds(140)
            $a.BeginAnimation([System.Windows.Media.TranslateTransform]::XProperty, $an)
        }
    } catch { }
})
$script:btnWelcomeOpen.Add_Click({
    Save-Profile
    Hide-Welcome
    Show-Page 'Home'
})
$script:RestoreRun = $null
$script:btnWelcomeRestore = Get-Control 'btnWelcomeRestore'
$script:btnWelcomeRestore.Add_Click({
    if (Test-Busy) { Write-Log 'Another operation is running - try again in a moment.' '#FBBF24'; return }
    $btn = Get-Control 'btnWelcomeRestore'
    $line = Get-Control 'txtWelcomeStatus'
    $btn.IsEnabled = $false
    $btn.Content = 'Creating...'
    $line.Foreground = Br 'DBE3FB'
    $line.Text = 'Creating restore point in the background - you can keep using the app.'
    Enter-Busy 'Creating restore point'
    Write-Log 'Restore point: starting (background)...'
    $cmd = 'try { $k = ''HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\SystemRestore''; if (-not (Test-Path $k)) { New-Item -Path $k -Force | Out-Null }; Set-ItemProperty -Path $k -Name ''SystemRestorePointCreationFrequency'' -Value 0 -Type DWord -Force } catch { }; try { Enable-ComputerRestore -Drive ($env:SystemDrive + ''\'') -ErrorAction SilentlyContinue } catch { }; Checkpoint-Computer -Description ''ONYX Optimiser before tuning'' -RestorePointType MODIFY_SETTINGS -ErrorAction Stop; exit 0'
    try {
        $proc = Start-Process (Get-OnyxPsExe) -ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-Command',$cmd) -WindowStyle Hidden -PassThru -ErrorAction Stop
    } catch {
        $line.Foreground = Br 'FBBF24'
        $line.Text = 'Could not start the restore point helper: ' + $_.Exception.Message
        $btn.Content = 'Try again'; $btn.IsEnabled = $true
        Exit-Busy
        return
    }
    $script:RestoreRun = @{ Proc = $proc; Btn = $btn; Line = $line; Tm = $null }
    $tm = New-Object System.Windows.Threading.DispatcherTimer
    $tm.Interval = [TimeSpan]::FromMilliseconds(1200)
    $script:RestoreRun.Tm = $tm
    $tm.Add_Tick({
        $r = $script:RestoreRun
        if (-not $r) { try { $this.Stop() } catch { }; return }
        $alive = $true
        try { $alive = -not $r.Proc.HasExited } catch { $alive = $false }
        if ($alive) { return }
        try { $r.Tm.Stop() } catch { }
        $script:RestoreRun = $null
        $code = -1
        try { $code = $r.Proc.ExitCode } catch { }
        if ($code -eq 0) {
            $st = Get-SRPointState
            $when = if ($st.LastCreated) { '{0:HH:mm:ss}' -f $st.LastCreated } else { 'just now' }
            $r.Line.Foreground = Br '4ADE80'
            $r.Line.Text = "Restore point created ($when). You can continue safely."
            $r.Btn.Content = 'Create restore point'
            Write-Log 'Restore point created.' '#4ADE80'
        } else {
            $r.Line.Foreground = Br 'FBBF24'
            $r.Line.Text = "Restore point not created (helper exit code $code). You can try again."
            $r.Btn.Content = 'Try again'
            Write-Log ('Restore point failed (exit code ' + $code + ').') '#FBBF24'
        }
        $r.Btn.IsEnabled = $true
        Exit-Busy
    })
    $tm.Start()
})
Update-UserChip

# ---------------- PAGES ----------------
$script:Pages = @{
    'Home' = Get-Control 'pageHome'; 'Tweaks' = Get-Control 'pageTweaks'; 'Junk' = Get-Control 'pageJunk'
    'Apps' = Get-Control 'pageApps'; 'Store' = Get-Control 'pageStore'; 'Games' = Get-Control 'pageGames'
    'Tools' = Get-Control 'pageTools'; 'Design' = Get-Control 'pageDesign'; 'Bios' = Get-Control 'pageBios'; 'Log' = Get-Control 'pageLog'; 'Network' = Get-Control 'pageNet'; 'AI' = Get-Control 'pageAI'
}
$script:Navs = @{
    'Home' = Get-Control 'navHome'; 'Tweaks' = Get-Control 'navTweaks'; 'Junk' = Get-Control 'navJunk'
    'Apps' = Get-Control 'navApps'; 'Store' = Get-Control 'navStore'; 'Games' = Get-Control 'navGames'
    'Tools' = Get-Control 'navTools'; 'Design' = Get-Control 'navDesign'; 'Bios' = Get-Control 'navBios'; 'Log' = Get-Control 'navLog'; 'Network' = Get-Control 'navNet'; 'AI' = Get-Control 'navAI'
}
function Show-Page([string]$page) {
    foreach ($k in $script:Pages.Keys) {
        $script:Pages[$k].Visibility = if ($k -eq $page) { 'Visible' } else { 'Collapsed' }
        $nav = $script:Navs[$k]
        if ($k -eq $page) { $nav.Background = Br '1FDBE3FB'; $nav.Foreground = Br 'DBE3FB' }
        else { $nav.Background = Br 'Transparent'; $nav.Foreground = Br '878DAB' }
    }
    # upgraded page switch: fade + slight slide-up (v6.6)
    Start-PageSwitch (Get-Control 'contentHost')
    Flush-UI
}
foreach ($pair in @(@('navHome','Home'),@('navTweaks','Tweaks'),@('navJunk','Junk'),@('navApps','Apps'),@('navStore','Store'),@('navGames','Games'),@('navTools','Tools'),@('navDesign','Design'),@('navNet','Network'),@('navBios','Bios'),@('navLog','Log'),@('navAI','AI'))) {
    $b = Get-Control $pair[0]; $pg = $pair[1]
    $b.Add_Click({ try { $sct = New-Object System.Windows.Media.ScaleTransform 0.93,0.93; $tb2 = $b; $tb2.RenderTransformOrigin = '0.5,0.5'; $tb2.RenderTransform = $sct; $pa2 = New-Object System.Windows.Media.Animation.DoubleAnimation 0.93,1.0,([TimeSpan]::FromMilliseconds(170)); $pa2.EasingFunction = New-Ease 'EaseOut'; $sct.BeginAnimation([System.Windows.Media.ScaleTransform]::ScaleXProperty, $pa2); $sct.BeginAnimation([System.Windows.Media.ScaleTransform]::ScaleYProperty, $pa2) } catch { }; Show-Page $pg; if ($pg -eq 'Store') { Show-Store }; if ($pg -eq 'Junk') { Update-JunkSummary }; if ($pg -eq 'Network') { try { Build-NetworkPage } catch { } }; if ($pg -eq 'AI') { try { Build-AssistantPage } catch { Write-Log ('AI Assistant failed to open: ' + $_.Exception.Message) '#F87171' } } }.GetNewClosure())
}
$script:navDockLogo = Get-Control 'navDockLogo'
$script:navDockLogo.Add_Click({ Show-Welcome; try { Start-WelcomeEntrance } catch { } })
$script:btnHeaderLogo = Get-Control 'btnHeaderLogo'
$script:btnHeaderLogo.Add_Click({ Show-Welcome; try { Start-WelcomeEntrance } catch { } })

# ---------------- CONFIRM OVERLAY ----------------
$script:ConfirmAction = $null
function Show-Confirm([string]$title, [string]$text, [scriptblock]$onYes) {
    $script:ConfirmAction = $onYes
    (Get-Control 'txtConfirmTitle').Text = $title
    (Get-Control 'txtConfirmText').Text = $text
    $cl = Get-Control 'confirmLayer'
    $cl.Visibility = 'Visible'
    $cl.Opacity = 0
    $fade = New-Object System.Windows.Media.Animation.DoubleAnimation
    $fade.From = 0.0; $fade.To = 1.0; $fade.Duration = [TimeSpan]::FromMilliseconds(160)
    $cl.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $fade)
    Flush-UI
}
function Hide-Confirm {
    $a = $script:ConfirmAction
    $script:ConfirmAction = $null
    $cl = Get-Control 'confirmLayer'
    if ($cl) { $cl.Visibility = 'Collapsed' }
    Flush-UI
    return $a
}
$script:btnConfirmYes = Get-Control 'btnConfirmYes'
$script:btnConfirmYes.Add_Click({
    $a = Hide-Confirm
    if ($a) { try { & $a } catch { } }
})
$script:btnConfirmNo = Get-Control 'btnConfirmNo'
$script:btnConfirmNo.Add_Click({ [void](Hide-Confirm) })

# ---------------- HEADLINE BLOOM (Avallon-style glow on page titles) ----------------
try {
    function Add-HeadlineGlow($rootEl) {
        if (-not $rootEl) { return $false }
        if ($rootEl -is [System.Windows.Controls.TextBlock]) {
            if ($rootEl.FontSize -ge 24 -and $null -eq $rootEl.Effect) {
                $fx = New-Object System.Windows.Media.Effects.DropShadowEffect
                $fx.Color = [System.Windows.Media.Color]::FromRgb(219,227,251)
                $fx.ShadowDepth = 0; $fx.BlurRadius = 18; $fx.Opacity = 0.22
                $rootEl.Effect = $fx
                return $true
            }
            return $false
        }
        if ($rootEl -is [System.Windows.Controls.Panel]) {
            foreach ($c in $rootEl.Children) { if (Add-HeadlineGlow $c) { return $true } }
        }
        return $false
    }
    foreach ($pgName in $script:Pages.Keys) { [void](Add-HeadlineGlow $script:Pages[$pgName]) }
} catch { }

# ---------------- ENTRANCE ANIMATION ENGINE (v6.6) ----------------
# Code-behind WPF recipes for the welcome screen + upgraded page switch.
# All functions are null-safe: a missing x:Name element is skipped silently.

function Get-TranslateTransform($el) {
    $tt = $el.RenderTransform
    if ($tt -isnot [System.Windows.Media.TranslateTransform]) {
        $tt = New-Object System.Windows.Media.TranslateTransform
        $el.RenderTransform = $tt
    }
    return $tt
}

function Get-ScaleTransform($el) {
    $st = $el.RenderTransform
    if ($st -isnot [System.Windows.Media.ScaleTransform]) {
        $st = New-Object System.Windows.Media.ScaleTransform
        $el.RenderTransform = $st
    }
    return $st
}

function New-Ease([string]$mode = 'EaseOut') {
    $e = New-Object System.Windows.Media.Animation.QuadraticEase
    $e.EasingMode = $mode
    return $e
}

# (a) staggered fade + slide-up entrance
function Start-EntranceAnim($elements, [int]$staggerMs = 90, [int]$ms = 500, [double]$dy = 18) {
    $i = 0
    foreach ($el in @($elements)) {
        if ($null -eq $el) { $i++; continue }
        $el.Opacity = 0.0
        $fade = New-Object System.Windows.Media.Animation.DoubleAnimation
        $fade.From = 0.0; $fade.To = 1.0
        $fade.Duration = [TimeSpan]::FromMilliseconds($ms)
        $fade.BeginTime = [TimeSpan]::FromMilliseconds($i * $staggerMs)
        $fade.EasingFunction = New-Ease 'EaseOut'
        $el.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $fade)
        $tt = Get-TranslateTransform $el
        $tt.Y = $dy
        $slide = New-Object System.Windows.Media.Animation.DoubleAnimation
        $slide.From = $dy; $slide.To = 0.0
        $slide.Duration = [TimeSpan]::FromMilliseconds($ms)
        $slide.BeginTime = [TimeSpan]::FromMilliseconds($i * $staggerMs)
        $slide.EasingFunction = New-Ease 'EaseOut'
        $tt.BeginAnimation([System.Windows.Media.TranslateTransform]::YProperty, $slide)
        $i++
    }
    Flush-UI
}

# (b) button glow pulse - attaches a DropShadowEffect in code if the element has none
function Start-GlowPulse($el, [string]$hex = 'DBE3FB') {
    if ($null -eq $el) { return }
    $fx = $el.Effect
    if ($null -eq $fx) {
        $fx = New-Object System.Windows.Media.Effects.DropShadowEffect
        $fx.Color = (New-Object System.Windows.Media.ColorConverter).ConvertFromString("#$hex")
        $fx.ShadowDepth = 0
        $fx.BlurRadius = 14
        $fx.Opacity = 0.35
        $el.Effect = $fx
    }
    if ($fx -isnot [System.Windows.Media.Effects.DropShadowEffect]) { return }
    $blur = New-Object System.Windows.Media.Animation.DoubleAnimation
    $blur.From = 14.0; $blur.To = 24.0
    $blur.Duration = [TimeSpan]::FromMilliseconds(1200)
    $blur.AutoReverse = $true
    $blur.RepeatBehavior = [System.Windows.Media.Animation.RepeatBehavior]::Forever
    $blur.EasingFunction = New-Ease 'EaseInOut'
    $fx.BeginAnimation([System.Windows.Media.Effects.DropShadowEffect]::BlurRadiusProperty, $blur)
    $op = New-Object System.Windows.Media.Animation.DoubleAnimation
    $op.From = 0.30; $op.To = 0.55
    $op.Duration = [TimeSpan]::FromMilliseconds(1200)
    $op.AutoReverse = $true
    $op.RepeatBehavior = [System.Windows.Media.Animation.RepeatBehavior]::Forever
    $op.EasingFunction = New-Ease 'EaseInOut'
    $fx.BeginAnimation([System.Windows.Media.Effects.DropShadowEffect]::OpacityProperty, $op)
}

# (c) background breathing glow - adds a RadialGradientBrush if none is set
function Start-BreathGlow($el, [int]$cycleMs = 5000) {
    if ($null -eq $el) { return }
    if ($null -eq $el.Background) {
        $rg = New-Object System.Windows.Media.RadialGradientBrush
        $rg.Center = New-Object System.Windows.Point(0.5, 0.5)
        $rg.GradientOrigin = New-Object System.Windows.Point(0.5, 0.5)
        $rg.RadiusX = 0.72; $rg.RadiusY = 0.72
        $gsA = New-Object System.Windows.Media.GradientStop
        $gsA.Color = [System.Windows.Media.Color]::FromArgb(60, 205, 210, 228)
        $gsA.Offset = 0.0
        $gsB = New-Object System.Windows.Media.GradientStop
        $gsB.Color = [System.Windows.Media.Color]::FromArgb(0, 205, 210, 228)
        $gsB.Offset = 1.0
        $rg.GradientStops.Add($gsA)
        $rg.GradientStops.Add($gsB)
        $el.Background = $rg
    }
    $breath = New-Object System.Windows.Media.Animation.DoubleAnimation
    $breath.From = 0.55; $breath.To = 0.85
    $breath.Duration = [TimeSpan]::FromMilliseconds([int]($cycleMs / 2))
    $breath.AutoReverse = $true
    $breath.RepeatBehavior = [System.Windows.Media.Animation.RepeatBehavior]::Forever
    $breath.EasingFunction = New-Ease 'EaseInOut'
    $el.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $breath)
}

# (d) shimmer sweep across the accent line
function Start-ShimmerSweep($shine) {
    if ($null -eq $shine) { return }
    $span = 1400.0
    $line = $shine.Parent
    if ($line -is [System.Windows.FrameworkElement] -and $line.ActualWidth -gt 10) { $span = [double]$line.ActualWidth }
    $tt = Get-TranslateTransform $shine
    $sweep = New-Object System.Windows.Media.Animation.DoubleAnimation
    $sweep.From = -220.0; $sweep.To = $span
    $sweep.Duration = [TimeSpan]::FromMilliseconds(2800)
    $sweep.RepeatBehavior = [System.Windows.Media.Animation.RepeatBehavior]::Forever
    $tt.BeginAnimation([System.Windows.Media.TranslateTransform]::XProperty, $sweep)
}

# (d-alt) simpler opacity shimmer fallback
function Start-ShimmerPulse($shine) {
    if ($null -eq $shine) { return }
    $pulse = New-Object System.Windows.Media.Animation.DoubleAnimation
    $pulse.From = 0.25; $pulse.To = 1.0
    $pulse.Duration = [TimeSpan]::FromMilliseconds(1400)
    $pulse.AutoReverse = $true
    $pulse.RepeatBehavior = [System.Windows.Media.Animation.RepeatBehavior]::Forever
    $pulse.EasingFunction = New-Ease 'EaseInOut'
    $shine.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $pulse)
}

# (e-1) whole-overlay fade-in
function Start-OverlayIn($el, [int]$ms = 250) {
    if ($null -eq $el) { return }
    $el.Opacity = 0.0
    $fade = New-Object System.Windows.Media.Animation.DoubleAnimation
    $fade.From = 0.0; $fade.To = 1.0
    $fade.Duration = [TimeSpan]::FromMilliseconds($ms)
    $fade.EasingFunction = New-Ease 'EaseOut'
    $el.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $fade)
}

# (e-2) button scale-in (0.96 -> 1, centred)
function Start-ScaleIn($el, [int]$beginMs = 360, [int]$ms = 300) {
    if ($null -eq $el) { return }
    $el.RenderTransformOrigin = New-Object System.Windows.Point(0.5, 0.5)
    $st = Get-ScaleTransform $el
    $st.ScaleX = 0.96; $st.ScaleY = 0.96
    $ax = New-Object System.Windows.Media.Animation.DoubleAnimation
    $ax.From = 0.96; $ax.To = 1.0
    $ax.Duration = [TimeSpan]::FromMilliseconds($ms)
    $ax.BeginTime = [TimeSpan]::FromMilliseconds($beginMs)
    $ax.EasingFunction = New-Ease 'EaseOut'
    $st.BeginAnimation([System.Windows.Media.ScaleTransform]::ScaleXProperty, $ax)
    $ay = New-Object System.Windows.Media.Animation.DoubleAnimation
    $ay.From = 0.96; $ay.To = 1.0
    $ay.Duration = [TimeSpan]::FromMilliseconds($ms)
    $ay.BeginTime = [TimeSpan]::FromMilliseconds($beginMs)
    $ay.EasingFunction = New-Ease 'EaseOut'
    $st.BeginAnimation([System.Windows.Media.ScaleTransform]::ScaleYProperty, $ay)
}

# (f) upgraded page switch: fade + 10 px slide-up (called from Show-Page)
function Start-PageSwitch($el, [int]$ms = 240) {
    if ($null -eq $el) { return }
    $tt = Get-TranslateTransform $el
    $xa = New-Object System.Windows.Media.Animation.DoubleAnimation
    $xa.From = 18.0; $xa.To = 0.0
    $xa.Duration = [TimeSpan]::FromMilliseconds($ms)
    $xa.EasingFunction = New-Ease 'EaseOut'
    $tt.BeginAnimation([System.Windows.Media.TranslateTransform]::XProperty, $xa)
    $tt.Y = 6.0
    $slide = New-Object System.Windows.Media.Animation.DoubleAnimation
    $slide.From = 6.0; $slide.To = 0.0
    $slide.Duration = [TimeSpan]::FromMilliseconds($ms)
    $slide.EasingFunction = New-Ease 'EaseOut'
    $tt.BeginAnimation([System.Windows.Media.TranslateTransform]::YProperty, $slide)
}

# Orchestrator: plays the whole welcome entrance (call once after first render)
function Start-WelcomeEntrance {
    $root   = Get-Control 'welcomeLayer'
    $title  = Get-Control 'welcomeTitle'
    $user   = Get-Control 'welcomeUserWrap'
    $tag    = Get-Control 'welcomeTag'
    $row    = Get-Control 'welcomeRow'
    $status = Get-Control 'txtWelcomeStatus'
    $btn    = Get-Control 'btnWelcomeOpen'
    $glow   = Get-Control 'welcomeGlow'
    $shine  = Get-Control 'welcomeShine'
    Start-OverlayIn $root
    Start-EntranceAnim @($title, $user, $tag, $row, $status)
    Start-ScaleIn $btn 360 300
    Start-GlowPulse $btn 'DBE3FB'
    Start-BreathGlow $glow
    Start-ShimmerSweep $shine
    Flush-UI
}

# ---------------- TWEAK CARDS (cached) ----------------
$script:CardCache = @{}
function Get-CardFor($t) {
    $entry = $script:CardCache[$t.Id]
    if ($null -eq $entry -or $null -eq $entry.Card) {
        $entry = Build-TweakCard $t
        if ($entry) { $script:CardCache[$t.Id] = $entry }
    }
    return $entry
}
function Attach-Card($panel, $entry) {
    if ($null -eq $entry -or $null -eq $entry.Card) { return }
    $card = $entry.Card
    $p = $card.Parent
    if ($p -is [System.Windows.Controls.Panel]) { $p.Children.Remove($card) | Out-Null }
    [void]$panel.Children.Add($card)
}
$script:Fills = @{}
function Start-ChunkedFill([string]$key, $panel, $cards, [scriptblock]$after = $null) {
    # Attach prebuilt cards in small chunks so big list rebuilds never freeze the window.
    $old = $script:Fills[$key]
    if ($old) { try { $old.Timer.Stop() } catch { } }
    $list = @($cards)
    if ($SelfTest -or $StorageTest -or $script:Preloading) {
        foreach ($c in $list) {
            if ($null -eq $c) { continue }
            $p = $c.Parent
            if ($p -is [System.Windows.Controls.Panel]) { $p.Children.Remove($c) | Out-Null }
            [void]$panel.Children.Add($c)
        }
        if ($after) { & $after }
        return
    }
    if ($list.Count -eq 0) { if ($after) { & $after }; return }
    $tm = New-Object System.Windows.Threading.DispatcherTimer
    $tm.Interval = [TimeSpan]::FromMilliseconds(16)
    $script:Fills[$key] = @{ Key = $key; Timer = $tm; Panel = $panel; Cards = $list; I = 0; Ent = 0; After = $after }
    $fillsK = $script:Fills; $keyK = $key; $tmK = $tm
    $tm.Add_Tick({
        $st = $fillsK[$keyK]
        if (-not $st) { try { $tmK.Stop() } catch { }; return }
        $stop = [Math]::Min($st.Cards.Count, $st.I + 30)
        while ($st.I -lt $stop) {
            $c = $st.Cards[$st.I]; $st.I++
            if ($null -eq $c) { continue }
            $p = $c.Parent
            if ($p -is [System.Windows.Controls.Panel]) { $p.Children.Remove($c) | Out-Null }
            [void]$st.Panel.Children.Add($c)
            if ($st.Ent -lt 6) {
                $st.Ent++
                try {
                    $c.Opacity = 0.0
                    $anE = New-Object System.Windows.Media.Animation.DoubleAnimation 0.0,1.0,([TimeSpan]::FromMilliseconds(240))
                    $anE.EasingFunction = New-Ease 'EaseOut'
                    $c.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $anE)
                    $ttE = Get-TranslateTransform $c
                    $ttE.Y = 9.0
                    $anY = New-Object System.Windows.Media.Animation.DoubleAnimation 9.0,0.0,([TimeSpan]::FromMilliseconds(240))
                    $anY.EasingFunction = New-Ease 'EaseOut'
                    $ttE.BeginAnimation([System.Windows.Media.TranslateTransform]::YProperty, $anY)
                } catch { }
            }
        }
        if ($st.I -ge $st.Cards.Count) {
            try { $tmK.Stop() } catch { }
            $fillsK.Remove($st.Key) | Out-Null
            if ($st.After) { & $st.After }
        }
    }.GetNewClosure())
    $tm.Start()
}
# shared immutable font objects - created once, reused across all cards (New FontFamily is costly)
$script:FontConsolas = [System.Windows.Media.FontFamily]::new('Consolas')
$script:FontMDL2     = [System.Windows.Media.FontFamily]::new('Segoe MDL2 Assets')
# shared Thickness objects - WPF parses a '5,1,5,1' string on every assignment; reusing one
# immutable Thickness is ~4x cheaper and these margins repeat on every card.
$script:ThkChipM = [System.Windows.Thickness]::new(6,0,0,0)   # chip left-gap
$script:ThkChipP = [System.Windows.Thickness]::new(6,1,6,2)   # chip padding
$script:ThkTitleM = [System.Windows.Thickness]::new(0,1,10,0)
$script:ThkDescM  = [System.Windows.Thickness]::new(0,6,0,0)
$script:ThkDotM   = [System.Windows.Thickness]::new(0,0,5,0)
$script:ThkGlyphM = [System.Windows.Thickness]::new(0,1,5,0)
$script:ThkCatM   = [System.Windows.Thickness]::new(8,0,0,0)
$script:ThkPillP  = [System.Windows.Thickness]::new(8,2,9,2)
$script:ThkOne    = [System.Windows.Thickness]::new(1)
$script:CrChip    = [System.Windows.CornerRadius]::new(4)
$script:CrPill    = [System.Windows.CornerRadius]::new(11)
# Build-TweakCard: uses [Type]::new() instead of New-Object throughout - ~25-35x faster per
# WPF object in PS 5.1, which is the dominant cost when building ~1966 cards at startup.
function Build-TweakCard($t) {
    $card = [System.Windows.Controls.Border]::new()
    $card.Style = $window.Resources['TweakCard']
    $root = [System.Windows.Controls.Grid]::new()
    $r0 = [System.Windows.Controls.RowDefinition]::new(); $r0.Height = 'Auto'
    $r1 = [System.Windows.Controls.RowDefinition]::new(); $r1.Height = '1*'
    $r2 = [System.Windows.Controls.RowDefinition]::new(); $r2.Height = 'Auto'
    $root.RowDefinitions.Add($r0); $root.RowDefinitions.Add($r1); $root.RowDefinitions.Add($r2)

    $head = [System.Windows.Controls.Grid]::new()
    $c0 = [System.Windows.Controls.ColumnDefinition]::new(); $c0.Width = '1*'
    $c1 = [System.Windows.Controls.ColumnDefinition]::new(); $c1.Width = 'Auto'
    $head.ColumnDefinitions.Add($c0); $head.ColumnDefinitions.Add($c1)
    $nm = [System.Windows.Controls.TextBlock]::new()
    $nm.Text = $t.Name; $nm.FontSize = 13; $nm.FontWeight = 'SemiBold'
    $nm.Foreground = Br 'EEF1FC'; $nm.TextWrapping = 'Wrap'; $nm.Margin = $script:ThkTitleM
    $nm.LineHeight = 17; $nm.MaxHeight = 35; $nm.TextTrimming = 'CharacterEllipsis'
    [void]$head.Children.Add($nm)
    $sw = [System.Windows.Controls.CheckBox]::new()
    $sw.Style = $window.Resources['Switch']
    $sw.IsChecked = [bool]$t.Applied
    $sw.HorizontalAlignment = 'Right'; $sw.VerticalAlignment = 'Top'
    $sw.ToolTip = 'Apply now (flip back to revert)'
    [System.Windows.Automation.AutomationProperties]::SetName($sw, [string]$t.Name)
    $sw.Add_Click({
        $t2 = $this.Tag
        $want = ($this.IsChecked -eq $true)
        if (Test-Busy) { $this.IsChecked = $t2.Applied; Write-Log 'Another operation is running - try again in a moment.' '#FBBF24'; return }
        if ($script:ToggleRun) { $ok = Invoke-Toggle $t2 $want; if (-not $ok) { $this.IsChecked = $t2.Applied }; Update-Stats; return }
        $sw2 = $this
        Enter-Busy ('Applying ' + $t2.Name)
        $run = @{ T = $t2; Want = $want; Sw = $sw2; Tm = $null }
        $script:ToggleRun = $run
        $tm = [System.Windows.Threading.DispatcherTimer]::new()
        $tm.Interval = [TimeSpan]::FromMilliseconds(10)
        $run.Tm = $tm
        $tm.Add_Tick({
            $r = $script:ToggleRun
            if ($r) { try { $r.Tm.Stop() } catch { } } else { try { $this.Stop() } catch { } }
            if (-not $r) { return }
            $script:ToggleRun = $null
            $ok = Invoke-Toggle $r.T $r.Want
            if (-not $ok) { $r.Sw.IsChecked = $r.T.Applied }
            Update-Stats
            Exit-Busy
        })
        $tm.Start()
    })
    $sw.Tag = $t
    [void]$head.Children.Add($sw)
    [System.Windows.Controls.Grid]::SetColumn($sw, 1)
    [void]$root.Children.Add($head)

    $desc = [System.Windows.Controls.TextBlock]::new()
    $desc.Text = $t.Desc; $desc.FontSize = 12; $desc.LineHeight = 16.5
    $desc.Foreground = Br '878DAB'; $desc.TextWrapping = 'Wrap'
    $desc.MaxHeight = 33; $desc.TextTrimming = 'CharacterEllipsis'; $desc.Margin = $script:ThkDescM
    $desc.VerticalAlignment = 'Top'
    [void]$root.Children.Add($desc)
    [System.Windows.Controls.Grid]::SetRow($desc, 1)

    $foot = [System.Windows.Controls.DockPanel]::new()
    $foot.LastChildFill = $true
    $chips = [System.Windows.Controls.StackPanel]::new()
    $chips.Orientation = 'Horizontal'
    $rp = [System.Windows.Controls.Border]::new()
    $rp.Background = Br ('Dim' + $t.Risk); $rp.CornerRadius = $script:CrChip; $rp.Padding = $script:ThkChipP
    $rps = [System.Windows.Controls.StackPanel]::new(); $rps.Orientation = 'Horizontal'
    $dot = [System.Windows.Shapes.Ellipse]::new()
    $dot.Width = 6; $dot.Height = 6; $dot.Fill = Br $t.Risk
    $dot.VerticalAlignment = 'Center'; $dot.Margin = $script:ThkDotM
    [void]$rps.Children.Add($dot)
    $risk = [System.Windows.Controls.TextBlock]::new()
    $risk.Text = [string]$t.Risk; $risk.FontSize = 10.5; $risk.FontWeight = 'SemiBold'
    $risk.Foreground = Br $t.Risk; $risk.VerticalAlignment = 'Center'
    [void]$rps.Children.Add($risk)
    $rp.Child = $rps
    [void]$chips.Children.Add($rp)
    if ($t.Tag -and $t.Tag -ne 'All') {
        $ven = [System.Windows.Controls.TextBlock]::new()
        $ven.Text = [string]$t.Tag; $ven.FontSize = 10.5
        $ven.Background = Br '16161B'; $ven.Foreground = Br '878DAB'
        $ven.Padding = $script:ThkChipP; $ven.Margin = $script:ThkChipM; $ven.VerticalAlignment = 'Center'
        [void]$chips.Children.Add($ven)
    }
    if ($t.Staged) {
        $stg = [System.Windows.Controls.TextBlock]::new()
        $stg.Text = 'Staged'; $stg.FontSize = 10.5; $stg.FontWeight = 'SemiBold'
        $stg.Background = Br '1A1726'; $stg.Foreground = Br 'B9A8FF'; $stg.Padding = $script:ThkChipP; $stg.Margin = $script:ThkChipM; $stg.VerticalAlignment = 'Center'
        [void]$chips.Children.Add($stg)
    }
    if (-not $t.Revert -and $t.Cat -ne 'External Tools') {
        $nrv = [System.Windows.Controls.TextBlock]::new()
        $nrv.Text = 'One-way'; $nrv.FontSize = 10.5
        $nrv.Background = Br '16161B'; $nrv.Foreground = Br 'D9B25C'; $nrv.Padding = $script:ThkChipP; $nrv.Margin = $script:ThkChipM; $nrv.VerticalAlignment = 'Center'
        $nrv.ToolTip = 'No automatic revert - this tweak stays on once applied'
        [void]$chips.Children.Add($nrv)
    }
    [System.Windows.Controls.DockPanel]::SetDock($chips, 'Left')
    [void]$foot.Children.Add($chips)
    $catTxt = ([string]$t.Cat) -replace '^(OnyxBatch|OnyxPrime|OnyxCore|OnyxFine)\s*:\s*', '' -replace '^z__', ''
    $catTb = [System.Windows.Controls.TextBlock]::new()
    $catTb.Text = $catTxt; $catTb.FontSize = 10.5; $catTb.Foreground = Br '565C76'
    $catTb.TextTrimming = 'CharacterEllipsis'; $catTb.TextAlignment = 'Right'; $catTb.VerticalAlignment = 'Center'; $catTb.Margin = $script:ThkCatM
    [void]$foot.Children.Add($catTb)
    [void]$root.Children.Add($foot)
    [System.Windows.Controls.Grid]::SetRow($foot, 2)

    $techText = if ($t.Tech) { $t.Tech } else { $t.Cat }
    $rev = if ($t.Revert) { 'Revert: flip the switch back.' } else { 'No automatic revert - this tweak stays on.' }
    $tip = [System.Windows.Controls.TextBlock]::new()
    $tip.TextWrapping = 'Wrap'
    $tipText = $t.Name + "`n`n" + $t.Desc + "`n`n" + $techText
    if ($t.RawName -and $t.RawName -ne $t.Name) { $tipText = $tipText + "`n`nOriginal name: " + $t.RawName }
    if ($t.RawDesc -and $t.RawDesc -ne $t.Desc) { $tipText = $tipText + "`nOriginal: " + $t.RawDesc }
    $tipText = $tipText + "`nRisk: " + $t.Risk + "   Scope: " + $t.Tag + "`n" + $rev
    $tip.Text = $tipText
    $card.ToolTip = $tip
    $card.Child = $root
    return @{ Card = $card; Switch = $sw }
}
function Build-CardCache {
    if ($script:CardCacheBuilt) { return }
    $script:CardCache = @{}
    foreach ($t in $script:Tweaks) { $script:CardCache[$t.Id] = Build-TweakCard $t }
    $script:CardCacheBuilt = $true
}
Build-CardCache

$script:ViewMode = 'all'
$script:CatFilter = 'All categories'
$script:CatRx = ''
$script:CatMode = 'all'
$script:TweakListSig = ''
function Show-TweakList {
    $sig = "$($script:ViewMode)|$($script:CatFilter)|$($script:CatMode)|$($script:txtSearch.Text)|$($script:Applied.Count)|$($script:CardCache.Count)"
    if ($script:TweakListSig -eq $sig -and $script:Ctl['pnlTweaks'].Children.Count -gt 0 -and -not $script:Fills.ContainsKey('tweaks')) { return }
    $script:TweakListSig = $sig
    $q = $script:txtSearch.Text.Trim()
    $cat = $script:CatFilter
    $items = $null
    if ($q.Length -ge 2) {
        # Case-insensitive ordinal substring search - avoids recompiling 6 escaped regexes
        # per tweak on every keystroke (much snappier filtering over ~1900 items).
        $cmp = [System.StringComparison]::OrdinalIgnoreCase
        $items = @($script:VisibleTweaks | Where-Object {
            ($cat -eq 'All categories' -or $script:CatMode -ne 'all' -or ($script:CatRx -and ($_.Cat -match $script:CatRx))) -and
            (([string]$_.Name).IndexOf($q, $cmp) -ge 0 -or ([string]$_.Desc).IndexOf($q, $cmp) -ge 0 -or ([string]$_.RawName).IndexOf($q, $cmp) -ge 0 -or ([string]$_.RawDesc).IndexOf($q, $cmp) -ge 0 -or ([string]$_.Cat).IndexOf($q, $cmp) -ge 0 -or ([string]$_.Tag).IndexOf($q, $cmp) -ge 0)
        } | Sort-Object @{E={ if ($_.Risk -eq 'Safe') {0} elseif ($_.Risk -eq 'Medium') {1} else {2} }}, Name)
        $script:txtApplyInfo.Text = "search '$q': $($items.Count) matches"
        $script:Ctl['bdStagedInfo'].Visibility = 'Collapsed'
    }
    elseif ($script:ViewMode -eq 'staged') {
        $items = @($script:VisibleTweaks | Where-Object { $_.Staged -and ($cat -eq 'All categories' -or $script:CatMode -ne 'all' -or ($script:CatRx -and ($_.Cat -match $script:CatRx))) } | Sort-Object @{E={ if ($_.Risk -eq 'Safe') {0} elseif ($_.Risk -eq 'Medium') {1} else {2} }}, Name)
        $script:txtApplyInfo.Text = "$($items.Count) staged"
        $script:Ctl['bdStagedInfo'].Visibility = 'Visible'
        $script:Ctl['txtStagedInfo'].Text = "Staged batch - these apply together when you press Run staged. Use Clear staged to start over."
    }
    else {
        $items = @($script:VisibleTweaks | Where-Object { ($cat -eq 'All categories' -or $script:CatMode -ne 'all' -or ($script:CatRx -and ($_.Cat -match $script:CatRx))) } | Sort-Object @{E={ if ($_.Risk -eq 'Safe') {0} elseif ($_.Risk -eq 'Medium') {1} else {2} }}, Name)
        $script:Ctl['bdStagedInfo'].Visibility = 'Collapsed'
        $script:txtApplyInfo.Text = "$($items.Count) of $($script:VisibleTweaks.Count) tweaks, safest first"
    }
    $script:Ctl['pnlTweaks'].Children.Clear()
    if (@($items).Count -eq 0) {
        # context-aware empty state - name the active search/filter so the fix is obvious
        if ($q.Length -ge 2) {
            $emptyMsg = "No tweaks match ""$q""" + $(if ($cat -ne 'All categories') { " in $cat" } else { '' }) + ".  Clear the search box (x) or widen the category filter to see more."
        } elseif ($script:ViewMode -eq 'staged') {
            $emptyMsg = 'Nothing is staged yet. Flip switches (or use a quick preset) to stage tweaks, then press RUN STAGED.'
        } elseif ($cat -ne 'All categories') {
            $emptyMsg = "No tweaks in ""$cat"" apply to this PC. Switch back to All categories to see the full catalog."
        } else {
            $emptyMsg = 'No tweaks to show. Switch back to All categories or clear the search box (x).'
        }
        $empty = [System.Windows.Controls.TextBlock]::new()
        $empty.Text = $emptyMsg
        $empty.Foreground = Br '6F7590'; $empty.FontSize = 12.5; $empty.Margin = '2,10,0,0'; $empty.TextWrapping = 'Wrap'
        [void]$script:Ctl['pnlTweaks'].Children.Add($empty)
        Update-Stats
        $script:Ctl['scvTweaks'].ScrollToTop()
    } else {
        # Page the grid: only the first page is attached + laid out; more pages load on scroll
        # (or via the Show more button). Laying out ~1900 cards at once froze the UI for seconds.
        $cards = New-Object 'System.Collections.Generic.List[object]'
        foreach ($t in $items) { $e = Get-CardFor $t; if ($e -and $e.Card) { $cards.Add($e.Card) } }
        $first = [Math]::Min($script:TweakPageSize, $cards.Count)
        $script:TweakPaging = @{ Cards = $cards; Shown = $first }
        $slice = @(); if ($first -gt 0) { $slice = $cards.GetRange(0, $first).ToArray() }
        Start-ChunkedFill 'tweaks' $script:Ctl['pnlTweaks'] $slice { try { $script:Ctl['scvTweaks'].ScrollToTop() } catch { }; Add-TweakPageFooter }
        Update-Stats
    }
}

$script:TweakPageSize = 60
$script:TweakPaging = $null
$script:TweakMore = $null
function Add-TweakPageFooter {
    $pg = $script:TweakPaging
    $pnl = $script:Ctl['pnlTweaks']
    if (-not $script:TweakMore) {
        $wrapB = [System.Windows.Controls.Border]::new()
        $wrapB.SetResourceReference([System.Windows.FrameworkElement]::WidthProperty, 'ContentW')
        $wrapB.Margin = '0,4,0,16'
        $mb = [System.Windows.Controls.Button]::new()
        $mb.Style = $window.Resources['GhostBtn']; $mb.HorizontalAlignment = 'Center'; $mb.Padding = '18,8'
        $mb.Add_Click({ Add-TweakPage })
        $wrapB.Child = $mb
        $script:TweakMore = @{ Wrap = $wrapB; Btn = $mb }
    }
    $wb = $script:TweakMore.Wrap
    if ($wb.Parent -is [System.Windows.Controls.Panel]) { [void]$wb.Parent.Children.Remove($wb) }
    if (-not $pg -or $pg.Shown -ge $pg.Cards.Count) { return }
    $script:TweakMore.Btn.Content = ('Show more   ({0} of {1})' -f $pg.Shown, $pg.Cards.Count)
    [void]$pnl.Children.Add($wb)
}
function Add-TweakPage {
    $pg = $script:TweakPaging
    if (-not $pg -or $pg.Shown -ge $pg.Cards.Count) { return }
    if ($script:Fills.ContainsKey('tweaks')) { return }
    $pnl = $script:Ctl['pnlTweaks']
    $end = [Math]::Min($pg.Cards.Count, $pg.Shown + $script:TweakPageSize)
    for ($i = $pg.Shown; $i -lt $end; $i++) {
        $c = $pg.Cards[$i]
        $p = $c.Parent
        if ($p -is [System.Windows.Controls.Panel]) { [void]$p.Children.Remove($c) }
        [void]$pnl.Children.Add($c)
    }
    $pg.Shown = $end
    Add-TweakPageFooter
}
try {
    $script:Ctl['scvTweaks'].Add_ScrollChanged({
        param($sender, $e)
        if ($e.ExtentHeight -gt 0 -and ($e.VerticalOffset + $e.ViewportHeight) -ge ($e.ExtentHeight - 500)) { Add-TweakPage }
    })
} catch { }
$script:SearchTimer = New-Object System.Windows.Threading.DispatcherTimer
$script:SearchTimer.Interval = [TimeSpan]::FromMilliseconds(220)
$script:SearchTimer.Add_Tick({ $script:SearchTimer.Stop(); Show-TweakList })
$script:txtSearch.Add_TextChanged({ $script:SearchTimer.Stop(); $script:SearchTimer.Start() })
$script:txtSearch.Add_TextChanged({
    $hasText = ($script:txtSearch.Text.Length -gt 0)
    if ($script:txtSearchHint) { $script:txtSearchHint.Visibility = if ($hasText) { 'Collapsed' } else { 'Visible' } }
    if ($script:txtSearchClear) { $script:txtSearchClear.Visibility = if ($hasText) { 'Visible' } else { 'Collapsed' } }
})
if ($script:txtSearchClear) { $script:txtSearchClear.Add_MouseLeftButtonUp({ $script:txtSearch.Text = '' }) }

$script:cmbQuick.Add_SelectionChanged({
    $i = $script:cmbQuick.SelectedIndex
    if ($i -le 0) { return }
    foreach ($t in $script:VisibleTweaks) { $t.Staged = $false }
    $riskSel = $null
    switch ($i) { 1 { $riskSel = 'Safe' } 2 { $riskSel = 'Medium' } 3 { $riskSel = 'Risky' } 4 { $riskSel = 'ALL' } }
    if ($riskSel) {
        $n = 0
        foreach ($t in $script:VisibleTweaks) { if (($riskSel -eq 'ALL' -or $t.Risk -eq $riskSel)) { $t.Staged = $true; $n++ } }
        Write-Log ("Staged [{0}]: {1} system tweaks. Press RUN STAGED." -f $riskSel, $n) '#DBE3FB'
    } else { Write-Log 'Staged list cleared (game items kept).' '#FBBF24' }
    $script:ViewMode = 'staged'
    $script:txtSearch.Text = ''
    Show-TweakList
    $script:cmbQuick.SelectedIndex = 0
})

$script:CatMenu = @(
    @{ Label = 'All categories';      Rx = '' },
    @{ Label = 'Privacy & Telemetry'; Rx = '^Privacy & Telemetry' },
    @{ Label = 'Network & Latency';   Rx = '^Network & Latency' },
    @{ Label = 'Power & CPU';         Rx = '^(Power & CPU|CPU \(vendor\))' },
    @{ Label = 'Memory & System';     Rx = '^(Memory & System|Kernel)' },
    @{ Label = 'GPU';                 Rx = '^GPU' },
    @{ Label = 'Input & Peripherals'; Rx = '^Input & Peripherals' },
    @{ Label = 'Services Debloat';    Rx = '^Services Debloat' },
    @{ Label = 'eGPU & Thunderbolt';  Rx = '^eGPU & Thunderbolt' },
    @{ Label = 'Gaming profiles';     Rx = '^Game:' },
    @{ Label = 'Essential system';    Rx = '^(Essential Tweaks|System)' }
)
$script:CatNames = @($script:CatMenu | ForEach-Object { $_.Label })
foreach ($catName in $script:CatNames) {
    $ci = New-Object System.Windows.Controls.ComboBoxItem
    $ci.Content = $catName
    [void]$script:cmbCat.Items.Add($ci)
}
$script:cmbCat.SelectedIndex = 0
$script:cmbCat.Add_SelectionChanged({
    if ($script:cmbCat.SelectedItem -and $script:CatFilter -ne $script:cmbCat.SelectedItem.Content) {
        $script:CatFilter = $script:cmbCat.SelectedItem.Content
        $entry = $script:CatMenu | Where-Object { $_.Label -eq $script:CatFilter } | Select-Object -First 1
        $script:CatRx = if ($entry) { [string]$entry.Rx } else { '' }
        $script:CatMode = 'all'
$script:TweakListSig = ''
        try { if ($entry -and $entry.ContainsKey('Mode') -and $entry['Mode']) { $script:CatMode = [string]$entry['Mode'] } } catch { }
        $script:ViewMode = 'all'
        Show-TweakList
    }
})

$btnStageView = Get-Control 'btnStageView'
$btnStageView.Add_Click({
    foreach ($t in $script:VisibleTweaks) { if (-not $t.Applied) { $t.Staged = $true } }
    $script:ViewMode = 'staged'
    Show-TweakList
})
$btnClearStaged = Get-Control 'btnClearStaged'
$btnClearStaged.Add_Click({ foreach ($t in $script:VisibleTweaks) { $t.Staged = $false }; $script:ViewMode = 'all'; Show-TweakList })
$btnRun = Get-Control 'btnRun'
$btnRun.Add_Click({ Run-Batch @($script:Tweaks | Where-Object { $_.Staged -and $_.Cat -notlike 'Game:*' }) })

# Recommended: header-adjacent hero button on Home - paced, non-blocking runner
$script:ApplyRun = $null
$script:ApplyClose = $null
$script:ApplyHide = $null
function Finish-RecommendedRun {
    $run = $script:ApplyRun
    if ($run) { try { $run.Sw.Stop() } catch { } }
    try {
        $bar = Get-Control 'apBar'
        $bar.BeginAnimation([System.Windows.FrameworkElement]::WidthProperty, $null)
        $bar.Width = 360
        (Get-Control 'apDone').Visibility = 'Visible'
        if ($run) { (Get-Control 'apCurrent').Text = ('{0} applied, {1} failed in {2:mm\:ss}' -f $run.Ok, $run.Fail, $run.Sw.Elapsed) }
        $shT = Get-Control 'apShineT'
        $shT.BeginAnimation([System.Windows.Media.TranslateTransform]::XProperty, $null)
    } catch { }
    try { Update-Stats } catch { }
    try { $left = @(Get-Recommended | Where-Object { -not $_.Applied }).Count; $script:txtRecCount.Text = "$left remaining (safe essentials)" } catch { }
    try { Write-Log ("APPLY RECOMMENDED: done - {0} applied, {1} failed." -f $run.Ok, $run.Fail) '#4ADE80' } catch { }
    try { Show-TweakList } catch { }
    Save-Manifest
    $script:ApplyRun = $null
    Exit-Busy
    $closeTm = New-Object System.Windows.Threading.DispatcherTimer
    $closeTm.Interval = [TimeSpan]::FromMilliseconds(1700)
    $script:ApplyClose = $closeTm
    $closeTm.Add_Tick({
        $ct = $script:ApplyClose
        if ($ct) { $ct.Stop() }
        try {
            $lay = Get-Control 'applyLayer'
            $fd = New-Object System.Windows.Media.Animation.DoubleAnimation
            $fd.To = 0.0; $fd.Duration = [TimeSpan]::FromMilliseconds(220)
            $lay.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $fd)
            $hide = New-Object System.Windows.Threading.DispatcherTimer
            $script:ApplyHide = $hide
            $hide.Interval = [TimeSpan]::FromMilliseconds(240)
            $hide.Add_Tick({
                $h = $script:ApplyHide
                if ($h) { $h.Stop(); $script:ApplyHide = $null }
                try { (Get-Control 'applyLayer').Visibility = 'Collapsed' } catch { }
            })
            $hide.Start()
        } catch { }
        $script:ApplyClose = $null
    })
    $closeTm.Start()
}
function Start-RecommendedRun([bool]$Laptop = $false) {
    # claim the busy slot first: the startup sweep below writes to the log (pumps the dispatcher), and a
    # double-click on the button would otherwise start a second, overlapping run
    Enter-Busy 'Applying recommended setup'
    try {
    $rec = @(if ($Laptop) { Get-LaptopRecommended } else { Get-Recommended })
    foreach ($t in $script:Tweaks) { $t.Staged = $false }
    # Step 1 - startup sweep: disable every startup app BEFORE anything installs.
    try {
        $stMod = Get-ScriptVar 'Storage'
        $bk = Get-ScriptVar 'StStartupBackup'
        $enabled = @(& $stMod.GetStartupItems $bk | Where-Object { $_.Enabled -and -not $_.Protected -and -not $_.WinDisabled })
        if ($enabled.Count -gt 0) {
            Write-Log ("Step 1: disabling all {0} startup app(s) - restorable any time from the Storage hub." -f $enabled.Count) '#4ADE80'
            $nOk = 0
            foreach ($it in $enabled) { $msg = & $stMod.SetStartupState $it $false $bk; if ($msg -notmatch 'failed|Could not|Unknown') { $nOk++ } }
            try { Add-HistoryRecord 'Startup apps disabled (recommended run)' $nOk 0 'completed' } catch { }
            Write-Log ("Startup sweep done: {0} disabled." -f $nOk) '#4ADE80'
        } else {
            Write-Log 'Step 1: startup sweep - nothing left to disable.' '#CDD4EE'
        }
        # Heal: older ONYX builds swept Process Lasso / ParkControl too. Turn their startup entries back on.
        foreach ($it in @(& $stMod.GetStartupItems $bk | Where-Object { (-not $_.Enabled) -and ($_.Name -match '(?i)process ?lasso|processgovernor|park ?control') })) {
            $m2 = & $stMod.SetStartupState $it $true $bk
            if (-not $m2 -or $m2 -match '(?i)enabled|restored') { Write-Log ('Re-enabled startup entry: ' + $it.Name + ' (ONYX keeps Bitsum tools running).') '#4ADE80' }
        }
    } catch { Write-Log ('Startup sweep skipped: ' + $_.Exception.Message) '#FBBF24' }
    $queue = @($rec | Where-Object { -not $_.Applied })
    $splitQ = Split-HeavyQueue $queue
    $queue = @($splitQ.Light); $heavyRx = $splitQ.HeavyRx
    try {
        $flag = Join-Path $Root 'data\applytest.flag'
        if (Test-Path -LiteralPath $flag) { $n = [int](([IO.File]::ReadAllText($flag)).Trim()); $queue = @($queue | Select-Object -First $n) }
    } catch { }
    (Get-Control 'apDone').Visibility = 'Collapsed'
    (Get-Control 'apTitle').Text = $(if ($Laptop) { 'Applying laptop recommended setup' } else { 'Applying recommended setup' })
    (Get-Control 'apCurrent').Text = 'Preparing...'
    (Get-Control 'apCount').Text = ('0 / ' + $queue.Count)
    $bar = Get-Control 'apBar'
    $bar.BeginAnimation([System.Windows.FrameworkElement]::WidthProperty, $null)
    $bar.Width = 0
    try {
        $sv = New-Object System.Windows.Media.Animation.DoubleAnimation
        $sv.From = -70.0; $sv.To = 360.0; $sv.Duration = [TimeSpan]::FromMilliseconds(1300)
        $sv.RepeatBehavior = [System.Windows.Media.Animation.RepeatBehavior]::Forever
        $sv.EasingFunction = New-Ease 'EaseInOut'
        (Get-Control 'apShineT').BeginAnimation([System.Windows.Media.TranslateTransform]::XProperty, $sv)
    } catch { }
    $lay = Get-Control 'applyLayer'
    $lay.Visibility = 'Visible'
    $lay.Opacity = 0
    $fade = New-Object System.Windows.Media.Animation.DoubleAnimation
    $fade.From = 0.0; $fade.To = 1.0; $fade.Duration = [TimeSpan]::FromMilliseconds(180)
    $lay.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $fade)
    $script:ApplyRun = @{ Queue = $queue; Index = 0; Ok = 0; Fail = 0; Timer = $null; HeavyRx = $heavyRx; Sw = [System.Diagnostics.Stopwatch]::StartNew() }
    if ($queue.Count -eq 0) { Finish-RecommendedRun; return }
    Write-Log ("APPLY RECOMMENDED: applying {0} tweaks (sequential, UI stays live)..." -f $queue.Count) '#4ADE80'
    $tm = New-Object System.Windows.Threading.DispatcherTimer
    $tm.Interval = [TimeSpan]::FromMilliseconds(40)
    $script:ApplyRun.Timer = $tm
    $tm.Add_Tick({
        try {
            $run = $script:ApplyRun
            if (-not $run) { return }
            if ($run.InTick) { return }   # never two items at once while the dispatcher is pumped
            $run.InTick = $true
            if ($run.Index -ge $run.Queue.Count) { $run.Timer.Stop(); Finish-RecommendedRun; return }
            $t = $run.Queue[$run.Index]
            if ($run.HeavyRx -and ($t.Apply -match $run.HeavyRx)) { (Get-Control 'apCurrent').Text = ($t.Name + ' - installer running, this can take a minute...') }
            else { (Get-Control 'apCurrent').Text = $t.Name }
            $ok = Invoke-Tweak $t
            if ($ok) { $run.Ok++ } else { $run.Fail++ }
            $run.Index++
            if ($ok -and ($run.Ok % 10) -eq 0) { Save-Manifest }   # undo record survives a crash/power cut mid-run
            (Get-Control 'apCount').Text = ('{0} / {1}' -f $run.Index, $run.Queue.Count)
            $an = New-Object System.Windows.Media.Animation.DoubleAnimation
            $an.To = [double](360 * $run.Index / $run.Queue.Count)
            $an.Duration = [TimeSpan]::FromMilliseconds(180)
            (Get-Control 'apBar').BeginAnimation([System.Windows.FrameworkElement]::WidthProperty, $an)
        } catch { } finally { if ($run) { $run.InTick = $false } }
    })
    $tm.Start()
    } catch {
        Write-OnyxErrorLog 'recommended' $_
        $script:ApplyRun = $null
        Exit-Busy
        try { (Get-Control 'applyLayer').Visibility = 'Collapsed' } catch { }
        try { Write-Log ('Could not start the recommended setup: ' + $_.Exception.Message) '#F87171' } catch { }
    }
}
$btnRecommended = Get-Control 'btnRecommended'
$btnRecommended.Add_Click({
    if (Test-Busy) { Write-Log 'Another operation is running - try again in a moment.' '#FBBF24'; return }
    Start-RecommendedRun $false
})
$btnLaptopRecommended = Get-Control 'btnLaptopRecommended'
$btnLaptopRecommended.Add_Click({
    if (Test-Busy) { Write-Log 'Another operation is running - try again in a moment.' '#FBBF24'; return }
    Start-RecommendedRun $true
})

# ---------------- BIOS ADVISER / STORAGE HUB PAGES ----------------
$script:BiosBuilt = $false
function Build-BiosPage {
    # the adviser is modules\bios.ps1 (a stand-in that explains a missing file is used when it is absent)
    $pnl = $script:pnlBios
    if (-not $pnl -or $script:BiosBuilt) { return }
    $pnl.Children.Clear()
    & $script:BiosModule.Build $script:Sys $pnl $Root
    $script:BiosBuilt = $true
}
$script:StHubBuilt = $false
function Build-StorageHub {
    # the hub is modules\storage-hub.ps1 + storage-pro.ps1 + junk.ps1, loaded with modules\storage-ui.ps1
    if ($script:StHubBuilt) { return }
    if (-not (Get-Control 'stPanelDeep')) { return }
    $ready = [bool](Get-Command Initialize-StorageHub -ErrorAction SilentlyContinue)
    try { (Get-Control 'bdJunkLog').Visibility = $(if ($ready) { 'Visible' } else { 'Collapsed' }) } catch { }
    if (-not $ready) { return }
    Initialize-StorageHub
    try { Show-Junk } catch { }
    $script:StHubBuilt = $true
}

# ---------------- OPEN SOURCE ----------------
$script:OnyxRepoUrl = 'https://github.com/cytusmc-arch/onyxtweaks'
function Open-OnyxLink([string]$url) {
    try { Start-Process $url } catch { Write-Log ('Could not open ' + $url + ': ' + $_.Exception.Message) '#F87171' }
}
try { (Get-Control 'btnOssSource').Add_Click({ Open-OnyxLink $script:OnyxRepoUrl }) } catch { }
try { (Get-Control 'btnOssIssue').Add_Click({ Open-OnyxLink ($script:OnyxRepoUrl + '/issues') }) } catch { }

# ---------------- HOME ----------------
$script:Presets = @(
    @{ Name = 'Mouse and Input';       Desc = 'Mouse accel off, USB power management, keyboard speed, MSI mode for USB.'; Filter = { param($t) $t.Cat -eq 'Input & Peripherals' } }
    @{ Name = 'GPU (your card)';       Desc = 'Every GPU tweak matched to your card: driver, DWM, scheduler, telemetry.'; Filter = { param($t) ($t.Tag -match 'GPU') -or ($t.Cat -match 'GPU') } }
    @{ Name = 'CPU and Power';         Desc = 'Process Lasso installer + walkthrough, boost responsiveness, idle states, parking, scheduler.'; Filter = { param($t) ($t.Tag -match 'CPU') -or ($t.Cat -in 'Power & CPU','CPU (vendor)') } }
    @{ Name = 'eGPU and Thunderbolt';  Desc = 'Thunderbolt/USB4 power fixes and eGPU per-app preference guidance.'; Filter = { param($t) $t.Cat -eq 'eGPU & Thunderbolt' } }
    @{ Name = 'Network and Ping';      Desc = 'Nagle, DNS, interrupt moderation, LSO/RSC, CTCP, LLMNR, DNS priority.'; Filter = { param($t) $t.Cat -eq 'Network & Latency' } }
    @{ Name = 'Debloat Services';      Desc = 'The full service trim: telemetry hosts, Xbox, fax, maps, retail, WER, DiagTrack.'; Filter = { param($t) $t.Cat -eq 'Services Debloat' } }
    @{ Name = 'Privacy and Telemetry'; Desc = 'Kill data collection, ads in Start/Settings, activity history, CEIP tasks.'; Filter = { param($t) $t.Cat -eq 'Privacy & Telemetry' } }
    @{ Name = 'Memory and Kernel';     Desc = 'Memory compression, svchost merge, priority separation, MMCSS, BCD timer tweaks.'; Filter = { param($t) ($t.Cat -eq 'Memory & System') -or ($t.Cat -match 'Kernel') } }
    @{ Name = 'Everything SAFE';       Desc = 'Stage every Safe-tier tweak for this system. The one-click sensible option.'; Filter = { param($t) $t.Risk -eq 'Safe' } }
    @{ Name = 'Fortnite full setup';   Desc = 'Stages the validated Fortnite set (Game Profiles tab): priority, driver profile, config.'; Filter = { param($t) $t.Cat -eq 'Game: Fortnite' } }
)
function Build-Home {
    $wrap = Get-Control 'pnlPresets'
    if (-not $wrap) { $wrap = (Get-Control 'pageHome').Children | Where-Object { $_ -is [System.Windows.Controls.WrapPanel] } | Select-Object -First 1 }
    if (-not $wrap) { return }
    $wrap.Children.Clear()
    foreach ($p in $script:Presets) {
        $cnt = 0
        foreach ($t in $script:Tweaks) { if ((& $p.Filter $t) -and $t.Risk -ne 'Risky' -and $t.Cat -ne 'External Tools') { $cnt++ } }
        $btn = New-Object System.Windows.Controls.Button
        $btn.Style = $window.Resources['HomeBtn']
        $btn.SetResourceReference([System.Windows.FrameworkElement]::WidthProperty, 'PresetW')
        $btn.Height = 112; $btn.Margin = '0,0,12,12'; $btn.HorizontalAlignment = 'Left'; $btn.VerticalContentAlignment = 'Stretch'
        $btn.ToolTip = ('Stage these ' + $cnt + ' tweaks on Optimisations - nothing applies until you press Run staged.')
        $sp = New-Object System.Windows.Controls.DockPanel
        $t1 = New-Object System.Windows.Controls.TextBlock
        $t1.Text = $p.Name; $t1.FontSize = 13.5; $t1.FontWeight = 'SemiBold'; $t1.Foreground = Br 'EEF1FC'
        [System.Windows.Controls.DockPanel]::SetDock($t1, 'Top')
        [void]$sp.Children.Add($t1)
        $t3 = New-Object System.Windows.Controls.TextBlock
        $t3.Text = $(if ($cnt -eq 1) { '1 tweak  -  Safe + Medium' } else { "$cnt tweaks  -  Safe + Medium" }); $t3.FontSize = 11; $t3.Foreground = Br $(if ($cnt -gt 0) { '9A8BD9' } else { '565C76' })
        [System.Windows.Controls.DockPanel]::SetDock($t3, 'Bottom')
        [void]$sp.Children.Add($t3)
        $t2 = New-Object System.Windows.Controls.TextBlock
        $t2.Text = $p.Desc; $t2.FontSize = 12; $t2.TextWrapping = 'Wrap'; $t2.Margin = '0,5,0,6'; $t2.Foreground = Br '878DAB'
        $t2.MaxHeight = 34; $t2.TextTrimming = 'CharacterEllipsis'; $t2.LineHeight = 17
        [void]$sp.Children.Add($t2)
        $btn.Content = $sp
        $btn.Tag = $p
        $btn.Add_Click({
            $preset = $this.Tag
            foreach ($t in $script:Tweaks) { $t.Staged = $false }
            $n = 0
            foreach ($t in $script:Tweaks) { if ((& $preset.Filter $t) -and $t.Risk -ne 'Risky' -and $t.Cat -ne 'External Tools') { $t.Staged = $true; $n++ } }
            $script:ViewMode = 'staged'
            $script:txtSearch.Text = ''
            $isGame = @($script:Tweaks | Where-Object { $_.Staged -and $_.Cat -like 'Game:*' }).Count
            Show-Page $(if ($isGame -gt 0 -and $preset.Name -eq 'Fortnite full setup') { 'Games' } else { 'Tweaks' })
            Show-TweakList
            Write-Log ("Helper preset [{0}]: {1} tweaks staged. Press RUN STAGED." -f $preset.Name, $n) '#DBE3FB'
        })
        [void]$wrap.Children.Add($btn)
    }
    $rc = @(Get-Recommended).Count
    $script:txtRecCount.Text = "$rc Safe tweaks  -  startup-app sweep first, Process Lasso installed last  -  every change can be reverted from Log"
}

# ---------------- JUNK ----------------
function Write-JunkLog($m) { $script:txtJunkLog.AppendText("$m`r`n"); $script:txtJunkLog.ScrollToEnd(); Flush-UI }
$script:JunkSync = $false
$script:JunkCollapsed = @{}
$script:btnJunkClean = Get-Control 'btnJunkClean'
function Update-JunkSummary {
    $sel = @($script:Junk | Where-Object { $_.Checked })
    $selBytes = 0; foreach ($j in $sel) { $selBytes += $j.Bytes }
    $totBytes = 0; foreach ($j in $script:Junk) { $totBytes += $j.Bytes }
    $scanned = @($script:Junk | Where-Object { $_.SizeText -ne 'not scanned' }).Count
    if ($scanned -eq 0) {
        $script:txtJunkTotal.Text = ("{0} targets - press SCAN SIZES" -f $script:Junk.Count)
    } else {
        $script:txtJunkTotal.Text = ("selected {0} of {1} - {2:N1} MB of {3:N1} MB total" -f $sel.Count, $script:Junk.Count, ($selBytes/1MB), ($totBytes/1MB))
    }
    if ($script:btnJunkClean) { $script:btnJunkClean.Content = if ($sel.Count -gt 0) { "CLEAN $($sel.Count) SELECTED" } else { "CLEAN SELECTED" } }
}
function Build-JunkRow($j) {
    $b = New-Object System.Windows.Controls.Border
    $b.Background = Br '0C0C10'; $b.BorderBrush = Br '1B1B20'
    $b.BorderThickness = '0,0,0,1'; $b.Padding = '12,8'
    $g = New-Object System.Windows.Controls.Grid
    $c0 = New-Object System.Windows.Controls.ColumnDefinition; $c0.Width = '*'
    $c1 = New-Object System.Windows.Controls.ColumnDefinition; $c1.Width = 'Auto'
    $g.ColumnDefinitions.Add($c0); $g.ColumnDefinitions.Add($c1)
    $left = New-Object System.Windows.Controls.StackPanel
    $row = New-Object System.Windows.Controls.StackPanel
    $row.Orientation = 'Horizontal'
    $cb = New-Object System.Windows.Controls.CheckBox
    $cb.IsChecked = [bool]$j.Checked
    $cb.VerticalAlignment = 'Center'
    $cb.Tag = $j
    $cb.Add_Click({
        if (-not $script:JunkSync) {
            $j2 = $this.Tag
            $j2.Checked = ($this.IsChecked -eq $true)
            Update-JunkSummary
        }
    })
    [void]$row.Children.Add($cb)
    $j | Add-Member NoteProperty RowCb $cb -Force
    $risk = New-Object System.Windows.Controls.TextBlock
    $risk.Text = " $($j.Risk) "; $risk.FontSize = 10; $risk.FontWeight = 'Bold'
    $risk.Background = Br $j.Risk; $risk.Foreground = Br '0A0A0C'
    $risk.Padding = '6,2'; $risk.Margin = '10,0,0,0'; $risk.VerticalAlignment = 'Center'
    [void]$row.Children.Add($risk)
    $nm = New-Object System.Windows.Controls.TextBlock
    $nm.Text = $j.Name; $nm.FontWeight = 'SemiBold'; $nm.FontSize = 13
    $nm.Foreground = Br 'EEF1FC'; $nm.Margin = '10,0,0,0'; $nm.VerticalAlignment = 'Center'
    [void]$row.Children.Add($nm)
    [void]$left.Children.Add($row)
    $d = New-Object System.Windows.Controls.TextBlock
    $d.Text = $j.Desc; $d.FontSize = 11.5; $d.TextWrapping = 'Wrap'
    $d.Margin = '30,3,0,0'; $d.Foreground = Br '6F7590'
    [void]$left.Children.Add($d)
    [void]$g.Children.Add($left)
    $sz = New-Object System.Windows.Controls.TextBlock
    $sz.Text = $j.SizeText; $sz.Margin = '14,0,0,0'; $sz.FontSize = 12.5
    $sz.Foreground = if ($j.SizeText -eq 'action') { Br 'FBBF24' } else { Br 'DBE3FB' }; $sz.VerticalAlignment = 'Top'
    [System.Windows.Controls.Grid]::SetColumn($sz, 1)
    [void]$g.Children.Add($sz)
    $b.Child = $g
    return $b
}
function Show-Junk {
    $cards = @()
    $script:pnlJunk.Children.Clear()
    foreach ($grp in @($script:Junk | Group-Object Group)) {
        $items = @($grp.Group)
        $gSel = @($items | Where-Object { $_.Checked }).Count
        $gBytes = 0; foreach ($jj in $items) { $gBytes += $jj.Bytes }
        $collapsed = [bool]$script:JunkCollapsed[$grp.Name]
        $h = New-Object System.Windows.Controls.Border
        $h.Background = Br '0C0C10'; $h.CornerRadius = '8'; $h.Padding = '10,8'; $h.Margin = '0,12,0,6'
        $hg = New-Object System.Windows.Controls.Grid
        $hc0 = New-Object System.Windows.Controls.ColumnDefinition; $hc0.Width = 'Auto'
        $hc1 = New-Object System.Windows.Controls.ColumnDefinition; $hc1.Width = '*'
        $hc2 = New-Object System.Windows.Controls.ColumnDefinition; $hc2.Width = 'Auto'
        $hg.ColumnDefinitions.Add($hc0); $hg.ColumnDefinitions.Add($hc1); $hg.ColumnDefinitions.Add($hc2)
        $gcb = New-Object System.Windows.Controls.CheckBox
        $gcb.IsChecked = ($gSel -eq $items.Count -and $items.Count -gt 0)
        $gcb.VerticalAlignment = 'Center'
        $gcb.Tag = $grp.Name
        $gcb.ToolTip = 'select all in group'
        $gcb.Add_Click({
            if (-not $script:JunkSync) {
                $gn = $this.Tag
                $nv = ($this.IsChecked -eq $true)
                $script:JunkSync = $true
                foreach ($j2 in $script:Junk) { if ($j2.Group -eq $gn) { $j2.Checked = $nv; if ($j2.RowCb) { $j2.RowCb.IsChecked = $nv } } }
                $script:JunkSync = $false
                Update-JunkSummary
            }
        })
        [void]$hg.Children.Add($gcb)
        $chev = if ($collapsed) { '  >  ' } else { '  v  ' }
        $ht = New-Object System.Windows.Controls.TextBlock
        $ht.Text = ($chev + $grp.Name.ToUpper() + "  ")
        $ht.FontSize = 12; $ht.FontWeight = 'Bold'; $ht.Foreground = Br 'DBE3FB'
        $ht.VerticalAlignment = 'Center'; $ht.Margin = '8,0,0,0'; $ht.Cursor = 'Hand'
        $ht.Tag = $grp.Name
        $ht.ToolTip = 'click to collapse / expand'
        $ht.Add_MouseLeftButtonUp({
            $gn2 = $this.Tag
            $script:JunkCollapsed[$gn2] = -not [bool]$script:JunkCollapsed[$gn2]
            Show-Junk
        })
        [System.Windows.Controls.Grid]::SetColumn($ht, 1)
        [void]$hg.Children.Add($ht)
        $gsum = New-Object System.Windows.Controls.TextBlock
        $gsum.Text = ("{0}/{1} selected - {2:N1} MB" -f $gSel, $items.Count, ($gBytes/1MB))
        $gsum.FontSize = 11; $gsum.Foreground = Br '878DAB'; $gsum.VerticalAlignment = 'Center'
        [System.Windows.Controls.Grid]::SetColumn($gsum, 2)
        [void]$hg.Children.Add($gsum)
        $h.Child = $hg
        $cards += $h
        if (-not $collapsed) {
            foreach ($j in $items) { $cards += (Build-JunkRow $j) }
        }
    }
    Start-ChunkedFill 'junk' $script:pnlJunk $cards
    Update-JunkSummary
}
$btnJunkScan = Get-Control 'btnJunkScan'
$script:JunkScanRun = $null
$script:JunkMeasRs = $null
$script:JunkMeasWrap = @'
param($scrText, $it)
$sb = [scriptblock]::Create($scrText)
& $sb $it
$it
'@
function Start-JunkMeasureJob($j) {
    # Pure-path measures run OFF the UI thread so giant trees (WinSxS, Downloads, Installer) can't freeze the window.
    try {
        if (-not $script:JunkMeasRs) {
            $script:JunkMeasRs = [runspacefactory]::CreateRunspace()
            $script:JunkMeasRs.Open()
        }
        $txt = [string]$j.Measure
        if (-not $txt -or $txt -match '\$script:') { return $null }
        $clone = [pscustomobject]@{ Group = $j.Group; Name = $j.Name; Desc = $j.Desc; Risk = $j.Risk; Default = $j.Default; Paths = @($j.Paths); Bytes = [int64]0; SizeText = 'not scanned'; Special = $null; Scan = $null; Checked = $false }
        $ps = [powershell]::Create()
        $ps.Runspace = $script:JunkMeasRs
        [void]$ps.AddScript($script:JunkMeasWrap).AddArgument($txt).AddArgument($clone)
        $h = $ps.BeginInvoke()
        return @{ PS = $ps; H = $h }
    } catch { return $null }
}
function Start-JunkScanPaced {
    $btnJunkScan.IsEnabled = $false
    Enter-Busy 'Scanning junk targets'
    Write-JunkLog ("Scanning {0} targets (large caches take a moment)..." -f $script:Junk.Count)
    $script:JunkScanRun = @{ List = @($script:Junk); I = 0; Done = 0; Job = $null; JobItem = $null; JobSw = $null; Tm = $null }
    $tm = New-Object System.Windows.Threading.DispatcherTimer
    $tm.Interval = [TimeSpan]::FromMilliseconds(30)
    $script:JunkScanRun.Tm = $tm
    $tm.Add_Tick({
        $r = $script:JunkScanRun
        if (-not $r) { try { $this.Stop() } catch { }; return }
        if ($r.Job) {
            $state = 'Running'
            try { $state = $r.Job.PS.InvocationStateInfo.State } catch { $state = 'Failed' }
            if ($state -eq 'Completed') {
                $res = $null
                try { $res = @($r.Job.PS.EndInvoke($r.Job.H)) | Select-Object -First 1 } catch { }
                try { $r.Job.PS.Dispose() } catch { }
                if ($res -and $r.JobItem) { try { $r.JobItem.Bytes = [int64]$res.Bytes; $r.JobItem.SizeText = [string]$res.SizeText } catch { } }
                $r.Job = $null; $r.JobItem = $null; $r.JobSw = $null
                $r.Done++
            } elseif ($state -eq 'Failed' -or $state -eq 'Stopped') {
                try { $r.Job.PS.Dispose() } catch { }
                $ji = $r.JobItem
                if ($ji) { try { & $ji.Measure $ji } catch { } }
                $r.Job = $null; $r.JobItem = $null; $r.JobSw = $null
                $r.Done++
            } elseif ($r.JobSw -and $r.JobSw.Elapsed.TotalSeconds -gt 45) {
                try { $r.Job.PS.Stop() } catch { }
                try { $r.Job.PS.Dispose() } catch { }
                if ($r.JobItem) { try { $r.JobItem.SizeText = 'timed out (too many files)' } catch { } }
                $r.Job = $null; $r.JobItem = $null; $r.JobSw = $null
                $r.Done++
            } else { return }
        }
        while (-not $r.Job -and $r.I -lt $r.List.Count) {
            $j = $r.List[$r.I]; $r.I++
            $pure = ($null -eq $j.Scan) -and ($null -ne $j.Measure) -and (@($j.Paths).Count -gt 0)
            if ($pure) {
                $job = Start-JunkMeasureJob $j
                if ($job) { $r.Job = $job; $r.JobItem = $j; $r.JobSw = [System.Diagnostics.Stopwatch]::StartNew(); continue }
            }
            try { & $j.Measure $j } catch { }
            $r.Done++
        }
        if ($r.Job) { return }
        if ($r.I -ge $r.List.Count) {
            try { $r.Tm.Stop() } catch { }
            $script:JunkScanRun = $null
            Show-Junk
            Write-JunkLog 'Scan complete.'
            $btnJunkScan.IsEnabled = $true
            Exit-Busy
            return
        }
    })
    $tm.Start()
}
$btnJunkScan.Add_Click({
    if (Test-Busy) { Write-JunkLog 'Another operation is running - try again in a moment.'; return }
    Start-JunkScanPaced
})
$btnJunkSafe = Get-Control 'btnJunkSafe'
$btnJunkSafe.Add_Click({
    $script:JunkSync = $true
    foreach ($j in $script:Junk) { if ($j.Risk -eq 'Safe') { $j.Checked = $true; if ($j.RowCb) { $j.RowCb.IsChecked = $true } } }
    $script:JunkSync = $false
    Update-JunkSummary
})
$btnJunkNone = Get-Control 'btnJunkNone'
$btnJunkNone.Add_Click({
    $script:JunkSync = $true
    foreach ($j in $script:Junk) { $j.Checked = $false; if ($j.RowCb) { $j.RowCb.IsChecked = $false } }
    $script:JunkSync = $false
    Update-JunkSummary
})
$btnJunkClean = $script:btnJunkClean
$script:JunkCleanRun = $null
function Start-JunkCleanPaced($sel) {
    Enter-Busy ('Cleaning ' + $sel.Count + ' junk targets')
    Write-JunkLog ("Cleaning {0} selected targets (sequential, UI stays live)..." -f $sel.Count)
    $btn = Get-Control 'btnJunkClean'
    if ($btn) { $btn.IsEnabled = $false }
    $script:JunkCleanRun = @{ Sel = @($sel); I = 0; Ok = 0; Bytes = [int64]0; Phase = 1; Tm = $null; Sw = [System.Diagnostics.Stopwatch]::StartNew() }
    $tm = New-Object System.Windows.Threading.DispatcherTimer
    $tm.Interval = [TimeSpan]::FromMilliseconds(40)
    $script:JunkCleanRun.Tm = $tm
    $tm.Add_Tick({
        $r = $script:JunkCleanRun
        if (-not $r) { try { $this.Stop() } catch { }; return }
        if ($r.Phase -eq 1) {
            if ($r.I -lt $r.Sel.Count) {
                $j = $r.Sel[$r.I]; $r.I++
                Write-JunkLog "Cleaning: $($j.Name)"
                try {
                    & $j.Measure $j
                    try { $r.Bytes += [int64]$j.Bytes } catch { }
                    $res = @(& $j.Clean $j 2>&1)
                    foreach ($rr in $res) { $rs = "$rr".Trim(); if ($rs -and $rs -notmatch '^\d+$') { Write-JunkLog ("    " + $rs) } }
                    Write-JunkLog ("[OK] {0}" -f $j.Name)
                    $r.Ok++
                } catch { Write-JunkLog ("[FAIL] {0}: {1}" -f $j.Name, $_.Exception.Message) }
            } else {
                $r.Phase = 2; $r.I = 0
                Write-JunkLog 'Done. Rescanning...'
            }
            return
        }
        if ($r.I -lt $script:Junk.Count) {
            $j = $script:Junk[$r.I]; $r.I++
            try { & $j.Measure $j } catch { }
            return
        }
        try { $r.Tm.Stop() } catch { }
        $script:JunkCleanRun = $null
        Show-Junk
        try { Add-HistoryRecord 'Deep cleanup' $r.Ok $r.Bytes 'completed' } catch { }
        Write-JunkLog ("Cleanup done: {0} targets in {1:mm\:ss}." -f $r.Ok, $r.Sw.Elapsed)
        try { $b2 = Get-Control 'btnJunkClean'; if ($b2) { $b2.IsEnabled = $true } } catch { }
        Exit-Busy
    })
    $tm.Start()
}
$btnJunkClean.Add_Click({
    $sel = @($script:Junk | Where-Object { $_.Checked })
    if ($sel.Count -eq 0) { Write-JunkLog 'Nothing selected.'; return }
    if (Test-Busy) { Write-JunkLog 'Another operation is running - try again in a moment.'; return }
    $slow = @($sel | Where-Object { ($_.Desc -match '5-20 min') -or ($_.Name -match 'DISM|Component cleanup') })
    if ($slow.Count -gt 0) {
        $slowTxt = (($slow | ForEach-Object { ' - ' + $_.Name }) -join [Environment]::NewLine)
        Show-Confirm 'Slow cleanup ahead' ("Selected cleanup includes item(s) that can take 5-20 minutes:" + [Environment]::NewLine + $slowTxt + [Environment]::NewLine + [Environment]::NewLine + 'The window stays usable while it runs; progress goes to the junk log.') { Start-JunkCleanPaced $sel }.GetNewClosure()
        return
    }
    Start-JunkCleanPaced $sel
})

# ---------------- STORAGE HUB UI ----------------
. (Join-Path $Root 'modules\storage-ui.ps1')

# ---------------- HOME MONITOR ----------------
. (Join-Path $Root 'modules\home-monitor.ps1')
. (Join-Path $Root 'modules\assistant.ps1')

# ---------------- APP REMOVER ----------------
$script:AppObjects = New-Object System.Collections.ArrayList
function Set-AppsPlaceholder([string]$msg) {
    $script:pnlApps.Children.Clear()
    $t = New-Object System.Windows.Controls.TextBlock
    $t.Text = $msg; $t.Foreground = Br '6F7590'; $t.FontSize = 12.5; $t.Margin = '2,10,0,0'; $t.TextWrapping = 'Wrap'
    [void]$script:pnlApps.Children.Add($t)
}
function Show-Apps {
    $script:pnlApps.Children.Clear()
    if ($script:AppObjects.Count -eq 0) { Set-AppsPlaceholder 'Nothing removable found.'; return }
    $cards = @()
    foreach ($a in $script:AppObjects) { $cards += (Build-AppRow $a) }
    Start-ChunkedFill 'apps' $script:pnlApps $cards
}
function Build-AppRow($a) {
    $b = New-Object System.Windows.Controls.Border
    $b.BorderBrush = Br '1B1B20'; $b.BorderThickness = '0,0,0,1'; $b.Padding = '10,7'
    $row = New-Object System.Windows.Controls.StackPanel
    $row.Orientation = 'Horizontal'
    $cb = New-Object System.Windows.Controls.CheckBox
    $cb.Add_Checked({ $a.Checked = $true }.GetNewClosure()); $cb.Add_Unchecked({ $a.Checked = $false }.GetNewClosure())
    $cb.VerticalAlignment = 'Center'
    [void]$row.Children.Add($cb)
    $risk = New-Object System.Windows.Controls.TextBlock
    $risk.Text = " $($a.Risk) "; $risk.FontSize = 10.5; $risk.FontWeight = 'Bold'
    $risk.Background = Br $a.Risk; $risk.Foreground = Br '0A0A0C'; $risk.Padding = '5,2'; $risk.Margin = '12,0,0,0'; $risk.VerticalAlignment = 'Center'
    [void]$row.Children.Add($risk)
    $nm = New-Object System.Windows.Controls.TextBlock
    $nm.Text = "$($a.Name)  [$($a.Type)]"; $nm.Margin = '12,0,0,0'; $nm.FontWeight = 'SemiBold'; $nm.Foreground = Br 'EEF1FC'; $nm.VerticalAlignment = 'Center'
    [void]$row.Children.Add($nm)
    $pb = New-Object System.Windows.Controls.TextBlock
    $pb.Text = "   $($a.Publisher)"; $pb.Foreground = Br '6F7590'; $pb.VerticalAlignment = 'Center'
    [void]$row.Children.Add($pb)
    $b.Child = $row
    return $b
}
Set-AppsPlaceholder 'Press "Scan installed apps" to list programs and Store apps you can remove.'
$btnAppScan = Get-Control 'btnAppScan'
$btnAppScan.Add_Click({
    if (Test-Busy) { Write-Log 'Another operation is running - try again in a moment.' '#FBBF24'; return }
    $btnAppScan.IsEnabled = $false
    Enter-Busy 'Scanning installed apps'
    try {
        $script:AppObjects.Clear()
        Write-Log 'Scanning installed apps...'
        & $script:AppsModule.Scan $script:AppObjects
        Show-Apps
        $script:txtAppInfo.Text = "$($script:AppObjects.Count) removable items"
        Write-Log "Found $($script:AppObjects.Count) removable items."
    } catch {
        Write-OnyxErrorLog 'apps' $_
        Write-Log ('App scan failed: ' + $_.Exception.Message) '#F87171'
    } finally {
        $btnAppScan.IsEnabled = $true
        Exit-Busy
    }
})
$btnAppRemove = Get-Control 'btnAppRemove'
$btnAppRemove.Add_Click({
    $sel = @($script:AppObjects | Where-Object { $_.Checked })
    if ($sel.Count -eq 0) { Write-Log 'No apps selected.' '#FBBF24'; return }
    if (Test-Busy) { Write-Log 'Another operation is running - try again in a moment.' '#FBBF24'; return }
    $traces = (Get-Control 'chkTraces').IsChecked
    Enter-Busy ('Removing ' + $sel.Count + ' app(s)')
    $script:AppRemoveRun = @{ Sel = $sel; I = 0; Traces = [bool]$traces; Tm = $null }
    $tm = New-Object System.Windows.Threading.DispatcherTimer
    $tm.Interval = [TimeSpan]::FromMilliseconds(40)
    $script:AppRemoveRun.Tm = $tm
    $tm.Add_Tick({
        $r = $script:AppRemoveRun
        if (-not $r) { try { $this.Stop() } catch { }; return }
        if ($r.I -ge $r.Sel.Count) {
            try { $r.Tm.Stop() } catch { }
            $script:AppRemoveRun = $null
            Write-Log 'Removal pass complete. Reboot clears any in-use leftovers.'
            Exit-Busy
            return
        }
        $a = $r.Sel[$r.I]; $r.I++
        Write-Log ("Removing: {0}" -f $a.Name) '#FBBF24'
        try { & $script:AppsModule.Remove $a $r.Traces; Write-Log ("[OK] {0}" -f $a.Name) '#4ADE80' }
        catch { Write-Log ("[FAIL] {0}: {1}" -f $a.Name, $_.Exception.Message) '#F87171' }
    })
    $tm.Start()
})

# ---------------- APP STORE ----------------
$script:StoreCards = @{}
$script:StoreSig = ''
function Build-StoreCard($a) {
    $card = New-Object System.Windows.Controls.Border
    $card.Style = $window.Resources['TweakCard']
    $card.SetResourceReference([System.Windows.FrameworkElement]::WidthProperty, 'StoreCardW')
    $card.Height = 118
    $sp = New-Object System.Windows.Controls.DockPanel
    $top = New-Object System.Windows.Controls.DockPanel
    [System.Windows.Controls.DockPanel]::SetDock($top, 'Top')
    $cat = New-Object System.Windows.Controls.TextBlock
    $cat.Text = $a.Cat; $cat.FontSize = 10.5; $cat.Foreground = Br '565C76'; $cat.VerticalAlignment = 'Center'; $cat.Margin = '10,0,0,0'
    [System.Windows.Controls.DockPanel]::SetDock($cat, 'Right')
    [void]$top.Children.Add($cat)
    $nm = New-Object System.Windows.Controls.TextBlock
    $nm.Text = $a.Name; $nm.FontSize = 13; $nm.FontWeight = 'SemiBold'
    $nm.Foreground = Br 'EEF1FC'; $nm.TextTrimming = 'CharacterEllipsis'
    [void]$top.Children.Add($nm)
    [void]$sp.Children.Add($top)
    $btn = New-Object System.Windows.Controls.Button
    $btn.Style = $window.Resources['GhostBtn']
    $btn.Content = 'Install'
    $btn.Padding = '12,4'; $btn.MinHeight = 28; $btn.FontSize = 12; $btn.HorizontalAlignment = 'Left'
    [System.Windows.Automation.AutomationProperties]::SetName($btn, ('Install ' + $a.Name))
    [System.Windows.Controls.DockPanel]::SetDock($btn, 'Bottom')
    $d = New-Object System.Windows.Controls.TextBlock
    $d.Text = $a.Desc; $d.FontSize = 12; $d.TextWrapping = 'Wrap'; $d.LineHeight = 16.5
    $d.MaxHeight = 33; $d.TextTrimming = 'CharacterEllipsis'; $d.Margin = '0,5,0,8'; $d.Foreground = Br '878DAB'
    $btn.Tag = $a
    $btn.Add_Click({
        if (Test-Busy) { Write-Log 'Another operation is running - try again in a moment.' '#FBBF24'; return }
        $a2 = $this.Tag
        $btn2 = $this
        $btn2.IsEnabled = $false; $btn2.Content = 'Installing...'
        Enter-Busy ('Installing ' + $a2.Name)   # before Flush-UI, so a quick second click is refused
        Flush-UI
        Write-Log ("[STORE] installing {0} ({1}) via winget (background - UI stays live)..." -f $a2.Name, $a2.Winget) '#DBE3FB'
        try {
            # winget is missing on LTSC/Server/N editions and old Win10 builds, and is per-user (an elevated
            # different admin account may not have it) - say so plainly instead of a raw "file not found"
            $wgExe = $null
            try { $wgExe = (Get-Command 'winget.exe' -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source } catch { }
            if (-not $wgExe) { $wgLocal = Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps\winget.exe'; if (Test-Path -LiteralPath $wgLocal) { $wgExe = $wgLocal } }
            if (-not $wgExe) { throw 'winget (App Installer) is not available on this PC. Install "App Installer" from the Microsoft Store, or install the app from its own website.' }
            $proc = Start-Process -FilePath $wgExe -ArgumentList @('install','--id',$a2.Winget,'-e','--silent','--accept-package-agreements','--accept-source-agreements') -WindowStyle Hidden -PassThru -ErrorAction Stop
        } catch {
            Write-Log ("[STORE] FAIL: " + $_.Exception.Message) '#F87171'
            $btn2.IsEnabled = $true; $btn2.Content = 'Install'
            Exit-Busy
            return
        }
        $script:StoreInstall = @{ Proc = $proc; Btn = $btn2; Name = $a2.Name; Tm = $null }
        $tm = New-Object System.Windows.Threading.DispatcherTimer
        $tm.Interval = [TimeSpan]::FromMilliseconds(600)
        $script:StoreInstall.Tm = $tm
        $tm.Add_Tick({
            $r = $script:StoreInstall
            if (-not $r) { try { $this.Stop() } catch { }; return }
            $done = $false
            try { $done = $r.Proc.HasExited } catch { $done = $true }
            if (-not $done) { return }
            try { $r.Tm.Stop() } catch { }
            $script:StoreInstall = $null
            $code = -1
            try { $code = $r.Proc.ExitCode } catch { }
            if ($code -eq 0) { Write-Log ("[STORE] done: {0} installed." -f $r.Name) '#4ADE80'; $r.Btn.Content = 'Installed' }
            else { Write-Log ("[STORE] {0} finished with code {1} (already installed or needs a retry)." -f $r.Name, $code) '#FBBF24'; $r.Btn.Content = 'Retry' }
            $r.Btn.IsEnabled = $true
            Exit-Busy
        })
        $tm.Start()
    })
    [void]$sp.Children.Add($btn)
    [void]$sp.Children.Add($d)
    $card.ToolTip = ($a.Name + "`n`n" + $a.Desc + "`n`nwinget id: " + $a.Winget)
    $card.Child = $sp
    return $card
}
$script:txtStoreSearch = Get-Control 'txtStoreSearch'
$script:StoreCatSel = 'All categories'
function Build-StoreCats {
    $script:pnlStoreCats.Children.Clear()
    $all = @('All categories') + @($script:StoreApps | Select-Object -ExpandProperty Cat -Unique | Sort-Object)
    foreach ($sc in $all) {
        $n = if ($sc -eq 'All categories') { $script:StoreApps.Count } else { @($script:StoreApps | Where-Object { $_.Cat -eq $sc }).Count }
        $sb = New-Object System.Windows.Controls.Button
        $sb.Style = $window.Resources['GhostBtn']
        $sb.Content = $(if ($sc -eq 'All categories') { "All  $n" } else { "$sc  $n" })
        $sb.Margin = '0,0,6,6'; $sb.Padding = '11,5'; $sb.MinHeight = 28; $sb.FontSize = 12
        $sb.Tag = $sc
        if ($sc -eq $script:StoreCatSel) { $sb.Background = Br '1A1726'; $sb.Foreground = Br 'B9A8FF' }
        $sb.Add_Click({ $script:StoreCatSel = $this.Tag; Build-StoreCats; Show-Store })
        [void]$script:pnlStoreCats.Children.Add($sb)
    }
}
function Show-Store {
    $cat = $script:StoreCatSel
    $q = $script:txtStoreSearch.Text.Trim()
    $sig = "$cat|$q"
    if ($script:StoreSig -eq $sig -and $script:pnlStore.Children.Count -gt 0 -and -not $script:Fills.ContainsKey('store')) { return }
    $script:StoreSig = $sig
    $script:pnlStore.Children.Clear()
    $cards = @()
    foreach ($a in $script:StoreApps) {
        if ($cat -ne 'All categories' -and $a.Cat -ne $cat) { continue }
        if ($q.Length -ge 2 -and $a.Name -notmatch [regex]::Escape($q) -and $a.Desc -notmatch [regex]::Escape($q)) { continue }
        $card = $script:StoreCards[$a.Name]
        if ($card) { $cards += $card }
    }
    if ($cards.Count -eq 0) {
        $empty = New-Object System.Windows.Controls.TextBlock
        $empty.Text = 'No apps match. Try a different search or pick another category.'
        $empty.Foreground = Br '6F7590'; $empty.FontSize = 12.5; $empty.Margin = '2,10,0,0'; $empty.TextWrapping = 'Wrap'
        [void]$script:pnlStore.Children.Add($empty)
    } else {
        $script:StorePaging = @{ Cards = $cards; Shown = [Math]::Min(48, $cards.Count) }
        Start-ChunkedFill 'store' $script:pnlStore @($cards[0..($script:StorePaging.Shown - 1)])
    }
    if ($script:txtStoreCount) { $script:txtStoreCount.Text = "$($cards.Count) of $($script:StoreApps.Count) apps" }
}
function Add-StorePage {
    $pg = $script:StorePaging
    if (-not $pg -or $pg.Shown -ge $pg.Cards.Count -or $script:Fills.ContainsKey('store')) { return }
    $end = [Math]::Min($pg.Cards.Count, $pg.Shown + 48)
    for ($i = $pg.Shown; $i -lt $end; $i++) { Attach-Card2 $script:pnlStore $pg.Cards[$i] }
    $pg.Shown = $end
}
try {
    (Get-Control 'scvStore').Add_ScrollChanged({
        param($sender, $e)
        if ($e.ExtentHeight -gt 0 -and ($e.VerticalOffset + $e.ViewportHeight) -ge ($e.ExtentHeight - 400)) { Add-StorePage }
    })
} catch { }
function Attach-Card2($panel, $card) {
    if ($null -eq $card) { return }
    $p = $card.Parent
    if ($p -is [System.Windows.Controls.Panel]) { $p.Children.Remove($card) | Out-Null }
    [void]$panel.Children.Add($card)
}
foreach ($a in $script:StoreApps) { $script:StoreCards[$a.Name] = Build-StoreCard $a }
Build-StoreCats
$script:txtStoreSearch.Add_TextChanged({ Show-Store })
$script:txtStoreSearch.Add_TextChanged({
    $hasText = ($script:txtStoreSearch.Text.Length -gt 0)
    if ($script:txtStoreHint) { $script:txtStoreHint.Visibility = if ($hasText) { 'Collapsed' } else { 'Visible' } }
    if ($script:txtStoreClear) { $script:txtStoreClear.Visibility = if ($hasText) { 'Visible' } else { 'Collapsed' } }
})
if ($script:txtStoreClear) { $script:txtStoreClear.Add_MouseLeftButtonUp({ $script:txtStoreSearch.Text = '' }) }

# ---------------- TOOLS PAGE ----------------
$script:ToolStatus = @{}
function Build-ToolsPage {
    if (-not $script:pnlTools) { return }
    $script:pnlTools.Children.Clear()
    foreach ($t in $script:ToolTweaks) { $script:pnlTools.Children.Add((Build-ToolCard $t)) | Out-Null }
}
function Build-ToolCard($t) {
    $card = New-Object System.Windows.Controls.Border
    $card.Style = $window.Resources['Card']
    $card.SetResourceReference([System.Windows.FrameworkElement]::WidthProperty, 'ToolCardW'); $card.Height = 192; $card.Margin = '0,0,12,12'; $card.Padding = '18,16'
    $sp = New-Object System.Windows.Controls.DockPanel
    $sp.LastChildFill = $false
    $head = New-Object System.Windows.Controls.StackPanel
    $head.Orientation = 'Horizontal'
    $ic = New-Object System.Windows.Controls.TextBlock
    $ic.Text = [char]0xE90F
    $ic.FontFamily = New-Object System.Windows.Media.FontFamily('Segoe MDL2 Assets')
    $ic.FontSize = 15; $ic.Foreground = Br 'DBE3FB'
    $ic.VerticalAlignment = 'Center'; $ic.Margin = '0,0,8,0'
    [void]$head.Children.Add($ic)
    $nm = New-Object System.Windows.Controls.TextBlock
    $nm.Text = $t.Name; $nm.FontSize = 13; $nm.FontWeight = 'SemiBold'
    $nm.Foreground = Br 'EEF1FC'; $nm.TextWrapping = 'Wrap'; $nm.MaxHeight = 36
    $nm.TextTrimming = 'CharacterEllipsis'; $nm.VerticalAlignment = 'Center'
    [void]$head.Children.Add($nm)
    [void]$sp.Children.Add($head)
    $chips = New-Object System.Windows.Controls.StackPanel
    $chips.Orientation = 'Horizontal'; $chips.Margin = '0,6,0,0'
    $dot2 = New-Object System.Windows.Shapes.Ellipse
    $dot2.Width = 7; $dot2.Height = 7; $dot2.Fill = Br $t.Risk
    $dot2.VerticalAlignment = 'Center'; $dot2.Margin = '0,0,6,0'
    [void]$chips.Children.Add($dot2)
    $risk = New-Object System.Windows.Controls.TextBlock
    $risk.Text = [string]$t.Risk; $risk.FontSize = 11; $risk.FontWeight = 'SemiBold'
    $risk.Foreground = Br $t.Risk; $risk.VerticalAlignment = 'Center'; $risk.Margin = '0,2,2,0'
    [void]$chips.Children.Add($risk)
    [void]$sp.Children.Add($chips)
    $d = New-Object System.Windows.Controls.TextBlock
    $d.Text = $t.Desc; $d.FontSize = 11.5; $d.TextWrapping = 'Wrap'
    $d.Foreground = Br '878DAB'; $d.Margin = '0,7,0,0'; $d.MaxHeight = 76
    $d.TextTrimming = 'CharacterEllipsis'
    [void]$sp.Children.Add($d)
    $row = New-Object System.Windows.Controls.StackPanel
    $row.Orientation = 'Horizontal'; $row.Margin = '0,9,0,0'
    $btn = New-Object System.Windows.Controls.Button
    $btn.Style = $window.Resources['BlueBtn']
    $btn.Content = 'Run'
    $btn.Padding = '14,6'
    $btn.Tag = $t
    $btn.Add_Click({
        $t2 = $this.Tag
        if (Test-Busy) { Write-Log 'Another operation is running - try again in a moment.' '#FBBF24'; return }
        $this.IsEnabled = $false; $this.Content = 'Running...'
        Enter-Busy ('Tool: ' + $t2.Name)
        Flush-UI
        Write-Log ("[TOOL] running {0} ..." -f $t2.Name) '#DBE3FB'
        try {
            $out = @(Invoke-Expression $t2.Apply 2>&1)
            foreach ($ln in $out) { $s = "$ln".Trim(); if ($s) { Write-Log ("[TOOL] $s") '#CDD4EE' } }
            (Get-ScriptVar 'ToolStatus')[$t2.Id] = "ran " + (Get-Date -Format 'HH:mm') + " - see Log page"
            Write-Log ("[TOOL] done: {0}" -f $t2.Name) '#4ADE80'
        } catch {
            (Get-ScriptVar 'ToolStatus')[$t2.Id] = "failed " + (Get-Date -Format 'HH:mm')
            Write-Log ("[TOOL] FAIL {0}: {1}" -f $t2.Name, $_.Exception.Message) '#F87171'
        }
        $this.IsEnabled = $true; $this.Content = 'Run again'
        Exit-Busy
        Build-ToolsPage
        Flush-UI
    }.GetNewClosure())
    [void]$row.Children.Add($btn)
    $st = New-Object System.Windows.Controls.TextBlock
    if ($script:ToolStatus.ContainsKey($t.Id)) { $st.Text = $script:ToolStatus[$t.Id] } else { $st.Text = 'not run yet' }
    $st.FontSize = 11; $st.Foreground = Br '6F7590'
    $st.VerticalAlignment = 'Center'; $st.Margin = '10,0,0,0'
    [void]$row.Children.Add($st)
    [void]$sp.Children.Add($row)
    foreach ($ch in @($sp.Children)) { [System.Windows.Controls.DockPanel]::SetDock($ch, 'Top') }
    [System.Windows.Controls.DockPanel]::SetDock($row, 'Bottom')
    $card.Child = $sp
    return $card
}

# ---------------- DESIGN PAGE ----------------
$script:DesignStatus = @{}
function Build-DesignPage {
    if (-not $script:pnlDesign) { return }
    $script:pnlDesign.Children.Clear()
    if ($script:pnlDesignSwitch) { $script:pnlDesignSwitch.Children.Clear() }
    foreach ($t in $script:DesignItems) {
        if ($t.Revert) {
            if ($script:pnlDesignSwitch) { Attach-Card $script:pnlDesignSwitch (Get-CardFor $t) }
        } else {
            [void]$script:pnlDesign.Children.Add((Build-DesignCard $t))
        }
    }
}
function Build-DesignCard($t) {
    $card = New-Object System.Windows.Controls.Border
    $card.Style = $window.Resources['Card']
    $card.SetResourceReference([System.Windows.FrameworkElement]::WidthProperty, 'ToolCardW'); $card.Height = 192; $card.Margin = '0,0,12,12'; $card.Padding = '18,16'
    $sp = New-Object System.Windows.Controls.DockPanel
    $sp.LastChildFill = $false
    $head = New-Object System.Windows.Controls.StackPanel
    $head.Orientation = 'Horizontal'
    $ic = New-Object System.Windows.Controls.TextBlock
    $ic.Text = [char]0xE790
    $ic.FontFamily = New-Object System.Windows.Media.FontFamily('Segoe MDL2 Assets')
    $ic.FontSize = 15; $ic.Foreground = Br 'DBE3FB'
    $ic.VerticalAlignment = 'Center'; $ic.Margin = '0,0,8,0'
    [void]$head.Children.Add($ic)
    $nm = New-Object System.Windows.Controls.TextBlock
    $nm.Text = $t.Name; $nm.FontSize = 13; $nm.FontWeight = 'SemiBold'
    $nm.Foreground = Br 'EEF1FC'; $nm.TextWrapping = 'Wrap'; $nm.MaxHeight = 36
    $nm.TextTrimming = 'CharacterEllipsis'; $nm.VerticalAlignment = 'Center'
    [void]$head.Children.Add($nm)
    [void]$sp.Children.Add($head)
    $chips = New-Object System.Windows.Controls.StackPanel
    $chips.Orientation = 'Horizontal'; $chips.Margin = '0,6,0,0'
    $dot2 = New-Object System.Windows.Shapes.Ellipse
    $dot2.Width = 7; $dot2.Height = 7; $dot2.Fill = Br $t.Risk
    $dot2.VerticalAlignment = 'Center'; $dot2.Margin = '0,0,6,0'
    [void]$chips.Children.Add($dot2)
    $risk = New-Object System.Windows.Controls.TextBlock
    $risk.Text = [string]$t.Risk; $risk.FontSize = 11; $risk.FontWeight = 'SemiBold'
    $risk.Foreground = Br $t.Risk; $risk.VerticalAlignment = 'Center'; $risk.Margin = '0,2,2,0'
    [void]$chips.Children.Add($risk)
    [void]$sp.Children.Add($chips)
    $d = New-Object System.Windows.Controls.TextBlock
    $d.Text = $t.Desc; $d.FontSize = 11.5; $d.TextWrapping = 'Wrap'
    $d.Foreground = Br '878DAB'; $d.Margin = '0,7,0,0'; $d.MaxHeight = 76
    $d.TextTrimming = 'CharacterEllipsis'
    [void]$sp.Children.Add($d)
    $row = New-Object System.Windows.Controls.StackPanel
    $row.Orientation = 'Horizontal'; $row.Margin = '0,9,0,0'
    $btn = New-Object System.Windows.Controls.Button
    $btn.Style = $window.Resources['BlueBtn']
    $btn.Content = 'Run'
    $btn.Padding = '14,6'
    $btn.Tag = $t
    $btn.Add_Click({
        $t2 = $this.Tag
        if (Test-Busy) { Write-Log 'Another operation is running - try again in a moment.' '#FBBF24'; return }
        $this.IsEnabled = $false; $this.Content = 'Running...'
        Enter-Busy ('Design: ' + $t2.Name)
        Flush-UI
        Write-Log ("[DESIGN] running {0} ..." -f $t2.Name) '#DBE3FB'
        try {
            $out = @(Invoke-Expression $t2.Apply 2>&1)
            foreach ($ln in $out) { $s = "$ln".Trim(); if ($s) { Write-Log ("[DESIGN] $s") '#CDD4EE' } }
            (Get-ScriptVar 'DesignStatus')[$t2.Id] = "ran " + (Get-Date -Format 'HH:mm') + " - see Log page"
            Write-Log ("[DESIGN] done: {0}" -f $t2.Name) '#4ADE80'
        } catch {
            (Get-ScriptVar 'DesignStatus')[$t2.Id] = "failed " + (Get-Date -Format 'HH:mm')
            Write-Log ("[DESIGN] FAIL {0}: {1}" -f $t2.Name, $_.Exception.Message) '#F87171'
        }
        $this.IsEnabled = $true; $this.Content = 'Run again'
        Exit-Busy
        Build-DesignPage
        Flush-UI
    }.GetNewClosure())
    [void]$row.Children.Add($btn)
    $st = New-Object System.Windows.Controls.TextBlock
    if ($script:DesignStatus.ContainsKey($t.Id)) { $st.Text = $script:DesignStatus[$t.Id] } else { $st.Text = 'not run yet' }
    $st.FontSize = 11; $st.Foreground = Br '6F7590'
    $st.VerticalAlignment = 'Center'; $st.Margin = '10,0,0,0'
    [void]$row.Children.Add($st)
    [void]$sp.Children.Add($row)
    foreach ($ch in @($sp.Children)) { [System.Windows.Controls.DockPanel]::SetDock($ch, 'Top') }
    [System.Windows.Controls.DockPanel]::SetDock($row, 'Bottom')
    $card.Child = $sp
    return $card
}

# ---------------- GAMES ----------------
$script:GameSel = ''
$script:GameNames = @($script:GameTweaks | Select-Object -ExpandProperty Cat -Unique | Sort-Object)
function Test-GameVisible($t) {
    return (($t.CpuVendor -eq 'All' -or $t.CpuVendor -eq $script:Sys.Vendor) -and ($t.GpuVendor -eq 'All' -or $t.GpuVendor -eq $script:Sys.GpuVendor) -and ($t.OS -eq 'All' -or $t.OS -eq $script:Sys.OSName))
}
function Build-GameChips {
    $script:pnlGameChips.Children.Clear()
    foreach ($g in $script:GameNames) {
        $n = @($script:GameTweaks | Where-Object { $_.Cat -eq $g -and (Test-GameVisible $_) }).Count
        $gcb = New-Object System.Windows.Controls.Button
        $gcb.Style = $window.Resources['GhostBtn']
        $gcb.Content = (($g -replace '^Game: ','') + "  ($n)")
        $gcb.Margin = '0,0,8,8'
        $gcb.Tag = $g
        $gcb.Padding = '12,6'; $gcb.MinHeight = 30
        if ($g -eq $script:GameSel) { $gcb.Background = Br '1A1726'; $gcb.Foreground = Br 'B9A8FF' }
        $gcb.Add_Click({ Select-Game $this.Tag }.GetNewClosure())
        [void]$script:pnlGameChips.Children.Add($gcb)
    }
}
function Select-Game([string]$g) {
    $script:GameSel = $g
    Build-GameChips
    $script:pnlGame.Children.Clear()
    $items = @($script:GameTweaks | Where-Object { $_.Cat -eq $g -and (Test-GameVisible $_) })
    foreach ($t in $items) { Attach-Card $script:pnlGame (Get-CardFor $t) }
    $nice = $g -replace '^Game: ',''
    $script:txtGameInfo.Text = ("{0} {1} for {2}. Tweaks for other hardware vendors are hidden." -f $items.Count, $(if ($items.Count -eq 1) { 'tweak' } else { 'tweaks' }), $nice)
}
Build-GameChips
$defGame = $script:GameNames | Where-Object { $_ -eq 'Game: Fortnite' } | Select-Object -First 1
if (-not $defGame -and $script:GameNames.Count -gt 0) { $defGame = $script:GameNames[0] }
if ($defGame) { Select-Game $defGame }
$btnGameApply = Get-Control 'btnGameApply'
$btnGameApply.Add_Click({ Save-Manifest; Write-Log 'Session manifest saved.' '#4ADE80' })

# ---------------- BIOS ----------------
$script:txtBiosInfo.Text = "Detected: $($script:Sys.Motherboard)  |  BIOS $($script:Sys.BIOS)  |  Socket $($script:Sys.Socket) ($($script:Sys.Vendor)).  Set these in BIOS setup (Del/F2 at boot). Tick items as you complete them - ticks are saved."
Build-BiosPage

# ---------------- REVERT ----------------
$btnRevertLast = Get-Control 'btnRevertLast'
$btnRevertLast.Add_Click({
    if ($script:Applied.Count -eq 0) { Write-Log 'Nothing to revert.' '#FBBF24'; return }
    if (Test-Busy) { Write-Log 'Another operation is running - try again in a moment.' '#FBBF24'; return }
    Enter-Busy 'Reverting last tweak'   # a double-click must not revert two tweaks
    try {
        $t = $script:Applied[$script:Applied.Count - 1]
        Revert-Tweak $t | Out-Null
        $cc = $script:CardCache[$t.Id]; if ($cc) { $cc.Switch.IsChecked = $t.Applied }
        Save-Manifest
    } finally { Exit-Busy }
})
$btnRevertAll = Get-Control 'btnRevertAll'
$btnRevertAll.Add_Click({
    if ($script:Applied.Count -eq 0) { Write-Log 'Nothing to revert.' '#FBBF24'; return }
    if (Test-Busy) { Write-Log 'Another operation is running - try again in a moment.' '#FBBF24'; return }
    Enter-Busy 'Reverting session tweaks'
    Write-Log ("Reverting {0} applied tweak(s) (sequential, UI stays live)..." -f $script:Applied.Count) '#FBBF24'
    $script:RevertRun = @{ List = @($script:Applied); I = $script:Applied.Count - 1; Tm = $null; Ok = 0 }
    $tm = New-Object System.Windows.Threading.DispatcherTimer
    $tm.Interval = [TimeSpan]::FromMilliseconds(40)
    $script:RevertRun.Tm = $tm
    $tm.Add_Tick({
        $r = $script:RevertRun
        if (-not $r) { try { $this.Stop() } catch { }; return }
        if ($r.InTick) { return }   # never two reverts at once while the dispatcher is pumped
        if ($r.I -lt 0) {
            try { $r.Tm.Stop() } catch { }
            $script:RevertRun = $null
            $script:Applied.Clear(); Save-Manifest
            Write-Log '=== Session reverted ===' '#4ADE80'
            Exit-Busy
            return
        }
        $t = $r.List[$r.I]
        $r.I--
        if ($t -and $t.Applied) {
            $r.InTick = $true
            try {
                if (Revert-Tweak $t) { $r.Ok++ }
                $cc = $script:CardCache[$t.Id]; if ($cc) { $cc.Switch.IsChecked = $t.Applied }
            } finally { $r.InTick = $false }
        }
    })
    $tm.Start()
})
$btnCopyLog = Get-Control 'btnCopyLog'
$btnCopyLog.Add_Click({
    try { [System.Windows.Clipboard]::SetText($script:txtLog.Text); Write-Log '[ui] log copied to clipboard' '#4ADE80' }
    catch { Write-Log ('[ui] copy failed: ' + $_.Exception.Message) '#F87171' }
})

# ---------------- START ----------------
Write-Log "ONYX Optimiser v6.6 ready - switches apply instantly, staged batches run with ETA, recommended setup is one click."
Write-Log "System: $($script:Sys.CPU) | $($script:Sys.GPU) | $($script:Sys.RAM) $($script:Sys.Channels) | $($script:Sys.OSName) | $($script:Sys.Motherboard)"
Write-Log ("Catalog: {0} tweaks ({1} game items), {2} system tweaks matched, {3} duplicates collapsed, {4} external tools, {5} junk targets, {6} store apps." -f $script:Tweaks.Count, $script:GameTweaks.Count, $script:VisibleTweaks.Count, $script:DupeCount, $script:ToolTweaks.Count, $script:Junk.Count, $script:StoreApps.Count)
if (-not $script:Admin) { Write-Log 'WARNING: not admin - run Optimiser.exe and accept UAC for full functionality.' '#F87171' }
foreach ($bn in $script:BootNotes) { Write-Log ('WARNING: ' + $bn) '#FBBF24' }
if ($script:MissingModules.Count -gt 0) { Write-Log ('WARNING: missing or blocked file(s): ' + (($script:MissingModules | ForEach-Object { if ($_ -eq 'packs') { 'packs\' } else { 'modules\' + $_ + '.ps1' } }) -join ', ') + ' - those features are switched off. Antivirus may have quarantined them; re-extract ONYX from the zip to restore them.') '#F87171' }
if ($script:SessionMismatch) {
    Write-Log ('WARNING: ONYX is running as ' + $script:SessionMismatch.Process + ' but ' + $script:SessionMismatch.Desktop + ' is signed in to Windows. Per-user (HKCU) tweaks will change ' + $script:SessionMismatch.Process + "'s settings, not yours.") '#F87171'
}
# ---- input limits: a huge paste into a search box must not stall layout ----
try { foreach ($tbName in 'txtSearch', 'txtStoreSearch') { $tbx = Get-Control $tbName; if ($tbx -and $tbx.MaxLength -eq 0) { $tbx.MaxLength = 200 } } } catch { }
# ---- closing while work is running: confirm, then keep the undo record ----
$script:CloseConfirmed = $false
$window.Add_Closing({
    param($sender, $e)
    try {
        if ($script:CloseConfirmed -or $script:TestMode) { return }
        $busyWhat = @()
        if ($script:BatchRun) { $busyWhat += 'a batch of tweaks is being applied' }
        if ($script:ApplyRun) { $busyWhat += 'the recommended setup is being applied' }
        if ($script:RevertRun) { $busyWhat += 'tweaks are being reverted' }
        if ($script:JunkCleanRun) { $busyWhat += 'a cleanup is running' }
        if ($script:AppRemoveRun) { $busyWhat += 'apps are being removed' }
        if ($script:StoreInstall) { $busyWhat += 'an app is installing (winget keeps going in the background)' }
        if ($script:RestoreRun) { $busyWhat += 'a restore point is being created (it finishes in the background)' }
        if ($busyWhat.Count -eq 0 -and $script:BusyCount -gt 0) { $busyWhat += 'an operation is still running' }
        if ($busyWhat.Count -gt 0) {
            $ans = [System.Windows.MessageBox]::Show($window, ('ONYX is still working: ' + ($busyWhat -join '; ') + '.' + $script:NL + $script:NL + 'Closing now stops it part-way. Everything applied so far is kept in the session record.' + $script:NL + $script:NL + 'Close anyway?'), 'ONYX Optimiser - still working', 'YesNo', 'Warning')
            if ([string]$ans -ne 'Yes') { $e.Cancel = $true; return }
        }
        $script:CloseConfirmed = $true
    } catch { }
})
$window.Add_Closed({
    try {
        foreach ($rn in 'BatchRun', 'ApplyRun', 'RevertRun', 'JunkCleanRun', 'AppRemoveRun', 'JunkScanRun') {
            $rv = Get-Variable -Scope Script -Name $rn -ValueOnly -ErrorAction SilentlyContinue
            if ($rv) { try { if ($rv.Timer) { $rv.Timer.Stop() } } catch { }; try { if ($rv.Tm) { $rv.Tm.Stop() } } catch { } }
        }
    } catch { }
    try { if ($script:Applied.Count -gt 0) { Save-Manifest } } catch { }
    try { Stop-OnyxTweakRunner } catch { }
    try { if ($script:InstanceMutex) { $script:InstanceMutex.Dispose() } } catch { }
})
Set-LoaderStage 'Preloading pages...' 55
$sw = [System.Diagnostics.Stopwatch]::StartNew()
$loader = $script:Loader
$steps = @(
    @{ T = 'Building tweak cards';           F = { Build-CardCache } },
    @{ T = 'Preparing the Home dashboard';   F = { Build-Home } },
    @{ T = 'Scanning storage targets';       F = { Show-Junk } },
    @{ T = 'Loading the Storage hub';        F = { Build-StorageHub } },
    @{ T = 'Starting the system monitor';    F = { Initialize-HomeMonitor } },
    @{ T = 'Building the app store list';    F = { Show-Store } },
    @{ T = 'Preparing external tools';       F = { Build-ToolsPage } },
    @{ T = 'Preparing the design studio';    F = { Build-DesignPage } },
    @{ T = 'Opening the Home page';          F = { Show-Page 'Home' } },
    @{ T = 'Rendering the tweak grid';       F = { Show-TweakList } }
)
$script:Preloading = $true
$idx = 0
foreach ($st in $steps) {
    $idx++
    if ($loader) {
        $pctv = 55 + [int](43 * $idx / $steps.Count)
        Set-LoaderStage ($st.T + '...') $pctv
    }
    $stepSw = [System.Diagnostics.Stopwatch]::StartNew()
    $errBefore = $Error.Count
    & $st.F   # not wrapped in try: a try would abort the whole step on its first error instead of skipping that one statement
    $stepSw.Stop()
    if ($Error.Count -gt $errBefore -and $Error.Count -gt 0) { Write-OnyxErrorLog ('preload: ' + $st.T) $Error[0] }
    Flush-UI
    try { Add-Content -LiteralPath $script:StartupLogPath -Value ((Get-Date -Format 'HH:mm:ss') + '  ' + $st.T + '  ' + $stepSw.Elapsed.TotalSeconds.ToString('0.0', [Globalization.CultureInfo]::InvariantCulture) + 's') -ErrorAction SilentlyContinue } catch { }
}
if ($loader) {
    try {
        Set-LoaderStage 'Ready' 100
        $lroot = $loader.FindName('lRoot')
        $lfade = New-Object System.Windows.Media.Animation.DoubleAnimation
        $lfade.To = 0.0; $lfade.Duration = [TimeSpan]::FromMilliseconds(200); $lfade.BeginTime = [TimeSpan]::FromMilliseconds(180)
        $lroot.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $lfade)
        $deadline = (Get-Date).AddMilliseconds(440)
        while ((Get-Date) -lt $deadline) { $loader.Dispatcher.Invoke([action]{}, 'Background'); Start-Sleep -Milliseconds 15 }
        $loader.Close()
    } catch { try { $loader.Close() } catch { } }
}
$script:Preloading = $false
try { Add-Content -LiteralPath $script:StartupLogPath -Value ((Get-Date -Format 'yyyy-MM-dd HH:mm:ss') + '  PRELOAD TOTAL  ' + $sw.Elapsed.TotalSeconds.ToString('0.0', [Globalization.CultureInfo]::InvariantCulture) + 's  (' + $steps.Count + ' steps)') -ErrorAction SilentlyContinue } catch { }
Write-Log ("Preload complete in {0:0.0}s ({1} steps) - all pages ready." -f $sw.Elapsed.TotalSeconds, $steps.Count) '#4ADE80'

# welcome entrance (skipped in headless test modes)
if (-not ($SelfTest -or $StorageTest)) { Show-Welcome }
    if (-not ($SelfTest -or $StorageTest)) {
        try {
            $warm1 = New-Object System.Windows.Threading.DispatcherTimer
            $warm1.Interval = [TimeSpan]::FromMilliseconds(1600)
            $warm1.Add_Tick({
                try { $this.Stop() } catch { }
                try {
                    if ((Get-Control 'welcomeLayer').Visibility -eq [System.Windows.Visibility]::Visible) { Show-Page 'Tweaks' }
                    $warm2 = New-Object System.Windows.Threading.DispatcherTimer
                    $warm2.Interval = [TimeSpan]::FromMilliseconds(1100)
                    $warm2.Add_Tick({ try { $this.Stop() } catch { }; try { if ((Get-Control 'welcomeLayer').Visibility -eq [System.Windows.Visibility]::Visible) { Show-Page 'Home' } } catch { } })
                    $warm2.Start()
                } catch { }
            })
            $warm1.Start()
        } catch { }
    }
# optional perf watchdog: create data\perflog.flag to record UI gaps > 150 ms
if (Test-Path -LiteralPath (Join-Path $Root 'data\perflog.flag')) {
    $script:PerfLogPath = Join-Path $script:StateDir 'perf-gaps.log'
    $script:PerfLast = [DateTime]::Now
    $ptm = New-Object System.Windows.Threading.DispatcherTimer
    $ptm.Interval = [TimeSpan]::FromMilliseconds(200)
    $ptm.Add_Tick({
        $now = [DateTime]::Now
        $gap = ($now - $script:PerfLast).TotalMilliseconds - 200
        if ($gap -gt 150) {
            try { Add-Content -LiteralPath $script:PerfLogPath -Value ('{0:HH:mm:ss.fff}  UI gap {1} ms' -f $now, [int]$gap) } catch { }
        }
        $script:PerfLast = $now
    })
    $ptm.Start()
}

if ($SelfTest -or $StorageTest) {
    $mechCount = @($script:Tweaks | Where-Object { ($_.Name -match '^\s*[\{\(]?[0-9A-Fa-f][0-9A-Fa-f\-\.]{5,}(?![a-z])' -or $_.Name -match 'registry \(values:') }).Count
    if ($mechCount -gt 0) { $script:Tweaks | Where-Object { $_.Name -match '^\s*[\{\(]?[0-9A-Fa-f][0-9A-Fa-f\-\.]{5,}(?![a-z])' -or $_.Name -match 'registry \(values:' } | Select-Object -First 5 | ForEach-Object { Write-Output ('  MEC: ' + $_.Id + ' :: ' + $_.Name) } }
    $idDup = @($script:Tweaks | Group-Object Id | Where-Object { $_.Count -gt 1 }).Count
    $jGroups = @($script:Junk | Group-Object Group).Count
    $parseErrs = 0
    foreach ($tw in $script:Tweaks) {
        foreach ($s in @($tw.Apply, $tw.Revert)) {
            if ($s) { try { [void][ScriptBlock]::Create($s) } catch { $parseErrs++ } }
        }
    }
    $lintRx = '(?i)(Stop-Service|Restart-Service|Invoke-WebRequest|Invoke-RestMethod|-Wait\b|while\s*\(\s*\$true|Read-Host|Get-Credential)'
    $lintHits = 0; $lintIds = @()
    foreach ($tw in $script:Tweaks) {
        if ($tw.Id -match '^(pow-lasso|pow-park|fn-nip|cs2-nip|r6-nip|tool-wub|tool-dcontrol|fps-nv-global|design-nexus|design-lively|design-rainmeter|20-onyxcore-29)$') { continue }
        foreach ($s in @($tw.Apply, $tw.Revert)) {
            if ($s) { $lm = [regex]::Matches($s, $lintRx); if ($lm.Count -gt 0) { $lintHits += $lm.Count; if ($lintIds.Count -lt 6) { $lintIds += ($tw.Id + ':' + $lm[0].Value) } } }
        }
    }
    Write-Output ("PAYLOAD LINT: hits={0} flagged={1}" -f $lintHits, ($lintIds -join ' | '))
    Write-Output ("SELFTEST OK: {0} tweaks total, {1} game items, {2} system tweaks visible, {3} junk targets, {4} duplicates removed, {5} presets, {6} store apps, {7} cards built" -f $script:Tweaks.Count, $script:GameTweaks.Count, $script:VisibleTweaks.Count, $script:Junk.Count, $script:DupeCount, $script:Presets.Count, $script:StoreApps.Count, $script:CardCache.Count)
    Write-Output ("AUDIT: mechanical-titles={0} duplicate-ids={1} tools={2} junk-items={3} junk-groups={4} store={5} cards={6} parse-errors={7}" -f $mechCount, $idDup, $script:ToolTweaks.Count, $script:Junk.Count, $jGroups, $script:StoreApps.Count, $script:CardCache.Count, $parseErrs)
    $emptyCats = @($script:CatNames | Where-Object { -not $_ -or ("$_").Trim() -eq '' }).Count
    $toolLeak = @($script:VisibleTweaks | Where-Object { $_.Cat -eq 'External Tools' -or $_.Id -like 'tool-*' }).Count
    $stTabCount = 0; try { $stTabCount = @($script:StTabBtns.Keys).Count } catch { }
    $stStartupCount = 0; try { $stStartupCount = @($script:StartupItems).Count } catch { }
    $monOk = 0; try { if ($script:MonTimer) { $monOk = 1 } } catch { }
    $designLeak = @($script:VisibleTweaks | Where-Object { $_.Cat -eq 'Design' -or $_.Id -like 'design-*' }).Count
    Write-Output ("HYGIENE: empty-categories={0} tool-leaks={1} storage-tabs={2} startup-items={3} home-monitor={4} junk-targets={5} design-items={6} design-leaks={7}" -f $emptyCats, $toolLeak, $stTabCount, $stStartupCount, $monOk, $script:Junk.Count, $script:DesignItems.Count, $designLeak)
    # where each payload will run (background runspace vs UI thread) - static plan, nothing is executed
    $exBg = 0; $exUi = 0; $exWhy = @{}; $exDump = New-Object System.Collections.ArrayList
    foreach ($tw in $script:Tweaks) {
        foreach ($pair in @(@('A', $tw.Apply), @('R', $tw.Revert))) {
            $code = [string]$pair[1]
            if (-not $code) { continue }
            $pl = Get-OnyxPayloadPlan $code
            if ($pl.Bg) { $exBg++ } else { $exUi++; $wk = ($pl.Why -replace '\s*\(.*$', '' -replace '\$\w+$', '$<var>'); $exWhy[$wk] = 1 + [int]$exWhy[$wk] }
            if ($env:ONYX_EXEC_DUMP) { [void]$exDump.Add(('{0}|{1}|{2}|{3}|{4}|{5}' -f $tw.Id, $pair[0], $(if ($pl.Bg) { 'bg' } else { 'ui' }), $pl.Why, (@($pl.Vars.Keys) -join ','), (@($pl.Free) -join ','))) }
        }
    }
    $exTop = (@($exWhy.GetEnumerator() | Sort-Object Value -Descending | Select-Object -First 6 | ForEach-Object { $_.Key + '=' + $_.Value })) -join '; '
    Write-Output ("EXEC: background={0} ui-thread={1} [{2}]" -f $exBg, $exUi, $exTop)
    if ($env:ONYX_EXEC_DUMP) { try { [IO.File]::WriteAllLines($env:ONYX_EXEC_DUMP, [string[]]$exDump) } catch { } }
    Write-Output ("MODULES: bios-built={0} storage-hub-built={1} storage-tabs={2} junk-targets={3} network-pro={4}" -f [bool]$script:BiosBuilt, [bool]$script:StHubBuilt, $stTabCount, @($script:Junk).Count, [bool]$script:NetPro)
    Write-Output ("STARTUP: host={0} culture={1} root={2} data-writable={3} missing-modules={4} boot-notes={5}" -f $(if ($script:HostIssue.Count) { $script:HostIssue -join '+' } else { 'ok' }), $(if ($script:UserCulture) { $script:UserCulture.Name } else { '?' }), $(if ($script:Root -ne $script:RealRoot) { 'linked' } else { 'direct' }), $script:DataWritable, $script:MissingModules.Count, $script:BootNotes.Count)
    if ($DumpCatalog) {
        @($script:Tweaks | ForEach-Object { [pscustomobject]@{ Id = [string]$_.Id; Name = [string]$_.Name; Cat = [string]$_.Cat; Risk = [string]$_.Risk; RawName = [string]$_.RawName } }) | ConvertTo-Json -Depth 3 | Set-Content -LiteralPath $DumpCatalog -Encoding UTF8
        Write-Output ('CATALOG DUMP: ' + $DumpCatalog)
    }
    if ($Snapshot) {
        try { . (Join-Path $Root 'modules\ui-snapshot.ps1'); Invoke-UiSnapshot $Snapshot } catch { Write-Output ('SNAPSHOT ERROR: ' + $_.Exception.Message) }
    }
    if ($StorageTest) {
        Invoke-StorageTest
        if (-not $script:StTestOk) { $window.Close(); exit 2 }
    }
    $window.Close()
    exit 0
}
$window.Add_ContentRendered({ Start-WelcomeEntrance; try { Start-EntranceAnim @((Get-Control 'navDockWrap')) 80 420 22 } catch { } }.GetNewClosure())
if ($script:SessionMismatch) {
    $script:MismatchShown = $false
    $window.Add_ContentRendered({
        if ($script:MismatchShown) { return }
        $script:MismatchShown = $true
        $mmP = [string]$script:SessionMismatch.Process; $mmD = [string]$script:SessionMismatch.Desktop
        try { [void][System.Windows.MessageBox]::Show($window, ('ONYX is running as ' + $mmP + ', but ' + $mmD + ' is the account signed in to Windows. This happens when Windows asks for a different administrator''s password.' + $script:NL + $script:NL + 'System-wide tweaks work normally, but per-user tweaks (mouse, visual effects, privacy, game settings) will change ' + $mmP + '''s settings, not ' + $mmD + '''s.' + $script:NL + $script:NL + 'To tune your own account: sign in to Windows with an administrator account (or make ' + $mmD + ' an administrator) and start ONYX again.'), 'ONYX Optimiser - different account', 'OK', 'Warning') } catch { }
    })
}
try { [void]$window.ShowDialog() } catch {
    # should not happen with the dispatcher guard above, but never vanish silently
    Write-OnyxErrorLog 'fatal' $_
    [void](Show-OnyxBootMessage ('ONYX Optimiser hit an unexpected error and had to close.' + $script:NL + $script:NL + 'Details: ' + $script:ErrorLogPath) 'ONYX Optimiser' 'OK' 'Error')
}
try { if ($script:InstanceMutex) { $script:InstanceMutex.Dispose() } } catch { }
