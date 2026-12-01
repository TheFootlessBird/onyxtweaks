# STORAGE CORE UI - dot-sourced into Optimiser.ps1 scope. The Storage hub itself (tabs, cleanup views) is
# modules\storage-hub.ps1 and its scanners are modules\storage-pro.ps1; both are loaded at the end of this file.
# Here: shared log, scan guard, history helpers, list/button helpers and the startup sweep that Home and
# the one-click setup use for free.
$script:Storage = & (Join-Path $Root 'modules\storage.ps1')
# hub scanners (large files, duplicates, analyzer, projects, history export) join the core engine table
$onyxModPath = Test-OnyxModule 'storage-pro'
if ($onyxModPath -and $script:Storage -is [hashtable]) {
    $stPro = & $onyxModPath
    if ($stPro -is [hashtable]) { foreach ($k in @($stPro.Keys)) { $script:Storage[$k] = $stPro[$k] } }
}
$script:HistoryPath = Join-Path $script:StateDir 'history.jsonl'
$script:StStartupBackup = Join-Path $script:StateDir 'startup-backup.json'
$script:StCancel = $false
$script:StActiveTab = 'Deep'
$script:JunkCollapsed = $script:JunkCollapsed
if (-not $script:JunkCollapsed) { $script:JunkCollapsed = @{} }
$script:PrivCollapsed = @{}
$script:MaintCollapsed = @{}

function Write-StLog([string]$m) {
    try { $script:txtJunkLog.AppendText("$m`r`n"); $script:txtJunkLog.ScrollToEnd() } catch { }
    try { Write-Log $m '#CDD4EE' } catch { }
    try { Flush-UI } catch { }
}
function Get-StCancel { return ([bool]$script:StCancel -or [bool]$script:StClosing) }
function Set-StCancel([bool]$v) { $script:StCancel = $v }

# One storage scan at a time: Flush-UI pumps clicks while a scan runs, so without this a second
# SCAN (or a folder click in the analyzer) would start a nested scan sharing the cancel flag.
$script:StScanBusy = $false
$script:StClosing = $false
function Enter-StScan([string]$what) {
    if ($script:StScanBusy) { Write-StLog ('Another storage scan is running - cancel it or wait before starting ' + $what + '.'); return $false }
    $script:StScanBusy = $true
    $script:StCancel = $false
    return $true
}
function Exit-StScan { $script:StScanBusy = $false; $script:StCancel = $false }

# Number box parsing that works with either decimal separator and never throws.
function ConvertTo-StNumber([string]$text, [double]$default, [double]$min, [double]$max) {
    $v = $default
    try {
        $t = ([string]$text).Trim().Replace(',', '.')
        $d = 0.0
        if ([double]::TryParse($t, [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$d)) { $v = $d }
    } catch { }
    if ([double]::IsNaN($v) -or [double]::IsInfinity($v) -or $v -le 0) { $v = $default }
    if ($v -lt $min) { $v = $min }
    if ($v -gt $max) { $v = $max }
    return $v
}

# Stop scans and paced timers when the window goes away (a nested Flush-UI loop would otherwise
# keep scanning an invisible window until it finished).
try {
    $window.Add_Closed({
        $script:StClosing = $true
        $script:StCancel = $true
        try { if ($script:StBulkRun -and $script:StBulkRun.Tm) { $script:StBulkRun.Tm.Stop() } } catch { }
    })
} catch { }

function Update-HistoryBadge {
    try {
        $tot = & $script:Storage.HistoryTotals $script:HistoryPath
        $sz = & $script:Storage.FormatSize $tot.Bytes
        $badge = Get-Control 'txtStRecovered'
        if ($badge) { $badge.Text = ("Recovered so far: {0} across {1} operation(s)" -f $sz, $tot.Ops) }
    } catch { }
}

function Add-HistoryRecord($op, $count, $bytes, $outcome) {
    try { & $script:Storage.AddHistory $script:HistoryPath $op $count $bytes $outcome | Out-Null; Update-HistoryBadge } catch { }
}

function Select-StFolder([string]$initial) {
    try { Add-Type -AssemblyName System.Windows.Forms -ErrorAction Stop } catch { return $null }
    $d = New-Object System.Windows.Forms.FolderBrowserDialog
    $d.Description = 'Pick a folder'
    $d.ShowNewFolderButton = $false
    if ($initial) { try { $d.SelectedPath = $initial } catch { } }
    if ($d.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) { return $d.SelectedPath }
    return $null
}

function New-StButton([string]$text, [string]$style = 'GhostBtn') {
    $b = New-Object System.Windows.Controls.Button
    $b.Style = $window.Resources[$style]
    $b.Content = $text
    return $b
}

function New-StText([string]$text, [double]$size = 12.5, [string]$fg = '878DAB', [string]$weight = 'Normal') {
    $t = New-Object System.Windows.Controls.TextBlock
    $t.Text = $text; $t.FontSize = $size; $t.Foreground = Br ($fg -replace '^#', ''); $t.FontWeight = $weight
    $t.TextWrapping = 'Wrap'
    return $t
}

function New-StListView($cols) {
    $lv = New-Object System.Windows.Controls.ListView
    $lv.Background = Br '0A0A0C'; $lv.Foreground = Br 'EEF1FC'
    $lv.BorderBrush = Br '1B1B20'; $lv.BorderThickness = '1'
    $lv.FontSize = 12
    $gv = New-Object System.Windows.Controls.GridView
    foreach ($c in $cols) {
        $col = New-Object System.Windows.Controls.GridViewColumn
        $col.Header = [string]$c[0]
        try { $col.Width = [double]$c[2] } catch { $col.Width = 150 }
        $col.DisplayMemberBinding = New-Object System.Windows.Data.Binding ([string]$c[1])
        [void]$gv.Columns.Add($col)
    }
    $lv.View = $gv
    [void][System.Windows.Controls.VirtualizingPanel]::SetIsVirtualizing($lv, $true)
    [System.Windows.Controls.VirtualizingPanel]::SetVirtualizationMode($lv, [System.Windows.Controls.VirtualizationMode]::Recycling)
    return $lv
}

function Get-StDriveList {
    $list = New-Object System.Collections.ArrayList
    try {
        foreach ($d in (Get-PSDrive -PSProvider FileSystem -ErrorAction SilentlyContinue)) {
            if ($d.Free -ne $null -and $d.Name -match '^[A-Za-z]$') { [void]$list.Add($d.Name + ':\') }
        }
    } catch { }
    return $list
}

function Reload-StStartup {
    $lv = $script:LvStartup; $lblCnt = $script:LblStartupCnt
    if (-not $lv) { return }
    $script:StartupItems.Clear()
    $items = @()
    try { $items = @(& $script:Storage.GetStartupItems $script:StStartupBackup) } catch { Write-StLog ('Startup list failed: ' + $_.Exception.Message) }
    $arr = New-Object System.Collections.ArrayList
    foreach ($it in $items) {
        $on = ([bool]$it.Enabled -and -not [bool]$it.WinDisabled)
        $st = if (-not $it.Enabled) { 'Disabled' } elseif ($it.WinDisabled) { 'Off (Windows)' } else { 'Enabled' }
        if ($it.Protected -and $on) { $st = 'Enabled (kept)' }
        $obj = [pscustomobject]@{ StateText = $st; Name = $it.Name; Source = $it.Source; Command = [string]$it.Command; Enabled = $on; Raw = $it }
        [void]$script:StartupItems.Add($obj)
        [void]$arr.Add($obj)
    }
    $lv.ItemsSource = $arr
    $lblCnt.Text = ("{0} startup item(s)" -f $arr.Count)
}

# ================= STARTUP =================
function Get-StBackupRecords($path) {
    $out = @()
    if ($path -and (Test-Path -LiteralPath $path)) {
        try { $bk = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json; foreach ($r in @($bk.items)) { if ($r) { $out += $r } } } catch { }
    }
    return $out
}

$script:StBulkRun = $null
function Start-StartupBulk($list, [bool]$enable) {
    $script:StBulkRun = @{ List = @($list); I = 0; N = 0; Fails = 0; Enable = $enable; Tm = $null }
    Enter-Busy ($(if ($enable) { 'Restoring startup items' } else { 'Disabling startup items' }))
    Write-StLog ("{0} {1} startup item(s) (sequential, UI stays live)..." -f $(if ($enable) { 'Restoring' } else { 'Disabling' }), $list.Count)
    $tm = New-Object System.Windows.Threading.DispatcherTimer
    $tm.Interval = [TimeSpan]::FromMilliseconds(60)
    $script:StBulkRun.Tm = $tm
    $tm.Add_Tick({
        $r = $script:StBulkRun
        if (-not $r) { try { $this.Stop() } catch { }; return }
        if ($r.I -lt $r.List.Count) {
            $it = $r.List[$r.I]; $r.I++
            try {
                $msg = & $script:Storage.SetStartupState $it $r.Enable $script:StStartupBackup
                Write-StLog ('[startup] ' + $msg)
                if ($msg -match 'failed|Could not') { $r.Fails++ } else { $r.N++ }
            } catch { $r.Fails++; Write-StLog ('[startup] FAIL: ' + $_.Exception.Message) }
            return
        }
        try { $r.Tm.Stop() } catch { }
        $script:StBulkRun = $null
        Write-StLog ("Startup pass done: {0} changed, {1} failed." -f $r.N, $r.Fails)
        Add-HistoryRecord ($(if ($r.Enable) { 'Startup items re-enabled (bulk)' } else { 'All startup apps disabled' })) $r.N 0 'completed'
        try { if ($script:MonStartup) { $script:MonStartup.Text = ('Startup sweep done: {0} changed, {1} failed - restorable from Storage.' -f $r.N, $r.Fails) } } catch { }
        try { Reload-StStartup } catch { }
        Exit-Busy
    })
    $tm.Start()
}

function Start-DisableAllStartupFlow {
    if (Test-Busy) { Write-StLog 'Another operation is running - try again in a moment.'; return }
    $stMod = Get-ScriptVar 'Storage'; $stBk = Get-ScriptVar 'StStartupBackup'; $rootDir = Get-ScriptVar 'Root'
    # WinDisabled = already switched off in Task Manager / Settings: nothing to sweep
    $allOn = @(& $stMod.GetStartupItems $stBk | Where-Object { $_.Enabled -and -not $_.WinDisabled })
    $kept = @($allOn | Where-Object { $_.Protected })
    $items = @($allOn | Where-Object { -not $_.Protected })
    try {
        $tf = Join-Path $rootDir 'data\startuptest.flag'
        if (Test-Path $tf) {
            $pfx = (Get-Content $tf -Raw).Trim()
            if ($pfx) { $items = @($items | Where-Object { $_.Name -like ($pfx + '*') }) }
        }
    } catch { }
    if ($items.Count -eq 0) { Write-StLog 'No enabled startup items found - nothing to disable.'; return }
    $show = @($items | Select-Object -First 10 | ForEach-Object { ' - ' + $_.Name + '  [' + $_.Source + ']' })
    $extra = if ($items.Count -gt 10) { [Environment]::NewLine + ('  ... and {0} more' -f ($items.Count - 10)) } else { '' }
    $msg = ('Disable all {0} startup app(s)?' -f $items.Count) + [Environment]::NewLine + [Environment]::NewLine + ($show -join [Environment]::NewLine) + $extra + [Environment]::NewLine + [Environment]::NewLine + $(if ($kept.Count -gt 0) { [Environment]::NewLine + [Environment]::NewLine + ('Kept running ({0}): ' -f $kept.Count) + ((@($kept | Select-Object -First 6 | ForEach-Object { $_.Name })) -join ', ') + ' - ONYX tools, security and input/audio drivers are never swept.' } else { '' }) + [Environment]::NewLine + [Environment]::NewLine + 'Everything is reversible - entries are stashed and RESTORE ALL brings them back.'
    Show-Confirm 'Disable all startup apps' $msg { Start-StartupBulk $items $false }.GetNewClosure()
}

# ================= STORAGE TESTS (headless, fixtures only) =================
function Invoke-StorageTest {
    $ok = $true
    $fix = Join-Path $env:TEMP 'OptimiserFixtures'
    try {
        if (Test-Path -LiteralPath $fix) { Remove-Item -LiteralPath $fix -Recurse -Force -ErrorAction SilentlyContinue }
        New-Item -ItemType Directory -Force -Path $fix | Out-Null
        $a = Join-Path $fix 'a.bin'; $b = Join-Path $fix 'b.bin'; $c = Join-Path $fix 'c.bin'; $big = Join-Path $fix 'big.bin'
        [IO.File]::WriteAllBytes($a, (New-Object byte[] 300000))
        [IO.File]::WriteAllBytes($b, (New-Object byte[] 300000))
        $cb = New-Object byte[] 300000
        for ($i = 0; $i -lt $cb.Length; $i += 997) { $cb[$i] = 7 }
        [IO.File]::WriteAllBytes($c, $cb)
        [IO.File]::WriteAllBytes($big, (New-Object byte[] 3145728))
        $proj = Join-Path $fix 'FakeProj'
        New-Item -ItemType Directory -Force -Path (Join-Path $proj 'node_modules') | Out-Null
        Set-Content -Path (Join-Path $proj 'package.json') -Value '{}' -Encoding ASCII
        [IO.File]::WriteAllBytes((Join-Path $proj 'node_modules\mod.js'), (New-Object byte[] 100000))

        # the scanners come from modules\storage-pro.ps1: tested whenever it loaded
        if ($script:Storage.ScanDuplicates -and $script:Storage.ScanLargeFiles) {
            $dups = @(& $script:Storage.ScanDuplicates $fix 65536 $null $null)
            $dupOk = ($dups.Count -eq 1 -and @($dups[0].Files).Count -eq 2)
            Write-Output ('STORAGE-TEST duplicates: ' + $(if ($dupOk) { 'PASS' } else { 'FAIL' }))
            if (-not $dupOk) { $ok = $false }

            $lf = @(& $script:Storage.ScanLargeFiles @($fix) 2097152 $null $null)
            $lfOk = (@($lf | Where-Object { $_.Path -eq $big }).Count -eq 1)
            Write-Output ('STORAGE-TEST large-files: ' + $(if ($lfOk) { 'PASS' } else { 'FAIL' }))
            if (-not $lfOk) { $ok = $false }
        } else {
            Write-Output 'STORAGE-TEST duplicates: SKIP (modules\storage-pro.ps1 not loaded)'
            Write-Output 'STORAGE-TEST large-files: SKIP (modules\storage-pro.ps1 not loaded)'
        }

        $m = & $script:Storage.MeasurePath $proj
        $anOk = ([int64]$m -ge 100000)
        Write-Output ('STORAGE-TEST analyzer-measure: ' + $(if ($anOk) { 'PASS' } else { 'FAIL' }))
        if (-not $anOk) { $ok = $false }

        $hpath = Join-Path $fix 'hist.jsonl'
        & $script:Storage.AddHistory $hpath 'test-op' 1 12345 'ok' | Out-Null
        $tot = & $script:Storage.HistoryTotals $hpath
        $hOk = ([int64]$tot.Ops -ge 1 -and [int64]$tot.Bytes -ge 12345)
        Write-Output ('STORAGE-TEST history: ' + $(if ($hOk) { 'PASS' } else { 'FAIL' }))
        if (-not $hOk) { $ok = $false }

        $sv = & $script:Storage.FormatSize 1048576
        $fmtOk = ("$sv" -match 'MB')
        Write-Output ('STORAGE-TEST format-size: ' + $(if ($fmtOk) { 'PASS' } else { 'FAIL' }))
        if (-not $fmtOk) { $ok = $false }
    } catch {
        Write-Output ('STORAGE-TEST ERROR: ' + $_.Exception.Message)
        $ok = $false
    } finally {
        try { if (Test-Path -LiteralPath $fix) { Remove-Item -LiteralPath $fix -Recurse -Force -ErrorAction SilentlyContinue } } catch { }
    }
    Write-Output ('STORAGE-TEST: ' + $(if ($ok) { 'PASS' } else { 'FAIL' }))
    $script:StTestOk = $ok
}

# Storage hub UI (tabs, Deep Cleanup / Privacy / Maintenance views, large files, duplicates, analyzer,
# projects, startup items, history). Its functions are declared function script:<name>.
$onyxModPath = Test-OnyxModule 'storage-hub'
if ($onyxModPath) { . $onyxModPath }
