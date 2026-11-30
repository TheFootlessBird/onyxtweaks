# STORAGE ENGINE (core) - size helpers, startup items, operation history, recycle/delete helpers.
# The hub scanners (large files, duplicates, folder analyzer, projects, history export) live in
# modules\storage-pro.ps1 and are merged into this table by modules\storage-ui.ps1.
# All scriptblocks are self-contained: they use only their parameters, $env: and .NET/PowerShell
# built-ins (scriptblocks returned by this file are invoked from the main script scope, so
# script-scope variables of the caller are visible, but nothing from this file's scope is).
# Exception: DeletePaths / RecyclePaths are closures over the path guard + junction-safe tree
# remover defined below, so the safety net travels with them wherever they are invoked.
#
# Edge-case rules every scanner follows:
#  - reparse points (junctions, symlinks, OneDrive/cloud placeholders) are never recursed into;
#  - cloud-only files (Offline / RecallOnOpen / RecallOnDataAccess) are never read or hashed
#    (reading them would download them);
#  - access-denied / too-long paths are skipped and counted, never fatal;
#  - the cancel callback is polled inside the per-file loops, so a folder with millions of
#    entries still cancels within a fraction of a second.

# Returns a reason string when $p must never be deleted or recycled, '' when it is fine.
$guard = {
    param([string]$p)
    if ([string]::IsNullOrWhiteSpace($p)) { return 'empty path' }
    $p = $p.Trim()
    if ($p.IndexOfAny([char[]]'*?<>|"') -ge 0) { return 'wildcard or invalid characters' }
    if ($p -notmatch '^(?:[A-Za-z]:\\|\\\\[^\\?.][^\\]*\\[^\\]+)') { return 'not an absolute path' }
    $full = $p
    try { $full = [IO.Path]::GetFullPath($p) } catch { }
    $full = $full.TrimEnd('\')
    if ($full -match '^[A-Za-z]:$' -or $full -match '^\\\\[^\\]+\\[^\\]+$') { return 'drive or share root' }
    $low = $full.ToLowerInvariant()
    if ($low -match '\\(system volume information|\$recycle\.bin)(\\|$)') { return 'system area' }
    $crit = New-Object System.Collections.ArrayList
    foreach ($v in @($env:SystemRoot, $env:windir, $env:ProgramFiles, ${env:ProgramFiles(x86)}, $env:ProgramW6432, $env:ProgramData, $env:ALLUSERSPROFILE, $env:USERPROFILE, $env:PUBLIC, $env:APPDATA, $env:LOCALAPPDATA)) { if ($v) { [void]$crit.Add([string]$v) } }
    foreach ($sf in @('Windows', 'System', 'SystemX86', 'ProgramFiles', 'ProgramFilesX86', 'CommonProgramFiles', 'CommonApplicationData', 'UserProfile', 'ApplicationData', 'LocalApplicationData', 'Desktop', 'MyDocuments', 'StartMenu', 'Startup', 'CommonStartup')) {
        try { $v = [Environment]::GetFolderPath($sf); if ($v) { [void]$crit.Add($v) } } catch { }
    }
    $usersRoot = ''
    try { if ($env:USERPROFILE) { $usersRoot = [IO.Path]::GetDirectoryName($env:USERPROFILE.TrimEnd('\')) } } catch { }
    if ($usersRoot) { [void]$crit.Add($usersRoot) }
    foreach ($c in $crit) {
        $cl = ([string]$c).Trim().TrimEnd('\').ToLowerInvariant()
        if ($cl.Length -lt 3) { continue }
        if ($low -eq $cl) { return 'system folder' }
        if ($cl.StartsWith($low + '\')) { return 'contains a system folder' }
    }
    if ($usersRoot -and $usersRoot.Length -gt 3) {
        $ul = $usersRoot.TrimEnd('\').ToLowerInvariant()
        if ($low.StartsWith($ul + '\') -and $low.Substring($ul.Length + 1).IndexOf('\') -lt 0) { return 'user profile folder' }
    }
    $win = ''
    try { $win = [Environment]::GetFolderPath('Windows') } catch { }
    if (-not $win) { $win = [string]$env:SystemRoot }
    if ($win -and $win.Length -gt 3) {
        $wl = $win.TrimEnd('\').ToLowerInvariant()
        if ($low.StartsWith($wl + '\')) {
            $rel = $low.Substring($wl.Length + 1)
            $ok = ($rel -eq 'memory.dmp')
            foreach ($a in @('temp', 'minidump', 'livekernelreports', 'softwaredistribution\download')) { if ($rel.StartsWith($a + '\')) { $ok = $true; break } }
            if (-not $ok) { return 'inside the Windows folder' }
        }
    }
    return ''
}

# Bottom-up delete of a folder tree. Junctions/symlinks inside it are removed as LINKS (never
# followed), read-only attributes are cleared, locked/denied entries are skipped and counted.
$removeTree = {
    param([string]$path)
    $fails = 0
    $root = New-Object System.IO.DirectoryInfo $path
    if (([int]$root.Attributes -band 0x400) -ne 0) { [IO.Directory]::Delete($root.FullName, $false); return 0 }
    $order = New-Object System.Collections.ArrayList
    $stack = New-Object System.Collections.Stack
    $stack.Push($root.FullName)
    while ($stack.Count -gt 0) {
        $d = $stack.Pop()
        [void]$order.Add($d)
        $cur = New-Object System.IO.DirectoryInfo $d
        $files = @(); $dirs = @()
        try { $files = $cur.GetFiles() } catch { $fails++ }
        foreach ($f in $files) {
            try {
                if (([int]$f.Attributes -band 1) -ne 0) { $f.Attributes = [IO.FileAttributes]([int]$f.Attributes -band (-bnot 1)) }
                $f.Delete()
            } catch { $fails++ }
        }
        try { $dirs = $cur.GetDirectories() } catch { $fails++ }
        foreach ($sd in $dirs) {
            try {
                if (([int]$sd.Attributes -band 0x400) -ne 0) { [IO.Directory]::Delete($sd.FullName, $false) }
                else { $stack.Push($sd.FullName) }
            } catch { $fails++ }
        }
    }
    for ($i = $order.Count - 1; $i -ge 0; $i--) {
        try {
            $dd = New-Object System.IO.DirectoryInfo $order[$i]
            if (([int]$dd.Attributes -band 1) -ne 0) { $dd.Attributes = [IO.FileAttributes]([int]$dd.Attributes -band (-bnot 1)) }
            $dd.Delete($false)
        } catch { $fails++ }
    }
    return $fails
}

$S = @{

    FormatSize = {
        param($b)
        $b = [double]$b
        if ($b -ge 1TB) { return ('{0:N2} TB' -f ($b / 1TB)) }
        if ($b -ge 1GB) { return ('{0:N2} GB' -f ($b / 1GB)) }
        if ($b -ge 1MB) { return ('{0:N1} MB' -f ($b / 1MB)) }
        if ($b -ge 1KB) { return ('{0:N0} KB' -f ($b / 1KB)) }
        return ("$([int64]$b) B")
    }

    # Recursive size of a path (file or folder). Skips reparse points. Never throws.
    MeasurePath = {
        param([string]$path)
        if (-not $path) { return [int64]0 }
        try { $it = Get-Item -LiteralPath $path -Force -ErrorAction Stop } catch { return [int64]0 }
        if (-not $it.PSIsContainer) { return [int64]$it.Length }
        $total = [int64]0
        $stack = New-Object System.Collections.Stack
        $stack.Push($it.FullName)
        while ($stack.Count -gt 0) {
            $d = $stack.Pop()
            try { $di = New-Object System.IO.DirectoryInfo $d } catch { continue }
            try { foreach ($f in $di.EnumerateFiles()) { try { $total += $f.Length } catch { } } } catch { }
            try {
                foreach ($sd in $di.EnumerateDirectories()) {
                    try { if (($sd.Attributes -band [IO.FileAttributes]::ReparsePoint) -eq 0) { $stack.Push($sd.FullName) } } catch { }
                }
            } catch { }
        }
        return [int64]$total
    }

    # Sum sizes of a list of paths (for confirm dialogs).
    MeasureList = {
        param($paths)
        $total = [int64]0
        foreach ($p in @($paths)) {
            if (-not $p) { continue }
            try { $it = Get-Item -LiteralPath $p -Force -ErrorAction Stop } catch { continue }
            if ($it.PSIsContainer) {
                if (([int]$it.Attributes -band 0x400) -ne 0) { continue }
                $stack = New-Object System.Collections.Stack
                $stack.Push($it.FullName)
                while ($stack.Count -gt 0) {
                    $d = $stack.Pop()
                    try { $di = New-Object System.IO.DirectoryInfo $d } catch { continue }
                    try { foreach ($f in $di.EnumerateFiles()) { try { $total += $f.Length } catch { } } } catch { }
                    try { foreach ($sd in $di.EnumerateDirectories()) { try { if (($sd.Attributes -band [IO.FileAttributes]::ReparsePoint) -eq 0) { $stack.Push($sd.FullName) } } catch { } } } catch { }
                }
            } else { $total += [int64]$it.Length }
        }
        return [int64]$total
    }

    # Startup items: Run/RunOnce keys (HKLM/HKCU + 32-bit), Startup folders, logon/boot scheduled tasks.
    # Present entries are Enabled (ONYX has not stashed them); entries ONYX stashed are listed from the
    # backup file as Enabled=$false so they can be restored one by one. WinDisabled = switched off in
    # Task Manager / Settings (StartupApproved, odd first byte) - still Enabled from ONYX's point of view.
    # Startup entries the bulk/recommended sweeps never touch: tools ONYX itself installs or relies on
    # (Process Lasso, ParkControl, ProcessGovernor), security software, and input/audio driver helpers.
    # Still listed and individually toggleable - only the "disable ALL" paths skip them.
    StartupKeepRx = '(?i)process ?lasso|processgovernor|park ?control|bitsum|onyx|securityhealth|windows ?defender|malwarebytes|mbam|realtek|rtkaud|rthdvcpl|waves ?maxx|synaptics|syntp|elan|etdctrl|precision ?touchpad|lghub|logitech ?g|razer|synapse|steelseries|icue|corsair|wooting|nahimic|dolby'
    GetStartupItems = {
        param($backupPath)
        $keepRx = '(?i)process ?lasso|processgovernor|park ?control|bitsum|onyx|securityhealth|windows ?defender|malwarebytes|mbam|realtek|rtkaud|rthdvcpl|waves ?maxx|synaptics|syntp|elan|etdctrl|precision ?touchpad|lghub|logitech ?g|razer|synapse|steelseries|icue|corsair|wooting|nahimic|dolby'
        # executable behind a command line: handles quotes, %VARS%, arguments and unquoted spaces
        $exeOf = {
            param([string]$cmd)
            if (-not $cmd) { return '' }
            $c = $cmd.Trim()
            try { $c = [Environment]::ExpandEnvironmentVariables($c) } catch { }
            if ($c.StartsWith('"')) {
                $e = $c.IndexOf('"', 1)
                if ($e -gt 1) { return $c.Substring(1, $e - 1) }
                return $c.Trim('"')
            }
            $m = [regex]::Match($c, '^(.+?\.(exe|com|bat|cmd|lnk|vbs|js|ps1|scr))(?=\s|,|$)', 'IgnoreCase')
            if ($m.Success) { return $m.Groups[1].Value }
            return (($c -split '\s+', 2)[0])
        }
        $items = New-Object System.Collections.ArrayList
        $records = @{}
        if ($backupPath -and (Test-Path -LiteralPath $backupPath)) {
            try {
                $bk = Get-Content -LiteralPath $backupPath -Raw -ErrorAction Stop | ConvertFrom-Json
                foreach ($r in @($bk.items)) { if ($r -and $r.id) { $records[[string]$r.id] = $r } }
            } catch { }
        }
        $userStartup = "$env:APPDATA\Microsoft\Windows\Start Menu\Programs\Startup"
        if (-not $env:APPDATA) { try { $userStartup = [Environment]::GetFolderPath('Startup') } catch { $userStartup = '' } }
        $commonStartup = "$env:ProgramData\Microsoft\Windows\Start Menu\Programs\Startup"
        if (-not $env:ProgramData) { try { $commonStartup = [Environment]::GetFolderPath('CommonStartup') } catch { $commonStartup = '' } }
        $apBase = '\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\'
        $approved = @{}
        foreach ($ak in @(
                @('HKCU:' + $apBase + 'Run', 'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run'),
                @('HKCU:' + $apBase + 'Run32', 'HKCU:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Run'),
                @('HKLM:' + $apBase + 'Run', 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run'),
                @('HKLM:' + $apBase + 'Run32', 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Run'),
                @('HKCU:' + $apBase + 'StartupFolder', $userStartup),
                @('HKLM:' + $apBase + 'StartupFolder', $commonStartup))) {
            if (-not $ak[1]) { continue }
            try {
                $rk = Get-Item -LiteralPath $ak[0] -ErrorAction Stop
                foreach ($vn in @($rk.GetValueNames())) {
                    try {
                        $bytes = $rk.GetValue($vn)
                        if ($bytes -is [byte[]] -and $bytes.Length -gt 0) { $approved[($ak[1] + '|' + $vn).ToLowerInvariant()] = @{ Key = $ak[0]; Name = $vn; Off = (($bytes[0] -band 1) -eq 1) } }
                    } catch { }
                }
            } catch { }
        }
        $keys = @(
            @('HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run', 'Registry (user)'),
            @('HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\RunOnce', 'Registry (user, once)'),
            @('HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run', 'Registry (machine)'),
            @('HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\RunOnce', 'Registry (machine, once)'),
            @('HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Run', 'Registry (machine 32-bit)'),
            @('HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\RunOnce', 'Registry (machine 32-bit, once)'),
            @('HKCU:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Run', 'Registry (user 32-bit)')
        )
        $labelOf = @{}
        foreach ($k in $keys) { $labelOf[$k[0]] = $k[1] }
        $seen = @{}
        foreach ($k in $keys) {
            $rk = $null
            try { $rk = Get-Item -LiteralPath $k[0] -ErrorAction Stop } catch { continue }
            $names = @()
            try { $names = @($rk.GetValueNames()) } catch { continue }
            foreach ($vn in $names) {
                if ($null -eq $vn) { continue }
                $raw = ''
                try { $raw = [string]$rk.GetValue($vn, '', [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames) } catch { }
                $nm = if ($vn -eq '') { '(default)' } else { $vn }
                $id = $k[0] + '|' + $nm
                $seen[$id] = $true
                $ap = $approved[($k[0] + '|' + $vn).ToLowerInvariant()]
                [void]$items.Add([pscustomobject]@{ Id = $id; Kind = 'Registry'; Name = $nm; Command = $raw; Source = $k[1]; Location = $k[0]; Enabled = $true; Protected = (($nm + ' ' + $raw) -match $keepRx); WinDisabled = [bool]($ap -and $ap.Off); ApprovedKey = $(if ($ap) { $ap.Key } else { '' }); ApprovedName = $(if ($ap) { $ap.Name } else { '' }); ExePath = (& $exeOf $raw) })
            }
        }
        $wsh = $null
        try { $wsh = New-Object -ComObject WScript.Shell -ErrorAction Stop } catch { }
        $folders = @(
            @($userStartup, 'Startup folder (user)'),
            @($commonStartup, 'Startup folder (all users)')
        )
        foreach ($f in $folders) {
            if (-not $f[0]) { continue }
            $labelOf[$f[0]] = $f[1]
            try { $fl = @(Get-ChildItem -LiteralPath $f[0] -Force -ErrorAction Stop | Where-Object { $_.Name -ne 'desktop.ini' -and -not $_.PSIsContainer }) } catch { $fl = @() }
            foreach ($it in @($fl)) {
                $id = $f[0] + '|' + $it.Name
                $seen[$id] = $true
                $target = ''
                if ($wsh -and $it.Extension -eq '.lnk') { try { $sc = $wsh.CreateShortcut($it.FullName); $target = [string]$sc.TargetPath + ' ' + [string]$sc.Arguments } catch { } }
                $ap = $approved[($f[0] + '|' + $it.Name).ToLowerInvariant()]
                [void]$items.Add([pscustomobject]@{ Id = $id; Kind = 'Folder'; Name = $it.Name; Command = $it.FullName; Source = $f[1]; Location = $f[0]; Enabled = $true; Protected = (($it.Name + ' ' + $target) -match $keepRx); WinDisabled = [bool]($ap -and $ap.Off); ApprovedKey = $(if ($ap) { $ap.Key } else { '' }); ApprovedName = $(if ($ap) { $ap.Name } else { '' }); ExePath = $it.FullName })
            }
        }
        if ($wsh) { try { [void][Runtime.InteropServices.Marshal]::ReleaseComObject($wsh) } catch { } }
        try {
            $tasks = @(Get-ScheduledTask -ErrorAction Stop | Where-Object { ($_.TaskPath -notlike '\Microsoft\*') -and (@($_.Triggers | Where-Object { "$($_.CimClass.CimClassName)" -match 'MSFT_TaskLogonTrigger|MSFT_TaskBootTrigger' }).Count -gt 0) })
        } catch { $tasks = @() }
        foreach ($t in @($tasks)) {
            $id = 'task|' + $t.TaskPath + $t.TaskName
            $exec = @($t.Actions | ForEach-Object { try { [string]$_.Execute } catch { '' } }) -join ' '
            [void]$items.Add([pscustomobject]@{ Id = $id; Kind = 'Task'; Name = $t.TaskName; Command = ($t.TaskPath); Source = 'Scheduled task (logon/boot)'; Location = $t.TaskPath + $t.TaskName; TaskPath = $t.TaskPath; Enabled = ($t.State -ne 'Disabled'); Protected = (($t.TaskPath + $t.TaskName + ' ' + $exec) -match $keepRx); WinDisabled = $false; ApprovedKey = ''; ApprovedName = ''; ExePath = (& $exeOf ([string]@($t.Actions)[0].Execute)) })
        }
        # entries ONYX stashed (no longer present in the registry / startup folder): listed so they can be restored
        foreach ($rid in @($records.Keys)) {
            if ($seen.ContainsKey($rid)) { continue }
            $r = $records[$rid]
            $kind = [string]$r.kind
            if ($kind -ne 'Registry' -and $kind -ne 'Folder') { continue }
            $loc = [string]$r.location
            $lbl = $labelOf[$loc]; if (-not $lbl) { $lbl = $kind }
            $val = [string]$r.value
            [void]$items.Add([pscustomobject]@{ Id = $rid; Kind = $kind; Name = [string]$r.name; Command = $val; Source = ($lbl + ' - stashed by ONYX'); Location = $loc; Enabled = $false; Protected = (([string]$r.name + ' ' + $val) -match $keepRx); WinDisabled = $false; ApprovedKey = ''; ApprovedName = ''; ExePath = $(if ($kind -eq 'Folder') { $val } else { & $exeOf $val }) })
        }
        return $items
    }

    # Enable/disable a startup item. Registry + folder items are moved aside and recorded in
    # the backup file; scheduled tasks use the native Disable/Enable-ScheduledTask.
    # Order of operations guarantees nothing is ever removed without a saved record, and a
    # failed removal never leaves a stale record behind.
    SetStartupState = {
        param($item, [bool]$enable, $backupPath)
        if (-not $item -or -not $backupPath) { return 'Could not change: missing item or backup path' }
        $dir = Split-Path -Parent $backupPath
        try { if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir -ErrorAction Stop | Out-Null } } catch { return ('Could not change: backup folder not writable (' + $_.Exception.Message + ')') }
        $records = New-Object System.Collections.ArrayList
        if (Test-Path -LiteralPath $backupPath) {
            try {
                $bk = Get-Content -LiteralPath $backupPath -Raw -ErrorAction Stop | ConvertFrom-Json
                foreach ($r in @($bk.items)) { if ($r) { [void]$records.Add($r) } }
            } catch {
                # unreadable backup: preserve it instead of silently overwriting the only restore data
                try { Copy-Item -LiteralPath $backupPath -Destination ($backupPath + '.corrupt-' + (Get-Date -Format 'yyyyMMdd-HHmmss')) -Force -ErrorAction Stop }
                catch { return 'Could not change: the startup backup file is unreadable and could not be preserved' }
            }
        }
        $saveFn = {
            param($recs, $path)
            $tmp = $path + '.tmp'
            [pscustomobject]@{ items = @($recs) } | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $tmp -Encoding UTF8 -ErrorAction Stop
            Move-Item -LiteralPath $tmp -Destination $path -Force -ErrorAction Stop
        }
        $without = {
            param($recs, $id)
            $kept = New-Object System.Collections.ArrayList
            foreach ($r in @($recs)) { if ([string]$r.id -ne [string]$id) { [void]$kept.Add($r) } }
            return , $kept
        }
        $find = {
            param($recs, $id)
            foreach ($r in @($recs)) { if ([string]$r.id -eq [string]$id) { return $r } }
            return $null
        }
        $approveOn = {
            param($it)
            Set-ItemProperty -LiteralPath $it.ApprovedKey -Name $it.ApprovedName -Value ([byte[]](2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)) -Type Binary -ErrorAction Stop
        }
        if ($item.Kind -eq 'Task') {
            $tp = [string]$item.TaskPath
            if (-not $tp) { $tp = [string]$item.Location }
            $tk = $null
            # exact match (task names may contain wildcard characters such as [ ] * ?)
            try { $tk = @(Get-ScheduledTask -TaskPath $tp -ErrorAction Stop | Where-Object { $_.TaskName -eq $item.Name }) | Select-Object -First 1 } catch { }
            if (-not $tk) { try { $tk = @(Get-ScheduledTask -ErrorAction Stop | Where-Object { $_.TaskPath -eq $tp -and $_.TaskName -eq $item.Name }) | Select-Object -First 1 } catch { } }
            if (-not $tk) {
                if ($enable -and (& $find $records $item.Id)) {
                    try { & $saveFn (& $without $records $item.Id) $backupPath } catch { }
                    return ('Task no longer exists - record cleared: ' + $item.Name)
                }
                return ('Task change failed: task not found (' + $item.Name + ')')
            }
            try {
                if ($enable) { $tk | Enable-ScheduledTask -ErrorAction Stop | Out-Null } else { $tk | Disable-ScheduledTask -ErrorAction Stop | Out-Null }
            } catch { return ('Task change failed: ' + $_.Exception.Message) }
            try {
                if ($enable) { & $saveFn (& $without $records $item.Id) $backupPath }
                elseif (-not (& $find $records $item.Id)) {
                    [void]$records.Add([pscustomobject]@{ id = $item.Id; kind = 'Task'; location = $tp; name = $item.Name; value = ''; saved = (Get-Date -Format 's') })
                    & $saveFn $records $backupPath
                }
            } catch { }
            return ($(if ($enable) { 'Enabled' } else { 'Disabled' }) + ' task: ' + $item.Name)
        }
        if ($item.Kind -eq 'Registry') {
            $psName = [string]$item.Name
            if ($enable) {
                $rec = & $find $records $item.Id
                if (-not $rec) {
                    if ($item.WinDisabled -and $item.ApprovedKey) {
                        try { & $approveOn $item; return ('Enabled in Windows startup settings: ' + $psName) } catch { return ('Could not enable: ' + $_.Exception.Message) }
                    }
                    return ('Nothing to restore for ' + $psName)
                }
                try {
                    if (-not (Test-Path -LiteralPath $rec.location)) { New-Item -Path $rec.location -Force -ErrorAction Stop | Out-Null }
                    $vk = 'String'
                    if ([string]$rec.vkind -eq 'ExpandString') { $vk = 'ExpandString' }
                    New-ItemProperty -LiteralPath $rec.location -Name $rec.name -Value ([string]$rec.value) -PropertyType $vk -Force -ErrorAction Stop | Out-Null
                } catch { return ('Restore failed: ' + $_.Exception.Message) }
                try { & $saveFn (& $without $records $item.Id) $backupPath } catch { return ('Restored ' + $psName + ' (backup file could not be updated: ' + $_.Exception.Message + ')') }
                return ('Restored startup entry: ' + $psName)
            }
            $val = $null; $vkind = 'String'
            try {
                $rk = Get-Item -LiteralPath $item.Location -ErrorAction Stop
                $vn = if ($psName -eq '(default)') { '' } else { $psName }
                $val = $rk.GetValue($vn, $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
                try { $vkind = [string]$rk.GetValueKind($vn) } catch { }
            } catch { }
            if ($null -eq $val) { return ('Could not read ' + $psName) }
            if ($val -is [array]) { $val = ($val -join ' ') }
            $next = & $without $records $item.Id
            [void]$next.Add([pscustomobject]@{ id = $item.Id; kind = 'Registry'; location = $item.Location; name = $psName; value = [string]$val; vkind = $vkind; saved = (Get-Date -Format 's') })
            try { & $saveFn $next $backupPath } catch { return ('Could not disable ' + $psName + ': backup file not writable (' + $_.Exception.Message + ')') }
            try { Remove-ItemProperty -LiteralPath $item.Location -Name $psName -ErrorAction Stop }
            catch {
                try { & $saveFn $records $backupPath } catch { }
                return ('Could not disable: ' + $_.Exception.Message)
            }
            return ('Disabled startup entry: ' + $psName)
        }
        if ($item.Kind -eq 'Folder') {
            if ($enable) {
                $rec = & $find $records $item.Id
                if (-not $rec) {
                    if ($item.WinDisabled -and $item.ApprovedKey) {
                        try { & $approveOn $item; return ('Enabled in Windows startup settings: ' + $item.Name) } catch { return ('Could not enable: ' + $_.Exception.Message) }
                    }
                    return ('Nothing to restore for ' + $item.Name)
                }
                $dest = Join-Path $rec.location $rec.name
                if (Test-Path -LiteralPath $dest) {
                    try { & $saveFn (& $without $records $item.Id) $backupPath } catch { }
                    return ('Already present - record cleared: ' + $item.Name)
                }
                if (-not $rec.value -or -not (Test-Path -LiteralPath ([string]$rec.value))) {
                    try { & $saveFn (& $without $records $item.Id) $backupPath } catch { }
                    return ('Restore failed: the stashed copy is missing (' + $item.Name + ') - record cleared')
                }
                try {
                    if (-not (Test-Path -LiteralPath $rec.location)) { New-Item -ItemType Directory -Force -Path $rec.location -ErrorAction Stop | Out-Null }
                    Move-Item -LiteralPath $rec.value -Destination $dest -ErrorAction Stop
                } catch { return ('Restore failed: ' + $_.Exception.Message) }
                try { & $saveFn (& $without $records $item.Id) $backupPath } catch { }
                return ('Restored startup item: ' + $item.Name)
            }
            $src = [string]$item.Command
            if (-not $src -or -not (Test-Path -LiteralPath $src)) { return ('Could not disable: file not found (' + $item.Name + ')') }
            $stash = Join-Path $dir 'startup-disabled'
            $destDir = Join-Path $stash (Get-Date -Format 'yyyyMMdd-HHmmss')
            try { if (-not (Test-Path -LiteralPath $destDir)) { New-Item -ItemType Directory -Force -Path $destDir -ErrorAction Stop | Out-Null } } catch { return ('Could not disable: ' + $_.Exception.Message) }
            $dest = Join-Path $destDir $item.Name
            if (Test-Path -LiteralPath $dest) { $dest = Join-Path $destDir ([IO.Path]::GetFileNameWithoutExtension($item.Name) + '-' + [guid]::NewGuid().ToString('N').Substring(0, 6) + [IO.Path]::GetExtension($item.Name)) }
            try { Move-Item -LiteralPath $src -Destination $dest -ErrorAction Stop } catch { return ('Could not disable: ' + $_.Exception.Message) }
            $next = & $without $records $item.Id
            [void]$next.Add([pscustomobject]@{ id = $item.Id; kind = 'Folder'; location = $item.Location; name = $item.Name; value = $dest; saved = (Get-Date -Format 's') })
            try { & $saveFn $next $backupPath } catch {
                try { Move-Item -LiteralPath $dest -Destination $src -ErrorAction Stop } catch { }
                return ('Could not disable ' + $item.Name + ': backup file not writable')
            }
            return ('Disabled startup item: ' + $item.Name)
        }
        return 'Unknown item kind'
    }

    # Append one operation record to the JSONL history file.
    AddHistory = {
        param($path, $op, $count, $bytes, $outcome)
        try {
            $dir = Split-Path -Parent $path
            if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
            $rec = [pscustomobject]@{ Time = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'); Op = [string]$op; Count = [int]$count; Bytes = [int64]$bytes; Outcome = [string]$outcome }
            Add-Content -LiteralPath $path -Value ($rec | ConvertTo-Json -Compress) -Encoding UTF8 -ErrorAction Stop
            return $rec
        } catch { return $null }
    }

    # Read the last N history records (newest last). Returns array.
    ReadHistory = {
        param($path, [int]$max)
        $res = New-Object System.Collections.ArrayList
        if (-not $path -or -not (Test-Path -LiteralPath $path)) { return $res }
        try { $lines = @(Get-Content -LiteralPath $path -ErrorAction Stop) } catch { return $res }
        $take = $lines
        if ($max -gt 0 -and $lines.Count -gt $max) { $take = $lines[($lines.Count - $max)..($lines.Count - 1)] }
        foreach ($ln in @($take)) {
            if (-not $ln) { continue }
            try { [void]$res.Add(($ln | ConvertFrom-Json)) } catch { }
        }
        return $res
    }

    # Totals over the whole history file.
    HistoryTotals = {
        param($path)
        $ops = 0; $bytes = [int64]0
        if ($path -and (Test-Path -LiteralPath $path)) {
            try { $lines = @(Get-Content -LiteralPath $path -ErrorAction Stop) } catch { $lines = @() }
            foreach ($ln in @($lines)) {
                if (-not $ln) { continue }
                try { $r = $ln | ConvertFrom-Json; $ops++; $bytes += [int64]$r.Bytes } catch { }
            }
        }
        return [pscustomobject]@{ Ops = $ops; Bytes = $bytes }
    }

}

# Reason string ('' = allowed) - exposed for the UI so it can grey out rows before anyone clicks.
$S.ProtectReason = $guard

# Send files/folders to the Recycle Bin. Returns Ok/Fail/Blocked counts and total bytes.
$S.RecyclePaths = {
    param($paths)
    try { Add-Type -AssemblyName Microsoft.VisualBasic -ErrorAction Stop } catch { }
    $ok = 0; $fail = 0; $blocked = 0; $bytes = [int64]0
    foreach ($p in @($paths)) {
        $why = & $guard ([string]$p)
        if ($why) { $blocked++; continue }
        try {
            $it = Get-Item -LiteralPath $p -Force -ErrorAction Stop
            if ($it.PSIsContainer) {
                $stack = New-Object System.Collections.Stack
                $stack.Push($it.FullName)
                if (([int]$it.Attributes -band 0x400) -ne 0) { $stack.Clear() }
                while ($stack.Count -gt 0) {
                    $d = $stack.Pop()
                    try { $di = New-Object System.IO.DirectoryInfo $d } catch { continue }
                    try { foreach ($f in $di.EnumerateFiles()) { try { $bytes += $f.Length } catch { } } } catch { }
                    try { foreach ($sd in $di.EnumerateDirectories()) { try { if (($sd.Attributes -band [IO.FileAttributes]::ReparsePoint) -eq 0) { $stack.Push($sd.FullName) } } catch { } } } catch { }
                }
                [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteDirectory($it.FullName, 'OnlyErrorDialogs', 'SendToRecycleBin')
            } else {
                if (([int]$it.Attributes -band 4) -ne 0) { $blocked++; continue }   # system file
                $bytes += [int64]$it.Length
                [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteFile($it.FullName, 'OnlyErrorDialogs', 'SendToRecycleBin')
            }
            $ok++
        } catch { $fail++ }
    }
    return [pscustomobject]@{ Ok = $ok; Fail = ($fail + $blocked); Blocked = $blocked; Bytes = $bytes }
}.GetNewClosure()

# Permanent delete. Junction-safe (links are removed, never followed). Returns Ok/Fail/Blocked counts and total bytes.
$S.DeletePaths = {
    param($paths)
    $ok = 0; $fail = 0; $blocked = 0; $bytes = [int64]0
    foreach ($p in @($paths)) {
        $why = & $guard ([string]$p)
        if ($why) { $blocked++; continue }
        try {
            $it = Get-Item -LiteralPath $p -Force -ErrorAction Stop
            if ($it.PSIsContainer) {
                $isLink = (([int]$it.Attributes -band 0x400) -ne 0)
                $sz = [int64]0
                if (-not $isLink) {
                    $stack = New-Object System.Collections.Stack
                    $stack.Push($it.FullName)
                    while ($stack.Count -gt 0) {
                        $d = $stack.Pop()
                        try { $di = New-Object System.IO.DirectoryInfo $d } catch { continue }
                        try { foreach ($f in $di.EnumerateFiles()) { try { $sz += $f.Length } catch { } } } catch { }
                        try { foreach ($sd in $di.EnumerateDirectories()) { try { if (($sd.Attributes -band [IO.FileAttributes]::ReparsePoint) -eq 0) { $stack.Push($sd.FullName) } } catch { } } } catch { }
                    }
                }
                $left = & $removeTree $it.FullName
                if ((Test-Path -LiteralPath $it.FullName) -or $left -gt 0) {
                    $rest = [int64]0
                    if (Test-Path -LiteralPath $it.FullName) { try { $rest = [int64](& $S.MeasurePath $it.FullName) } catch { } }
                    $bytes += [Math]::Max([int64]0, $sz - $rest)
                    $fail++
                    continue
                }
                $bytes += $sz
            } else {
                if (([int]$it.Attributes -band 4) -ne 0) { $blocked++; continue }   # system file
                if (([int]$it.Attributes -band 1) -ne 0) { try { $it.Attributes = [IO.FileAttributes]([int]$it.Attributes -band (-bnot 1)) } catch { } }
                $len = [int64]$it.Length
                Remove-Item -LiteralPath $it.FullName -Force -ErrorAction Stop
                $bytes += $len
            }
            $ok++
        } catch { $fail++ }
    }
    return [pscustomobject]@{ Ok = $ok; Fail = ($fail + $blocked); Blocked = $blocked; Bytes = $bytes }
}.GetNewClosure()

$S
