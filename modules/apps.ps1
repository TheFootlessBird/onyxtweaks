# APP REMOVER - returns hashtable with Scan and Remove scriptblocks (Revo-style trace sweep)
# Safety rules for the trace sweep (it used to match name fragments, so "Riot Client" could take out
# HKLM\SOFTWARE\Clients and the DHCP/DNS *Client* services):
#   - only EXACT folder / key names derived from the program's own name or install folder
#   - never a vendor/shared name (Microsoft, Intel, Common Files, Google ...) or anything another installed program uses
#   - services / tasks / Run entries only when they point INTO the program's own install folder
#   - nothing is swept until the uninstaller has finished and the program is really gone
@{
Scan = {
    param($list)
    $list.Clear()
    $protected = 'Microsoft Visual C\+\+|DirectX|Runtime|Microsoft Edge WebView|Visual Studio Code|Windows Driver|Redistributable|Chipset|Audio Driver|NVIDIA (Graphics|PhysX)|AMD Software|Radeon'
    # Win32 programs
    $paths = @('HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*','HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*','HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*')
    foreach ($p in (Get-ItemProperty $paths -ErrorAction SilentlyContinue)) {
        if ($p.DisplayName -and -not $p.SystemComponent) {
            $risk = 'Medium'
            if ($p.DisplayName -match $protected) { $risk = 'Risky' }
            if ($p.DisplayName -match 'Malwarebytes|Process Lasso|Park Control') { $risk = 'Risky' }
            [void]$list.Add([pscustomobject]@{
                Name = [string]$p.DisplayName; Publisher = [string]$p.Publisher; Type = 'Program'
                Uninstall = $p.UninstallString; Quiet = $p.QuietUninstallString
                Key = $p.PSPath; Risk = $risk; Checked = $false
                InstallLocation = [string]$p.InstallLocation; DisplayIcon = [string]$p.DisplayIcon
            })
        }
    }
    # UWP apps (skip frameworks + system-critical)
    $skipUWP = 'Microsoft.WindowsStore|Microsoft.DesktopAppInstaller|Microsoft.VCLibs|Microsoft.NET.Native|Microsoft.UI.Xaml|Microsoft.Services.Store|Microsoft.WindowsAppRuntime|Microsoft.Windows.ShellExperience|Microsoft.Windows.Photos|Microsoft.SecHealthUI|Microsoft.CrossDevice|NVIDIACorp|RealtekSemiconductorCorp'
    foreach ($a in (Get-AppxPackage -ErrorAction SilentlyContinue)) {
        if ($a.NonRemovable -or $a.IsFramework -or $a.Name -match $skipUWP) { continue }
        [void]$list.Add([pscustomobject]@{
            Name = $a.Name; Publisher = $a.Publisher; Type = 'Store app'
            Uninstall = $null; Quiet = $null; PackageFullName = $a.PackageFullName
            Key = $null; Risk = 'Medium'; Checked = $false; InstallLocation = ''; DisplayIcon = ''
        })
    }
}
Remove = {
    param($app, $traces)
    # ---------- helpers (local: this file runs in its own scope) ----------
    $split = {
        param([string]$cmd)
        $exe = $cmd; $argStr = ''
        if ($cmd.StartsWith('"')) { $parts = $cmd -split '"', 3; $exe = $parts[1]; if ($parts.Count -gt 2) { $argStr = $parts[2] } }
        else {
            $m = [regex]::Match($cmd, '^(.+?\.exe)(\s+(.*))?$', 'IgnoreCase')
            if ($m.Success) { $exe = $m.Groups[1].Value; $argStr = $m.Groups[3].Value }
            else { $sp = $cmd -split ' ', 2; $exe = $sp[0]; if ($sp.Count -gt 1) { $argStr = $sp[1] } }
        }
        return @([Environment]::ExpandEnvironmentVariables($exe.Trim()), [Environment]::ExpandEnvironmentVariables($argStr.Trim()))
    }
    $waitFor = {
        # waits for the uninstaller while the window keeps painting; gives up after $sec or when the window closes
        param($proc, [int]$sec)
        if (-not $proc) { return $true }
        $t0 = [DateTime]::UtcNow
        while ($true) {
            $done = $true
            try { $done = $proc.HasExited } catch { }
            if ($done) { return $true }
            if (([DateTime]::UtcNow - $t0).TotalSeconds -gt $sec) { return $false }
            try { if ($window -and -not $window.IsVisible) { return $false } } catch { }
            Start-Sleep -Milliseconds 150
            try { Flush-UI } catch { }
        }
    }
    $backupKey = {
        param([string]$psPath)
        try {
            $native = ($psPath -replace '^Microsoft\.PowerShell\.Core\\Registry::', '')
            $dir = $null
            try { if ($PSScriptRoot) { $dir = Join-Path (Split-Path -Parent $PSScriptRoot) 'data\uninstall-backups' } } catch { }
            if (-not $dir) { $dir = Join-Path ([IO.Path]::GetTempPath()) 'ONYX-uninstall-backups' }
            [void][IO.Directory]::CreateDirectory($dir)
            $file = Join-Path $dir (('{0}-{1}.reg' -f ((Split-Path $native -Leaf) -replace '[^\w\.\-{}]', '_'), (Get-Date -Format 'yyyyMMdd-HHmmss')))
            $p = Start-Process -FilePath 'reg.exe' -ArgumentList @('export', ('"' + $native + '"'), ('"' + $file + '"'), '/y') -WindowStyle Hidden -PassThru
            if ($p) { [void]$p.WaitForExit(15000) }
            if (Test-Path -LiteralPath $file) { return $file }
        } catch { }
        return $null
    }

    if ($app.Type -eq 'Store app') {
        Get-AppxPackage $app.Name -AllUsers -ErrorAction SilentlyContinue | Remove-AppxPackage -AllUsers -ErrorAction SilentlyContinue
        Get-AppxPackage $app.Name -ErrorAction SilentlyContinue | Remove-AppxPackage -ErrorAction SilentlyContinue
        if (@(Get-AppxPackage $app.Name -ErrorAction SilentlyContinue).Count) { Write-Output ("store app could not be removed (in use, or provisioned by policy): " + $app.Name) }
        else { Write-Output ("removed store app: " + $app.Name) }
        return
    }

    $cmd = [string]$app.Quiet; $silent = $true
    if (-not $cmd) {
        $cmd = [string]$app.Uninstall; $silent = $false
        if ($cmd -match '/S\b|/silent|/VERYSILENT|/quiet|-s |--silent') { $silent = $true }
    }
    if (-not $cmd) { Write-Output ("no uninstaller found for " + $app.Name); return }
    $proc = $null; $orphan = $false; $started = $false
    if ($cmd -match 'msiexec') {
        $guid = [regex]::Match($cmd, '\{[0-9A-Fa-f\-]+\}').Value
        if ($guid) { $proc = Start-Process msiexec -ArgumentList "/x$guid /qn /norestart" -PassThru; $started = $true; Write-Output ("msiexec removal started: " + $app.Name) }
        else { Write-Output ("msiexec command without a product code - not run: " + $cmd); return }
    } else {
        $ea = & $split $cmd
        $exe = $ea[0]; $argStr = $ea[1]
        if (-not $exe -or -not (Test-Path -LiteralPath $exe -PathType Leaf)) {
            # the program folder is already gone: the entry is an orphan - back it up and remove just the entry
            $orphan = $true
            Write-Output ("uninstaller missing on disk (" + $exe + ") - treating the entry as a leftover")
        } else {
            if (-not $silent) { Write-Output ("interactive uninstaller launched - CLICK THROUGH IT: " + $app.Name) }
            if ($argStr) { $proc = Start-Process -FilePath $exe -ArgumentList $argStr -PassThru -ErrorAction SilentlyContinue }
            else { $proc = Start-Process -FilePath $exe -PassThru -ErrorAction SilentlyContinue }
            if ($proc) { $started = $true; if ($silent) { Write-Output ("silent uninstall started: " + $app.Name) } }
            else { Write-Output ("the uninstaller could not be started for " + $app.Name); return }
        }
    }
    if ($orphan -and $app.Key) {
        $bk = & $backupKey ([string]$app.Key)
        Remove-Item -LiteralPath $app.Key -Recurse -Force -ErrorAction SilentlyContinue
        Write-Output ("orphan entry removed" + $(if ($bk) { " (backup: " + $bk + ")" } else { '' }))
    }
    if (-not $traces) { return }

    # ---------- trace sweep: only after the uninstaller finished and the program is gone ----------
    if ($started) {
        if (-not (& $waitFor $proc $(if ($silent) { 600 } else { 1800 }))) { Write-Output ("uninstaller still running - leftovers NOT swept for " + $app.Name + " (run Remove again when it is done)"); return }
        Start-Sleep -Milliseconds 800
        if ($app.Key -and (Test-Path -LiteralPath $app.Key)) {
            # some uninstallers hand off to a copy in %TEMP% and return at once: give that copy time to finish
            $t0 = [DateTime]::UtcNow
            while ((Test-Path -LiteralPath $app.Key) -and ([DateTime]::UtcNow - $t0).TotalSeconds -lt 120) {
                try { if ($window -and -not $window.IsVisible) { break } } catch { }
                Start-Sleep -Milliseconds 300; try { Flush-UI } catch { }
            }
        }
        if ($app.Key -and (Test-Path -LiteralPath $app.Key)) { Write-Output ("program is still installed (uninstall cancelled or failed) - leftovers NOT swept for " + $app.Name); return }
    }

    $roots = @()
    foreach ($r in @($env:ProgramFiles, ${env:ProgramFiles(x86)}, $env:ProgramW6432, $env:ProgramData, $env:LOCALAPPDATA, $env:APPDATA, $(if ($env:LOCALAPPDATA) { Join-Path $env:LOCALAPPDATA 'Programs' }))) {
        if ($r -and $r -match '^[A-Za-z]:\\[^\\]' -and (Test-Path -LiteralPath $r -PathType Container)) { $roots += $r.TrimEnd('\') }
    }
    $roots = @($roots | Select-Object -Unique)
    $winDir = [string]$env:SystemRoot; if (-not $winDir) { try { $winDir = [Environment]::GetFolderPath('Windows') } catch { } }
    $blockRx = '^(microsoft|microsoft corporation|windows|windows nt|windowsapps|classes|clients|policies|wow6432node|registeredapplications|intel|intel corporation|nvidia|nvidia corporation|amd|advanced micro devices, inc\.|ati technologies|realtek|common files|google|google llc|mozilla|apple|apple inc\.|oracle|java|python|khronos|odbc|internet explorer|package cache|installer|packages|programs|temp|tmp|users|default|system32|drivers|cache|data|bin|app|apps|software|tools|games|steam|steamapps|epic games|ubisoft|riot games|battle\.net|razer|logitech|corsair|asus|msi|dell|hp|lenovo|adobe|vmware|docker|git|nodejs|npm|nuget|client|clients|service|services|update|updater|launcher|helper|support|network|system|utilities|common|shared|runtime|setup|install|uninstall|program files|programfiles|program files \(x86\)|programdata|appdata|local|roaming)$'
    # other installed programs: never touch a folder or key one of them still uses
    $otherLoc = @(); $otherNames = @()
    foreach ($p in @(Get-ItemProperty @('HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*','HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*','HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*') -ErrorAction SilentlyContinue)) {
        if ($app.Key -and [string]$p.PSPath -eq [string]$app.Key) { continue }
        if ($p.InstallLocation) { $otherLoc += ([string]$p.InstallLocation).Trim('"').TrimEnd('\') }
        if ($p.DisplayName) { $otherNames += ([string]$p.DisplayName).Trim() }
    }
    $isShared = {
        param([string]$dir)
        foreach ($o in $otherLoc) { if ($o -and ($o -ieq $dir -or $o.StartsWith($dir + '\', [StringComparison]::OrdinalIgnoreCase))) { return $true } }
        return $false
    }
    $safeDir = {
        # a folder strictly inside one of the roots, not Windows, not a shared/vendor name, not used by another program
        param([string]$dir)
        if (-not $dir) { return $false }
        $dir = $dir.Trim().Trim('"').TrimEnd('\')
        if ($dir -notmatch '^[A-Za-z]:\\[^\\]' -or $dir.Contains('..')) { return $false }
        if ($winDir -and ($dir -ieq $winDir -or $dir.StartsWith($winDir + '\', [StringComparison]::OrdinalIgnoreCase))) { return $false }
        $inside = $false
        foreach ($r in $roots) { if ($dir -ieq $r) { return $false }; if ($dir.StartsWith($r + '\', [StringComparison]::OrdinalIgnoreCase)) { $inside = $true } }
        if (-not $inside) { return $false }
        if ((Split-Path $dir -Leaf) -match $blockRx) { return $false }
        if (& $isShared $dir) { return $false }
        return $true
    }
    # the program's own folder (InstallLocation, else the folder of its icon / uninstaller)
    $installDir = ''; $fromLoc = $false
    foreach ($cand in @([string]$app.InstallLocation, $(if ($app.DisplayIcon) { Split-Path ((([string]$app.DisplayIcon) -split ',')[0].Trim('"')) -Parent }), $(if ($app.Uninstall) { Split-Path ((& $split ([string]$app.Uninstall))[0]) -Parent }))) {
        if ($cand -and (& $safeDir $cand) -and (Test-Path -LiteralPath $cand.Trim().Trim('"') -PathType Container)) { $installDir = $cand.Trim().Trim('"').TrimEnd('\'); $fromLoc = ($cand -eq [string]$app.InstallLocation); break }
    }
    # exact names to look for
    $names = New-Object System.Collections.Generic.List[string]
    $clean = ([string]$app.Name -replace '\s*\([^)]*\)', '' -replace '\s+v?\d+(\.\d+)+.*$', '' -replace '\s+(x64|x86|64-bit|32-bit)$', '').Trim()
    foreach ($n in @($clean, ($clean -replace '\s', ''), $(if ($installDir -and $fromLoc) { Split-Path $installDir -Leaf }))) {
        if ($n -and $n.Length -ge 4 -and $n -notmatch $blockRx -and -not $names.Contains($n) -and -not ($otherNames | Where-Object { $_ -ieq $n })) { $names.Add($n) }
    }
    $pub = ([string]$app.Publisher -replace '[\\/:*?"<>|]', '').Trim()
    $swept = 0
    # registry
    foreach ($n in $names) {
        $keys = @("HKLM:\SOFTWARE\$n", "HKLM:\SOFTWARE\WOW6432Node\$n", "HKCU:\Software\$n")
        if ($pub -and $pub.Length -ge 3 -and $pub -ine $n) { $keys += @("HKLM:\SOFTWARE\$pub\$n", "HKLM:\SOFTWARE\WOW6432Node\$pub\$n", "HKCU:\Software\$pub\$n") }
        foreach ($k in $keys) { if (Test-Path -LiteralPath $k) { Remove-Item -LiteralPath $k -Recurse -Force -ErrorAction SilentlyContinue; if (-not (Test-Path -LiteralPath $k)) { $swept++ } } }
    }
    # folders
    $dirs = @()
    if ($installDir) { $dirs += $installDir }
    foreach ($r in $roots) { foreach ($n in $names) { $dirs += (Join-Path $r $n); if ($pub -and $pub.Length -ge 3 -and $pub -ine $n) { $dirs += (Join-Path (Join-Path $r $pub) $n) } } }
    foreach ($d in @($dirs | Select-Object -Unique)) {
        if ((Test-Path -LiteralPath $d -PathType Container) -and (& $safeDir $d)) {
            Remove-Item -LiteralPath $d -Recurse -Force -ErrorAction SilentlyContinue
            if (-not (Test-Path -LiteralPath $d)) { $swept++ }
        }
    }
    # Run entries: exact name, or a command that starts something inside the program's own folder
    foreach ($rk in @('HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run','HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run','HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Run')) {
        $item = Get-Item -LiteralPath $rk -ErrorAction SilentlyContinue
        if (-not $item) { continue }
        foreach ($pr in @($item.GetValueNames())) {
            $val = [string]$item.GetValue($pr, '', 'DoNotExpandEnvironmentNames')
            $hit = ($names | Where-Object { $_ -ieq $pr })
            if (-not $hit -and $installDir -and $val.IndexOf($installDir + '\', [StringComparison]::OrdinalIgnoreCase) -ge 0) { $hit = $true }
            if ($hit) { Remove-ItemProperty -LiteralPath $rk -Name $pr -ErrorAction SilentlyContinue; $swept++ }
        }
    }
    if ($installDir) {
        # services whose binary lived in the program's own folder
        foreach ($sk in @(Get-ChildItem -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Services' -ErrorAction SilentlyContinue)) {
            $img = ''
            try { $img = [string]$sk.GetValue('ImagePath', '', 'DoNotExpandEnvironmentNames') } catch { }
            if ($img -and $img.IndexOf($installDir + '\', [StringComparison]::OrdinalIgnoreCase) -ge 0) {
                $sn = $sk.PSChildName
                $p = Start-Process -FilePath 'sc.exe' -ArgumentList @('delete', ('"' + $sn + '"')) -WindowStyle Hidden -PassThru
                if ($p) { [void]$p.WaitForExit(15000) }
                Write-Output ("  service removed: " + $sn); $swept++
            }
        }
        # scheduled tasks that run something from the program's own folder (never \Microsoft\ tasks)
        if (Get-Command Get-ScheduledTask -ErrorAction SilentlyContinue) {
            foreach ($tk in @(Get-ScheduledTask -ErrorAction SilentlyContinue | Where-Object { $_.TaskPath -notlike '\Microsoft\*' })) {
                $hit = $false
                foreach ($ac in @($tk.Actions)) { try { if ([string]$ac.Execute -and ([Environment]::ExpandEnvironmentVariables([string]$ac.Execute).Trim('"')).StartsWith($installDir + '\', [StringComparison]::OrdinalIgnoreCase)) { $hit = $true } } catch { } }
                if ($hit) { $tk | Unregister-ScheduledTask -Confirm:$false -ErrorAction SilentlyContinue; Write-Output ("  task removed: " + $tk.TaskPath + $tk.TaskName); $swept++ }
            }
        }
    }
    Write-Output ("traces swept for: " + $app.Name + " (" + $swept + " item(s); names: " + (($names | ForEach-Object { $_ }) -join ', ') + $(if ($installDir) { '; folder: ' + $installDir } else { '' }) + ")")
}
}
