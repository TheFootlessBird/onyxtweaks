# ONYX module: storage-hub (Storage hub UI - tabs, Deep Cleanup/Privacy/Maintenance views, large files,
# duplicates, space analyzer, projects, startup items, history). Dot-sourced by modules\storage-ui.ps1;
# every function is defined in script scope.
# ---- views over the shared junk engine (Privacy / Maintenance subsets) ----
function script:Show-JunkSubset($panel, $items, $collapseDict, [string]$viewName) {
    $panel.Children.Clear()
    foreach ($grp in @($items | Group-Object Group)) {
        $gItems = @($grp.Group)
        $gSel = @($gItems | Where-Object { $_.Checked }).Count
        $gBytes = 0; foreach ($jj in $gItems) { $gBytes += $jj.Bytes }
        $collapsed = [bool]$collapseDict[$grp.Name]
        $h = New-Object System.Windows.Controls.Border
        $h.Background = Br '0C0C10'; $h.CornerRadius = '8'; $h.Padding = '10,8'; $h.Margin = '0,12,0,6'
        $hg = New-Object System.Windows.Controls.Grid
        $hc0 = New-Object System.Windows.Controls.ColumnDefinition; $hc0.Width = 'Auto'
        $hc1 = New-Object System.Windows.Controls.ColumnDefinition; $hc1.Width = '*'
        $hc2 = New-Object System.Windows.Controls.ColumnDefinition; $hc2.Width = 'Auto'
        $hg.ColumnDefinitions.Add($hc0); $hg.ColumnDefinitions.Add($hc1); $hg.ColumnDefinitions.Add($hc2)
        $gcb = New-Object System.Windows.Controls.CheckBox
        $gcb.IsChecked = ($gSel -eq $gItems.Count -and $gItems.Count -gt 0)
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
        $hg.Children.Add($gcb) | Out-Null
        $chev = if ($collapsed) { '  >  ' } else { '  v  ' }
        $ht = New-Object System.Windows.Controls.TextBlock
        $ht.Text = ($chev + $grp.Name.ToUpper() + '  ')
        $ht.FontSize = 12; $ht.FontWeight = 'Bold'; $ht.Foreground = Br 'DBE3FB'
        $ht.VerticalAlignment = 'Center'; $ht.Margin = '8,0,0,0'; $ht.Cursor = 'Hand'
        $ht.Tag = $grp.Name
        $ht.ToolTip = 'click to collapse / expand'
        $ht.Add_MouseLeftButtonUp({
            $gn2 = $this.Tag
            $collapseDict[$gn2] = -not [bool]$collapseDict[$gn2]
            Show-StorageView $viewName
        }.GetNewClosure())
        [System.Windows.Controls.Grid]::SetColumn($ht, 1)
        $hg.Children.Add($ht) | Out-Null
        $gsum = New-Object System.Windows.Controls.TextBlock
        $gsum.Text = ("{0}/{1} selected - {2:N1} MB" -f $gSel, $gItems.Count, ($gBytes / 1MB))
        $gsum.FontSize = 11; $gsum.Foreground = Br '878DAB'; $gsum.VerticalAlignment = 'Center'
        [System.Windows.Controls.Grid]::SetColumn($gsum, 2)
        $hg.Children.Add($gsum) | Out-Null
        $h.Child = $hg
        $panel.Children.Add($h) | Out-Null
        if (-not $collapsed) {
            foreach ($j in $gItems) { $panel.Children.Add((Build-JunkRow $j)) | Out-Null }
        }
    }
}

function script:Show-StorageView([string]$view) {
    if ($view -eq 'Deep') { Show-Junk; return }
    if ($view -eq 'Privacy') {
        $items = @($script:Junk | Where-Object { $_.Group -eq 'Privacy Traces' })
        Show-JunkSubset $script:pnlJunkPriv $items $script:PrivCollapsed 'Privacy'
        return
    }
    if ($view -eq 'Maint') {
        $items = @($script:Junk | Where-Object { $_.Group -eq 'System Maintenance' })
        Show-JunkSubset $script:pnlJunkMaint $items $script:MaintCollapsed 'Maint'
        return
    }
}

$script:StJunkRunning = $false
function script:Invoke-JunkCleanSelected($items, [string]$opName, [string]$viewName) {
    $sel = @($items | Where-Object { $_.Checked })
    if ($sel.Count -eq 0) { Write-StLog 'Nothing selected.'; return }
    if ($script:StJunkRunning) { Write-StLog 'Already running - wait for the current pass to finish.'; return }
    try { if (Test-Busy) { Write-StLog 'Another operation is running - try again in a moment.'; return } } catch { }
    $script:StJunkRunning = $true
    try { Enter-Busy $opName } catch { }
    try {
        $freedBytes = [int64]0; $okCount = 0
        foreach ($j in $sel) {
            if ($script:StClosing) { break }
            Write-StLog ("Running: $($j.Name)")
            try {
                & $j.Measure $j
                try { $freedBytes += [int64]$j.Bytes } catch { }
                $res = @(& $j.Clean $j 2>&1)
                foreach ($r in $res) { $rs = "$r".Trim(); if ($rs -and $rs -notmatch '^\d+$') { Write-StLog ("    " + $rs) } }
                Write-StLog ("[OK] {0}" -f $j.Name)
                $okCount++
            } catch { Write-StLog ("[FAIL] {0}: {1}" -f $j.Name, $_.Exception.Message) }
            try { Flush-UI } catch { }
        }
        Write-StLog 'Done. Rescanning...'
        foreach ($j in $sel) { try { & $j.Measure $j } catch { } }
        Add-HistoryRecord $opName $okCount $freedBytes 'completed'
        Show-StorageView $viewName
        Show-Junk
    } finally {
        $script:StJunkRunning = $false
        try { Exit-Busy } catch { }
    }
}

function script:Build-StoragePrivacy {
    $host1 = Get-Control 'stPanelPrivacy'
    $host1.Children.Clear()
    $grid = New-Object System.Windows.Controls.Grid
    $r1 = New-Object System.Windows.Controls.RowDefinition; $r1.Height = 'Auto'
    $r2 = New-Object System.Windows.Controls.RowDefinition; $r2.Height = '*'
    $grid.RowDefinitions.Add($r1); $grid.RowDefinitions.Add($r2)
    $top = New-Object System.Windows.Controls.StackPanel
    $top.Children.Add((New-StText 'Privacy cleanup: browsing history, cookies, recent items, clipboard history and activity records. Sensitive items warn before use - nothing is removed until you press CLEAN.')) | Out-Null
    $btnRow = New-Object System.Windows.Controls.WrapPanel
    $btnRow.Orientation = 'Horizontal'; $btnRow.Margin = '0,10,0,0'
    $bScan = New-StButton 'Scan sizes'
    $bSafe = New-StButton 'Select safe items'; $bSafe.Margin = '8,0,0,0'
    $bNone = New-StButton 'Clear selection'; $bNone.Margin = '8,0,0,0'
    $bClean = New-StButton 'CLEAN SELECTED' 'AccentBtn'; $bClean.Margin = '10,0,0,0'
    $btnRow.Children.Add($bScan) | Out-Null
    $btnRow.Children.Add($bSafe) | Out-Null
    $btnRow.Children.Add($bNone) | Out-Null
    $btnRow.Children.Add($bClean) | Out-Null
    $top.Children.Add($btnRow) | Out-Null
    [System.Windows.Controls.Grid]::SetRow($top, 0)
    $grid.Children.Add($top) | Out-Null
    $scv = New-Object System.Windows.Controls.ScrollViewer
    $scv.VerticalScrollBarVisibility = 'Auto'; $scv.Margin = '0,10,0,0'
    $script:pnlJunkPriv = New-Object System.Windows.Controls.StackPanel
    $scv.Content = $script:pnlJunkPriv
    [System.Windows.Controls.Grid]::SetRow($scv, 1)
    $grid.Children.Add($scv) | Out-Null
    $host1.Children.Add($grid) | Out-Null
    $bScan.Add_Click({
        if (-not $bScan.IsEnabled) { return }
        $bScan.IsEnabled = $false
        try {
            Write-StLog 'Scanning privacy targets...'
            $items = @((Get-ScriptVar 'Junk') | Where-Object { $_.Group -eq 'Privacy Traces' })
            $i = 0
            foreach ($j in $items) { $i++; try { & $j.Measure $j } catch { }; if ($i % 3 -eq 0) { Flush-UI } }
            Show-StorageView 'Privacy'
            Write-StLog 'Scan complete.'
        } finally { $bScan.IsEnabled = $true }
    }.GetNewClosure())
    $bSafe.Add_Click({
        $script:JunkSync = $true
        $items = @($script:Junk | Where-Object { $_.Group -eq 'Privacy Traces' })
        foreach ($j in $items) { if ($j.Risk -eq 'Safe') { $j.Checked = $true; if ($j.RowCb) { $j.RowCb.IsChecked = $true } } }
        $script:JunkSync = $false
        Update-JunkSummary
    })
    $bNone.Add_Click({
        $script:JunkSync = $true
        $items = @($script:Junk | Where-Object { $_.Group -eq 'Privacy Traces' })
        foreach ($j in $items) { $j.Checked = $false; if ($j.RowCb) { $j.RowCb.IsChecked = $false } }
        $script:JunkSync = $false
        Update-JunkSummary
    })
    $bClean.Add_Click({
        $items = @($script:Junk | Where-Object { $_.Group -eq 'Privacy Traces' })
        Invoke-JunkCleanSelected $items 'Privacy cleanup' 'Privacy'
    })
    Show-StorageView 'Privacy'
}

function script:Build-StorageMaint {
    $host1 = Get-Control 'stPanelMaint'
    $host1.Children.Clear()
    $grid = New-Object System.Windows.Controls.Grid
    $r1 = New-Object System.Windows.Controls.RowDefinition; $r1.Height = 'Auto'
    $r2 = New-Object System.Windows.Controls.RowDefinition; $r2.Height = '*'
    $grid.RowDefinitions.Add($r1); $grid.RowDefinitions.Add($r2)
    $top = New-Object System.Windows.Controls.StackPanel
    $top.Children.Add((New-StText 'System maintenance: one-click repairs for common problems (search, icons, audio, printing, update components, system files). Actions run immediately when you press RUN SELECTED.')) | Out-Null
    $btnRow = New-Object System.Windows.Controls.WrapPanel
    $btnRow.Orientation = 'Horizontal'; $btnRow.Margin = '0,10,0,0'
    $bRun = New-StButton 'Run selected' 'AccentBtn'
    $bSafe = New-StButton 'Select safe actions'; $bSafe.Margin = '8,0,0,0'
    $bNone = New-StButton 'Clear selection'; $bNone.Margin = '8,0,0,0'
    $btnRow.Children.Add($bRun) | Out-Null
    $btnRow.Children.Add($bSafe) | Out-Null
    $btnRow.Children.Add($bNone) | Out-Null
    $top.Children.Add($btnRow) | Out-Null
    [System.Windows.Controls.Grid]::SetRow($top, 0)
    $grid.Children.Add($top) | Out-Null
    $scv = New-Object System.Windows.Controls.ScrollViewer
    $scv.VerticalScrollBarVisibility = 'Auto'; $scv.Margin = '0,10,0,0'
    $script:pnlJunkMaint = New-Object System.Windows.Controls.StackPanel
    $scv.Content = $script:pnlJunkMaint
    [System.Windows.Controls.Grid]::SetRow($scv, 1)
    $grid.Children.Add($scv) | Out-Null
    $host1.Children.Add($grid) | Out-Null
    $bRun.Add_Click({
        $items = @($script:Junk | Where-Object { $_.Group -eq 'System Maintenance' })
        Invoke-JunkCleanSelected $items 'System maintenance' 'Maint'
    })
    $bSafe.Add_Click({
        $script:JunkSync = $true
        $items = @($script:Junk | Where-Object { $_.Group -eq 'System Maintenance' })
        foreach ($j in $items) { if ($j.Risk -eq 'Safe') { $j.Checked = $true; if ($j.RowCb) { $j.RowCb.IsChecked = $true } } }
        $script:JunkSync = $false
        Update-JunkSummary
    })
    $bNone.Add_Click({
        $script:JunkSync = $true
        $items = @($script:Junk | Where-Object { $_.Group -eq 'System Maintenance' })
        foreach ($j in $items) { $j.Checked = $false; if ($j.RowCb) { $j.RowCb.IsChecked = $false } }
        $script:JunkSync = $false
        Update-JunkSummary
    })
    Show-StorageView 'Maint'
}

# ---- tab strip ----
$script:StTabBtns = @{}
$script:StTabs = @(
    @{ Key = 'Deep';      Label = 'Deep Cleanup';  Build = $null }
    @{ Key = 'Privacy';   Label = 'Privacy';       Build = { Build-StoragePrivacy } }
    @{ Key = 'Large';     Label = 'Large Files';   Build = { Build-StorageLargeFiles } }
    @{ Key = 'Dup';       Label = 'Duplicates';    Build = { Build-StorageDuplicates } }
    @{ Key = 'Analyzer';  Label = 'Space Analyzer';Build = { Build-StorageAnalyzer } }
    @{ Key = 'Projects';  Label = 'Projects';      Build = { Build-StorageProjects } }
    @{ Key = 'Startup';   Label = 'Startup Items'; Build = { Build-StorageStartup } }
    @{ Key = 'Maint';     Label = 'Maintenance';   Build = { Build-StorageMaint } }
    @{ Key = 'History';   Label = 'History';       Build = { Build-StorageHistory } }
)
foreach ($t in $script:StTabs) { if (-not $t.ContainsKey('Built')) { $t.Built = $false } }

function script:Show-StorageTab([string]$key) {
    $script:StActiveTab = $key
    foreach ($t in $script:StTabs) {
        $p = Get-Control ('stPanel' + $t.Key)
        if ($p) { $p.Visibility = if ($t.Key -eq $key) { 'Visible' } else { 'Collapsed' } }
        $b = $script:StTabBtns[$t.Key]
        if ($b) {
            if ($t.Key -eq $key) { $b.Background = Br '1A1726'; $b.Foreground = Br 'B9A8FF' }
            else { $b.Background = Br '232328'; $b.Foreground = Br '878DAB' }
        }
    }
    $t2 = $script:StTabs | Where-Object { $_.Key -eq $key } | Select-Object -First 1
    if ($t2 -and -not $t2.Built -and $t2.Build) {
        & $t2.Build
        $t2.Built = $true
    }
    Update-HistoryBadge
}

function script:Initialize-StorageHub {
    $script:StTabBtns = @{}
    $pnl = Get-Control 'pnlStorageTabs'
    if (-not $pnl) { return }
    $pnl.Children.Clear()
    foreach ($t in $script:StTabs) {
        $b = New-StButton $t.Label
        $b.Margin = '0,0,8,0'
        $b.Tag = $t.Key
        $b.Add_Click({ Show-StorageTab $this.Tag })
        $pnl.Children.Add($b) | Out-Null
        $script:StTabBtns[$t.Key] = $b
    }
    foreach ($t2 in $script:StTabs) { if ($t2.Build -and -not $t2.Built) { & $t2.Build; $t2.Built = $true } }
    Show-StorageTab 'Deep'
    Update-HistoryBadge
}

# STORAGE HUB UI (part B) - Large Files, Duplicates, Analyzer, Projects, Startup, History, tests.

function script:Select-StSaveFile([string]$filter, [string]$name) {
    try { Add-Type -AssemblyName System.Windows.Forms -ErrorAction Stop } catch { return $null }
    $d = New-Object System.Windows.Forms.SaveFileDialog
    $d.Filter = $filter
    $d.FileName = $name
    if ($d.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) { return $d.FileName }
    return $null
}

function script:Open-StExplorerSelect([string]$path) {
    try { Start-Process explorer.exe -ArgumentList ('/select,"' + $path + '"') } catch { Write-StLog ('Open failed: ' + $_.Exception.Message) }
}

function script:Open-StExplorerFolder([string]$path) {
    try { Start-Process explorer.exe -ArgumentList ('"' + $path + '"') } catch { Write-StLog ('Open failed: ' + $_.Exception.Message) }
}

function script:Rebuild-DupView {
    $lv = $script:LvDup; $lblSum = $script:LblDupSum
    if (-not $lv) { return }
    $lv.ItemsSource = $null
    $lv.ItemsSource = $script:DupRows
    $lv.SelectedItems.Clear()
    $total = [int64]0
    foreach ($r in @($script:DupRows | Where-Object { $_.CanDelete })) { [void]$lv.SelectedItems.Add($r); $total += [int64]$r.SizeBytes }
    $lblSum.Text = ("{0} cop(ies) in list - {1} reclaimable if all selected copies are removed" -f $script:DupRows.Count, (& $script:Storage.FormatSize $total))
}

# Duplicate rows that may never be deleted: OS / program / app-data locations, VCS and package
# folders, system files. The scanner already skips these when it walks a drive; this catches a
# custom root picked inside one of them.
function script:Test-StDupLocked([string]$path) {
    if (-not $path) { return $true }
    $low = $path.ToLowerInvariant()
    if ($low -match '\\(appdata|node_modules|\.git|\.svn|\.hg|windowsapps|winsxs|\$recycle\.bin|system volume information)\\') { return $true }
    foreach ($v in @($env:SystemRoot, $env:ProgramFiles, ${env:ProgramFiles(x86)}, $env:ProgramW6432, $env:ProgramData)) {
        if ($v -and $v.Length -gt 3 -and $low.StartsWith($v.TrimEnd('\').ToLowerInvariant() + '\')) { return $true }
    }
    try { if ([bool](& $script:Storage.ProtectReason $path)) { return $true } } catch { return $true }
    try { if (([int](Get-Item -LiteralPath $path -Force -ErrorAction Stop).Attributes -band 4) -ne 0) { return $true } } catch { }
    return $false
}

# Paths that are safe to remove from the current duplicate selection: never a locked row, and
# never every copy of a group (keep-one is enforced here for BOTH recycle and permanent delete).
function script:Get-StDupDeletable($sel) {
    $selSet = @{}
    foreach ($s in @($sel)) { if ($s -and $s.Path) { $selSet[[string]$s.Path] = $true } }
    $byGroup = @{}
    foreach ($r in @(Get-ScriptVar 'DupRows')) {
        if (-not $byGroup.ContainsKey($r.GroupId)) { $byGroup[$r.GroupId] = New-Object System.Collections.ArrayList }
        [void]$byGroup[$r.GroupId].Add($r)
    }
    $out = New-Object System.Collections.ArrayList
    $kept = 0; $locked = 0; $bytes = [int64]0
    foreach ($gid in @($byGroup.Keys)) {
        $rows = @($byGroup[$gid])
        $cand = @($rows | Where-Object { $selSet.ContainsKey([string]$_.Path) })
        $lk = @($cand | Where-Object { -not $_.CanDelete -and $_.KeepText -eq 'LOCKED' }).Count
        $locked += $lk
        $cand = @($cand | Where-Object { $_.KeepText -ne 'LOCKED' })
        if ($cand.Count -eq 0) { continue }
        $survivors = @($rows | Where-Object { -not $selSet.ContainsKey([string]$_.Path) -or $_.KeepText -eq 'LOCKED' })
        if ($survivors.Count -eq 0) {
            $keepRow = @($rows | Where-Object { $_.KeepText -eq 'KEEP' } | Select-Object -First 1)
            if ($keepRow.Count -eq 0) { $keepRow = @($rows[0]) }
            $cand = @($cand | Where-Object { $_.Path -ne $keepRow[0].Path })
            $kept++
        }
        foreach ($c in $cand) { [void]$out.Add([string]$c.Path); $bytes += [int64]$c.SizeBytes }
    }
    return [pscustomobject]@{ Paths = @($out); Kept = $kept; Locked = $locked; Bytes = $bytes }
}

function script:Reload-StHistory {
    $lv = $script:LvHistory; $lblTot = $script:LblHistTot
    if (-not $lv) { return }
    $recs = @(& $script:Storage.ReadHistory $script:HistoryPath 300)
    $arr = New-Object System.Collections.ArrayList
    for ($i = $recs.Count - 1; $i -ge 0; $i--) {
        $r = $recs[$i]
        [void]$arr.Add([pscustomobject]@{
            Time = [string]$r.Time; Op = [string]$r.Op
            CountText = [string]$r.Count
            SizeText = (& $script:Storage.FormatSize ([int64]$r.Bytes))
            Outcome = [string]$r.Outcome
        })
    }
    $lv.ItemsSource = $arr
    $tot = & $script:Storage.HistoryTotals $script:HistoryPath
    $lblTot.Text = ("Total recovered: {0} across {1} operation(s)" -f (& $script:Storage.FormatSize $tot.Bytes), $tot.Ops)
}

# ================= LARGE FILES =================
function script:Build-StorageLargeFiles {
    $host1 = Get-Control 'stPanelLarge'; $host1.Children.Clear()
    $grid = New-Object System.Windows.Controls.Grid
    $r1 = New-Object System.Windows.Controls.RowDefinition; $r1.Height = 'Auto'
    $r2 = New-Object System.Windows.Controls.RowDefinition; $r2.Height = '*'
    $r3 = New-Object System.Windows.Controls.RowDefinition; $r3.Height = 'Auto'
    $grid.RowDefinitions.Add($r1); $grid.RowDefinitions.Add($r2); $grid.RowDefinitions.Add($r3)
    $top = New-Object System.Windows.Controls.StackPanel
    $top.Children.Add((New-StText 'Find the biggest files fast (old installers, videos, archives). Pick a drive or folder, scan, then recycle or delete what you do not need. Nothing is removed automatically.')) | Out-Null
    $ctrl = New-Object System.Windows.Controls.WrapPanel
    $ctrl.Orientation = 'Horizontal'; $ctrl.Margin = '0,10,0,0'
    $cmb = New-Object System.Windows.Controls.ComboBox
    $cmb.Width = 170; $cmb.Height = 30; $cmb.FontSize = 12.5; $cmb.VerticalContentAlignment = 'Center'
    $drives = @(Get-StDriveList) + @('Custom folder...')
    foreach ($d in $drives) { [void]$cmb.Items.Add($d) }
    if ($cmb.Items.Count -gt 0) { $cmb.SelectedIndex = 0 }
    $ctrl.Children.Add($cmb) | Out-Null
    $lblMin = New-StText 'Min MB:' 12.5 '#878DAB'; $lblMin.Margin = '12,0,6,0'; $lblMin.VerticalAlignment = 'Center'
    $ctrl.Children.Add($lblMin) | Out-Null
    $txtMin = New-Object System.Windows.Controls.TextBox
    $txtMin.Width = 70; $txtMin.Height = 30; $txtMin.Text = '100'; $txtMin.FontSize = 12.5
    $txtMin.VerticalContentAlignment = 'Center'; $txtMin.Background = Br '0C0C10'; $txtMin.Foreground = Br 'EEF1FC'
    $txtMin.BorderBrush = Br '1B1B20'
    $ctrl.Children.Add($txtMin) | Out-Null
    $bScan = New-StButton 'SCAN' 'AccentBtn'; $bScan.Margin = '12,0,0,0'
    $bCancel = New-StButton 'Cancel'; $bCancel.Margin = '8,0,0,0'; $bCancel.IsEnabled = $false
    $ctrl.Children.Add($bScan) | Out-Null
    $ctrl.Children.Add($bCancel) | Out-Null
    $lblProg = New-StText '' 11.5 '#878DAB'; $lblProg.Margin = '14,0,0,0'; $lblProg.VerticalAlignment = 'Center'
    $ctrl.Children.Add($lblProg) | Out-Null
    $top.Children.Add($ctrl) | Out-Null
    [System.Windows.Controls.Grid]::SetRow($top, 0)
    $grid.Children.Add($top) | Out-Null
    $lv = New-StListView @( @('Size', 'SizeText', 90), @('Modified', 'ModifiedText', 130), @('Name', 'Name', 260), @('Folder', 'FolderText', 430) )
    $lv.Margin = '0,10,0,0'
    $lv.SelectionMode = 'Extended'
    [System.Windows.Controls.Grid]::SetRow($lv, 1)
    $grid.Children.Add($lv) | Out-Null
    $bottom = New-Object System.Windows.Controls.WrapPanel
    $bottom.Orientation = 'Horizontal'; $bottom.Margin = '0,10,0,0'
    $bOpen = New-StButton 'Open location'
    $bRecycle = New-StButton 'Recycle selected'; $bRecycle.Margin = '8,0,0,0'
    $bDelete = New-StButton 'Delete permanently'; $bDelete.Margin = '8,0,0,0'
    $bCopy = New-StButton 'Copy list'; $bCopy.Margin = '8,0,0,0'
    $lblSum = New-StText '' 12 '#DBE3FB'; $lblSum.Margin = '14,0,0,0'; $lblSum.VerticalAlignment = 'Center'
    $bottom.Children.Add($bOpen) | Out-Null
    $bottom.Children.Add($bRecycle) | Out-Null
    $bottom.Children.Add($bDelete) | Out-Null
    $bottom.Children.Add($bCopy) | Out-Null
    $bottom.Children.Add($lblSum) | Out-Null
    [System.Windows.Controls.Grid]::SetRow($bottom, 2)
    $grid.Children.Add($bottom) | Out-Null
    $host1.Children.Add($grid) | Out-Null

    $cmb.Add_SelectionChanged({
        try {
            if ($cmb.SelectedItem -eq 'Custom folder...') {
                $p = Select-StFolder ''
                if ($p) {
                    if (-not $cmb.Items.Contains($p)) { [void]$cmb.Items.Insert(0, $p) }
                    $cmb.SelectedItem = $p
                }
            }
        } catch { }
    }.GetNewClosure())
    $bCancel.Add_Click({ Set-StCancel $true; $lblProg.Text = 'Cancelling...' }.GetNewClosure())
    $bScan.Add_Click({
        $root = [string]$cmb.SelectedItem
        if (-not $root -or $root -eq 'Custom folder...') { Write-StLog 'Pick a drive or folder first.'; return }
        if (-not (Test-Path -LiteralPath $root)) { Write-StLog ('Not reachable right now: ' + $root + ' (drive locked, removed or offline).'); return }
        $minMb = ConvertTo-StNumber $txtMin.Text 100 0.01 10000000
        $txtMin.Text = [string]$minMb
        $minBytes = [int64]($minMb * 1MB)
        if (-not (Enter-StScan 'a large-file scan')) { return }
        $bScan.IsEnabled = $false; $bCancel.IsEnabled = $true
        try {
            Write-StLog ("Scanning for files >= {0} MB under {1} ..." -f $minMb, $root)
            $progCb = { param($m) $lblProg.Text = $m; Flush-UI }.GetNewClosure()
            $cancelCb = { return (Get-StCancel) }
            $stMod = Get-ScriptVar 'Storage'
            $rows = @(& $stMod.ScanLargeFiles @($root) $minBytes $progCb $cancelCb)
            $wasCancelled = Get-StCancel
            $arr = New-Object System.Collections.ArrayList
            $totalBytes = [int64]0
            foreach ($r in ($rows | Sort-Object Length -Descending)) {
                [void]$arr.Add([pscustomobject]@{
                    SizeText = (& $stMod.FormatSize $r.Length)
                    SizeBytes = [int64]$r.Length
                    ModifiedText = $(try { $r.LastWrite.ToString('yyyy-MM-dd HH:mm') } catch { '' })
                    Name = [IO.Path]::GetFileName($r.Path)
                    FolderText = [IO.Path]::GetDirectoryName($r.Path)
                    Path = $r.Path
                })
                $totalBytes += [int64]$r.Length
            }
            $lv.ItemsSource = $arr
            $lblSum.Text = ("{0} file(s), {1} total" -f $arr.Count, (& $stMod.FormatSize $totalBytes))
            Write-StLog ("Large-file scan {0}: {1} file(s), {2}." -f $(if ($wasCancelled) { 'cancelled (partial list)' } else { 'done' }), $arr.Count, (& $stMod.FormatSize $totalBytes))
        } catch {
            Write-StLog ('Large-file scan failed: ' + $_.Exception.Message)
        } finally {
            $bScan.IsEnabled = $true; $bCancel.IsEnabled = $false
            Exit-StScan
        }
    }.GetNewClosure())
    $bOpen.Add_Click({
        $sel = @($lv.SelectedItems)
        if ($sel.Count -eq 0) { Write-StLog 'Select a file first.'; return }
        Open-StExplorerSelect $sel[0].Path
    }.GetNewClosure())
    $bCopy.Add_Click({
        $lines = @()
        foreach ($it in @($lv.Items)) { $lines += ("{0}`t{1}" -f $it.SizeText, $it.Path) }
        try { Set-Clipboard -Value ($lines -join "`r`n"); Write-StLog ("Copied {0} line(s) to the clipboard." -f $lines.Count) } catch { Write-StLog ('Copy failed: ' + $_.Exception.Message) }
    }.GetNewClosure())
    $bRecycle.Add_Click({
        $sel = @($lv.SelectedItems)
        if ($sel.Count -eq 0) { Write-StLog 'Select files first.'; return }
        $bytes = [int64]0; foreach ($s in $sel) { $bytes += [int64]$s.SizeBytes }
        $stMod = Get-ScriptVar 'Storage'
        $msg = ("Send {0} file(s) ({1}) to the Recycle Bin?" -f $sel.Count, (& $stMod.FormatSize $bytes))
                Set-ScriptVar 'StActPaths' @($sel | ForEach-Object { $_.Path })
        Set-ScriptVar 'StActLv' $lv
        Set-ScriptVar 'StActLbl' $lblSum
        Show-Confirm 'Large Files - Recycle' $msg { Invoke-StLfRecycle }
    }.GetNewClosure())
    $bDelete.Add_Click({
        $sel = @($lv.SelectedItems)
        if ($sel.Count -eq 0) { Write-StLog 'Select files first.'; return }
        $bytes = [int64]0; foreach ($s in $sel) { $bytes += [int64]$s.SizeBytes }
        $stMod = Get-ScriptVar 'Storage'
        $msg = ("PERMANENTLY delete {0} file(s) ({1})? This bypasses the Recycle Bin." -f $sel.Count, (& $stMod.FormatSize $bytes))
                Set-ScriptVar 'StActPaths' @($sel | ForEach-Object { $_.Path })
        Set-ScriptVar 'StActLv' $lv
        Set-ScriptVar 'StActLbl' $lblSum
        Show-Confirm 'Large Files - Delete' $msg { Invoke-StLfDelete }
    }.GetNewClosure())
}

# ================= DUPLICATES =================
function script:Build-StorageDuplicates {
    $host1 = Get-Control 'stPanelDup'; $host1.Children.Clear()
    $grid = New-Object System.Windows.Controls.Grid
    $r1 = New-Object System.Windows.Controls.RowDefinition; $r1.Height = 'Auto'
    $r2 = New-Object System.Windows.Controls.RowDefinition; $r2.Height = '*'
    $r3 = New-Object System.Windows.Controls.RowDefinition; $r3.Height = 'Auto'
    $grid.RowDefinitions.Add($r1); $grid.RowDefinitions.Add($r2); $grid.RowDefinitions.Add($r3)
    $top = New-Object System.Windows.Controls.StackPanel
    $top.Children.Add((New-StText 'Find exact duplicate files (same content, verified by hash - not just the same name). At least one copy of every group is always kept; the other copies are pre-selected for you to review.')) | Out-Null
    $ctrl = New-Object System.Windows.Controls.WrapPanel
    $ctrl.Orientation = 'Horizontal'; $ctrl.Margin = '0,10,0,0'
    $cmb = New-Object System.Windows.Controls.ComboBox
    $cmb.Width = 170; $cmb.Height = 30; $cmb.FontSize = 12.5; $cmb.VerticalContentAlignment = 'Center'
    foreach ($d in (@(Get-StDriveList) + @('Custom folder...'))) { [void]$cmb.Items.Add($d) }
    if ($cmb.Items.Count -gt 0) { $cmb.SelectedIndex = 0 }
    $ctrl.Children.Add($cmb) | Out-Null
    $lblMin = New-StText 'Min MB:' 12.5 '#878DAB'; $lblMin.Margin = '12,0,6,0'; $lblMin.VerticalAlignment = 'Center'
    $ctrl.Children.Add($lblMin) | Out-Null
    $txtMin = New-Object System.Windows.Controls.TextBox
    $txtMin.Width = 70; $txtMin.Height = 30; $txtMin.Text = '1'; $txtMin.FontSize = 12.5
    $txtMin.VerticalContentAlignment = 'Center'; $txtMin.Background = Br '0C0C10'; $txtMin.Foreground = Br 'EEF1FC'
    $txtMin.BorderBrush = Br '1B1B20'
    $ctrl.Children.Add($txtMin) | Out-Null
    $bScan = New-StButton 'SCAN' 'AccentBtn'; $bScan.Margin = '12,0,0,0'
    $bCancel = New-StButton 'Cancel'; $bCancel.Margin = '8,0,0,0'; $bCancel.IsEnabled = $false
    $ctrl.Children.Add($bScan) | Out-Null
    $ctrl.Children.Add($bCancel) | Out-Null
    $lblProg = New-StText '' 11.5 '#878DAB'; $lblProg.Margin = '14,0,0,0'; $lblProg.VerticalAlignment = 'Center'
    $ctrl.Children.Add($lblProg) | Out-Null
    $top.Children.Add($ctrl) | Out-Null
    [System.Windows.Controls.Grid]::SetRow($top, 0)
    $grid.Children.Add($top) | Out-Null
    $lv = New-StListView @( @('Group', 'GroupText', 70), @('Keep', 'KeepText', 70), @('Size', 'SizeText', 90), @('File', 'Name', 260), @('Folder', 'FolderText', 430) )
    $lv.Margin = '0,10,0,0'
    $lv.SelectionMode = 'Extended'
    [System.Windows.Controls.Grid]::SetRow($lv, 1)
    $grid.Children.Add($lv) | Out-Null
    $bottom = New-Object System.Windows.Controls.WrapPanel
    $bottom.Orientation = 'Horizontal'; $bottom.Margin = '0,10,0,0'
    $bRecycle = New-StButton 'Recycle selected'
    $bDelete = New-StButton 'Delete selected permanently'; $bDelete.Margin = '8,0,0,0'
    $bNone = New-StButton 'Clear selection'; $bNone.Margin = '8,0,0,0'
    $lblSum = New-StText '' 12 '#DBE3FB'; $lblSum.Margin = '14,0,0,0'; $lblSum.VerticalAlignment = 'Center'
    $bottom.Children.Add($bRecycle) | Out-Null
    $bottom.Children.Add($bDelete) | Out-Null
    $bottom.Children.Add($bNone) | Out-Null
    $bottom.Children.Add($lblSum) | Out-Null
    [System.Windows.Controls.Grid]::SetRow($bottom, 2)
    $grid.Children.Add($bottom) | Out-Null
    $host1.Children.Add($grid) | Out-Null

    $cmb.Add_SelectionChanged({
        try {
            if ($cmb.SelectedItem -eq 'Custom folder...') {
                $p = Select-StFolder ''
                if ($p) {
                    if (-not $cmb.Items.Contains($p)) { [void]$cmb.Items.Insert(0, $p) }
                    $cmb.SelectedItem = $p
                }
            }
        } catch { }
    }.GetNewClosure())
    $bCancel.Add_Click({ Set-StCancel $true; $lblProg.Text = 'Cancelling...' }.GetNewClosure())

    $script:DupRows = New-Object System.Collections.ArrayList
    $script:LvDup = $lv
    $script:LblDupSum = $lblSum
    Rebuild-DupView
    $bScan.Add_Click({
        $root = [string]$cmb.SelectedItem
        if (-not $root -or $root -eq 'Custom folder...') { Write-StLog 'Pick a drive or folder first.'; return }
        if (-not (Test-Path -LiteralPath $root)) { Write-StLog ('Not reachable right now: ' + $root + ' (drive locked, removed or offline).'); return }
        $minMb = ConvertTo-StNumber $txtMin.Text 1 0.01 10000000
        $txtMin.Text = [string]$minMb
        $minBytes = [int64]($minMb * 1MB)
        if (-not (Enter-StScan 'a duplicate scan')) { return }
        $bScan.IsEnabled = $false; $bCancel.IsEnabled = $true
        try {
            Write-StLog ("Scanning for duplicates >= {0} MB under {1} (Windows, program, app-data, .git and node_modules folders are skipped) ..." -f $minMb, $root)
            $progCb = { param($m) $lblProg.Text = $m; Flush-UI }.GetNewClosure()
            $cancelCb = { return (Get-StCancel) }
            $stMod = Get-ScriptVar 'Storage'
            $groups = @(& $stMod.ScanDuplicates $root $minBytes $progCb $cancelCb)
            $dupRows = Get-ScriptVar 'DupRows'
            $dupRows.Clear()
            $gi = 0; $reclaim = [int64]0; $lockedRows = 0
            foreach ($g in $groups) {
                $gi++
                $files = @($g.Files | Sort-Object { try { (Get-Item -LiteralPath $_ -Force).LastWriteTime } catch { Get-Date } })
                $keep = $files[0]
                foreach ($f in $files) {
                    $it = $null
                    try { $it = Get-Item -LiteralPath $f -Force -ErrorAction Stop } catch { }
                    $sz = 0; $lw = ''
                    if ($it) { $sz = [int64]$it.Length; try { $lw = $it.LastWriteTime.ToString('yyyy-MM-dd HH:mm') } catch { } }
                    $isKeep = ($f -eq $keep)
                    $isLocked = (-not $isKeep) -and ((-not $it) -or (Test-StDupLocked $f))
                    if ($isLocked) { $lockedRows++ }
                    [void]$dupRows.Add([pscustomobject]@{
                        GroupId = $gi
                        GroupText = ("Group {0}" -f $gi)
                        KeepText = $(if ($isKeep) { 'KEEP' } elseif ($isLocked) { 'LOCKED' } else { '' })
                        CanDelete = (-not $isKeep -and -not $isLocked)
                        SizeText = (& $stMod.FormatSize $sz)
                        SizeBytes = $sz
                        ModifiedText = $lw
                        Name = [IO.Path]::GetFileName($f)
                        FolderText = [IO.Path]::GetDirectoryName($f)
                        Path = $f
                    })
                    if (-not $isKeep -and -not $isLocked) { $reclaim += $sz }
                }
            }
            Rebuild-DupView
            if ($lockedRows -gt 0) { Write-StLog ("{0} cop(ies) sit in system/program locations and are marked LOCKED - they are never deleted." -f $lockedRows) }
            Write-StLog ("Duplicate scan {0}: {1} group(s), {2} reclaimable." -f $(if (Get-StCancel) { 'cancelled' } else { 'done' }), $gi, (& $stMod.FormatSize $reclaim))
        } catch {
            Write-StLog ('Duplicate scan failed: ' + $_.Exception.Message)
        } finally {
            $bScan.IsEnabled = $true; $bCancel.IsEnabled = $false
            Exit-StScan
        }
    }.GetNewClosure())
    $bNone.Add_Click({ $lv.SelectedItems.Clear(); Write-StLog 'Selection cleared (keep-one protection still applies).' })
    $bRecycle.Add_Click({
        $sel = @($lv.SelectedItems)
        if ($sel.Count -eq 0) { Write-StLog 'Nothing selected.'; return }
        $pick = Get-StDupDeletable $sel
        if ($pick.Kept -gt 0) { Write-StLog ("Keep-one protection: kept 1 copy in {0} fully-selected group(s)." -f $pick.Kept) }
        if ($pick.Locked -gt 0) { Write-StLog ("Skipped {0} LOCKED cop(ies) in system/program locations." -f $pick.Locked) }
        if (@($pick.Paths).Count -eq 0) { Write-StLog 'Nothing deletable in the selection.'; return }
        $stMod = Get-ScriptVar 'Storage'
        $msg = ("Send {0} duplicate cop(ies) ({1}) to the Recycle Bin?" -f @($pick.Paths).Count, (& $stMod.FormatSize $pick.Bytes))
        Set-ScriptVar 'StActPaths' @($pick.Paths)
        Show-Confirm 'Duplicates - Recycle' $msg { Invoke-StDupRecycle }
    }.GetNewClosure())
    $bDelete.Add_Click({
        $sel = @($lv.SelectedItems)
        if ($sel.Count -eq 0) { Write-StLog 'Nothing selected.'; return }
        $pick = Get-StDupDeletable $sel
        if ($pick.Kept -gt 0) { Write-StLog ("Keep-one protection: kept 1 copy in {0} fully-selected group(s)." -f $pick.Kept) }
        if ($pick.Locked -gt 0) { Write-StLog ("Skipped {0} LOCKED cop(ies) in system/program locations." -f $pick.Locked) }
        if (@($pick.Paths).Count -eq 0) { Write-StLog 'Nothing deletable in the selection.'; return }
        $stMod = Get-ScriptVar 'Storage'
        $msg = ("PERMANENTLY delete {0} duplicate cop(ies) ({1})? At least one copy of every group is kept." -f @($pick.Paths).Count, (& $stMod.FormatSize $pick.Bytes))
        Set-ScriptVar 'StActPaths' @($pick.Paths)
        Show-Confirm 'Duplicates - Delete' $msg { Invoke-StDupDelete }
    }.GetNewClosure())
}

# ================= SPACE ANALYZER =================
function script:Navigate-StAnalyzer([string]$path) {
    if (-not $path) { return }
    # 'C:' alone is drive-RELATIVE (the current directory on C:), not the drive root
    if ($path -match '^[A-Za-z]:$') { $path = $path + '\' }
    if (-not (Test-Path -LiteralPath $path)) { if ($script:AlProg) { $script:AlProg.Text = ('Not reachable: ' + $path) }; return }
    if (-not (Enter-StScan 'the space analyzer')) { return }
    try { Navigate-StAnalyzerCore $path } catch {
        if ($script:AlProg) { $script:AlProg.Text = ('Analyzer error: ' + $_.Exception.Message) }
    } finally { Exit-StScan }
}
function script:Navigate-StAnalyzerCore([string]$path) {
    $script:AlPath = $path
    $lbl = $script:AlProg
    $rows = $script:AlRows
    $top = $script:AlTop
    $crumb = $script:AlCrumb
    if (-not $rows) { return }
    # breadcrumb
    $crumb.Children.Clear()
    $bHome = New-StButton 'Drives'
    $bHome.Margin = '0,0,6,0'
    $bHome.Add_Click({
        if ($script:AlRows) { $script:AlRows.Children.Clear() }
        if ($script:AlTop) { $script:AlTop.Children.Clear() }
        if ($script:AlCrumb) {
            $script:AlCrumb.Children.Clear()
            $hint = New-StButton 'Drives'
            $hint.IsEnabled = $false
            $script:AlCrumb.Children.Add($hint) | Out-Null
        }
        if ($script:AlProg) { $script:AlProg.Text = 'Pick a drive and press ANALYZE.' }
        $script:AlPath = ''
    })
    $crumb.Children.Add($bHome) | Out-Null
    $parts = $path -split '\\'
    if ($parts.Count -ge 1) {
        $cum = $parts[0] + '\'
        $bp = New-StButton ($parts[0] + '\')
        $bp.Margin = '0,0,6,0'; $bp.Tag = $cum
        $bp.Add_Click({ Navigate-StAnalyzer $this.Tag })
        $crumb.Children.Add($bp) | Out-Null
        for ($i = 1; $i -lt $parts.Count; $i++) {
            if (-not $parts[$i]) { continue }
            $cum = $cum + $parts[$i] + '\'
            $lblSep = New-StText '>' 12 '#565C76'; $lblSep.Margin = '0,0,6,0'; $lblSep.VerticalAlignment = 'Center'
            $crumb.Children.Add($lblSep) | Out-Null
            $bp2 = New-StButton $parts[$i]
            $bp2.Margin = '0,0,6,0'; $bp2.Tag = $cum.TrimEnd('\')
            $bp2.Add_Click({ Navigate-StAnalyzer $this.Tag })
            $crumb.Children.Add($bp2) | Out-Null
        }
    }
    if ($lbl) { $lbl.Text = 'Sizing folders...'; Flush-UI }
    $progCb = { param($m) if ($script:AlProg) { $script:AlProg.Text = $m; Flush-UI } }
    $cancelCb = { return (Get-StCancel) }
    $cacheKey = $path
    $partial = $false
    if (-not $script:AlCache) { $script:AlCache = @{} }
    if (-not $script:AlCache.ContainsKey($cacheKey)) {
        $children = @(& $script:Storage.GetChildrenSizes $path $progCb $cancelCb)
        # a cancelled pass is incomplete - show it, but never cache it as the folder's real size
        if (Get-StCancel) { $partial = $true } else { $script:AlCache[$cacheKey] = $children }
    } else {
        $children = $script:AlCache[$cacheKey]
    }
    $dirs = @($children | Where-Object { $_.IsDir } | Sort-Object Bytes -Descending)
    $files = @($children | Where-Object { -not $_.IsDir } | Sort-Object Bytes -Descending)
    $all = @($dirs + $files)
    # a folder with tens of thousands of entries would build that many WPF rows - show the biggest
    $maxRowsShown = 400
    $hidden = 0
    if ($all.Count -gt $maxRowsShown) { $hidden = $all.Count - $maxRowsShown; $all = @($all | Sort-Object Bytes -Descending | Select-Object -First $maxRowsShown) }
    $maxB = 1
    foreach ($c in $all) { if ($c.Bytes -gt $maxB) { $maxB = [int64]$c.Bytes } }
    $rows.Children.Clear()
    foreach ($c in $all) {
        $rowB = New-Object System.Windows.Controls.Border
        $rowB.Background = Br '0C0C10'; $rowB.CornerRadius = '6'; $rowB.Padding = '8,5'; $rowB.Margin = '0,0,0,4'
        $rg = New-Object System.Windows.Controls.Grid
        $c0 = New-Object System.Windows.Controls.ColumnDefinition; $c0.Width = '300'
        $c1 = New-Object System.Windows.Controls.ColumnDefinition; $c1.Width = '*'
        $c2 = New-Object System.Windows.Controls.ColumnDefinition; $c2.Width = '110'
        $rg.ColumnDefinitions.Add($c0); $rg.ColumnDefinitions.Add($c1); $rg.ColumnDefinitions.Add($c2)
        if ($c.IsDir) {
            $nm = New-Object System.Windows.Controls.Button
            $nm.Style = $window.Resources['GhostBtn']
            $nm.Content = $c.Name; $nm.Tag = $c.FullPath
            $nm.HorizontalContentAlignment = 'Left'
            $nm.Add_Click({ Navigate-StAnalyzer $this.Tag })
        } else {
            $nm = New-StText $c.Name 12 '#CDD4EE'
            $nm.VerticalAlignment = 'Center'
        }
        [System.Windows.Controls.Grid]::SetColumn($nm, 0)
        $rg.Children.Add($nm) | Out-Null
        $bars = New-Object System.Windows.Controls.Grid
        $bars.Width = 260; $bars.HorizontalAlignment = 'Left'; $bars.VerticalAlignment = 'Center'
        $bg = New-Object System.Windows.Controls.Border
        $bg.Background = Br '232328'; $bg.CornerRadius = '3'; $bg.Height = 10
        $bars.Children.Add($bg) | Out-Null
        $fillW = 2
        try { $fillW = [Math]::Max(2, [int](260 * ([double]$c.Bytes / [double]$maxB))) } catch { }
        $fl = New-Object System.Windows.Controls.Border
        $fl.Background = $(if ($c.IsDir) { Br 'DBE3FB' } else { Br '4ADE80' })
        $fl.CornerRadius = '3'; $fl.Height = 10; $fl.Width = $fillW; $fl.HorizontalAlignment = 'Left'
        $bars.Children.Add($fl) | Out-Null
        [System.Windows.Controls.Grid]::SetColumn($bars, 1)
        $rg.Children.Add($bars) | Out-Null
        $sv2 = & $script:Storage.FormatSize $c.Bytes
        $sz = New-StText $sv2 12 '#DBE3FB'
        $sz.HorizontalAlignment = 'Right'; $sz.VerticalAlignment = 'Center'
        [System.Windows.Controls.Grid]::SetColumn($sz, 2)
        $rg.Children.Add($sz) | Out-Null
        $rowB.Child = $rg
        $rows.Children.Add($rowB) | Out-Null
    }
    if ($top) {
        $top.Children.Clear()
        $tv = @(& $script:Storage.GetTopFiles $path 10)
        foreach ($tv2 in $tv) {
            $tb = New-Object System.Windows.Controls.Button
            $tb.Style = $window.Resources['GhostBtn']
            $sv = & $script:Storage.FormatSize $tv2.Bytes
            $tb.Content = ("{0}  -  {1}" -f $sv, $tv2.Name)
            $tb.Tag = $tv2.FullPath; $tb.HorizontalContentAlignment = 'Left'; $tb.Margin = '0,0,0,4'
            $tb.Add_Click({ Open-StExplorerSelect $this.Tag })
            $top.Children.Add($tb) | Out-Null
        }
    }
    if ($lbl) {
        $txt = ("{0} item(s) shown" -f $all.Count)
        if ($hidden -gt 0) { $txt += (' - {0:N0} smaller item(s) not listed' -f $hidden) }
        if ($partial) { $txt += ' - cancelled, sizes are partial (Refresh folder to finish)' }
        $lbl.Text = $txt
    }
}

function script:Build-StorageAnalyzer {
    $host1 = Get-Control 'stPanelAnalyzer'; $host1.Children.Clear()
    $grid = New-Object System.Windows.Controls.Grid
    $r1 = New-Object System.Windows.Controls.RowDefinition; $r1.Height = 'Auto'
    $r2 = New-Object System.Windows.Controls.RowDefinition; $r2.Height = 'Auto'
    $r3 = New-Object System.Windows.Controls.RowDefinition; $r3.Height = '*'
    $r4 = New-Object System.Windows.Controls.RowDefinition; $r4.Height = 'Auto'
    $grid.RowDefinitions.Add($r1); $grid.RowDefinitions.Add($r2); $grid.RowDefinitions.Add($r3); $grid.RowDefinitions.Add($r4)
    $top = New-Object System.Windows.Controls.StackPanel
    $top.Children.Add((New-StText 'See where your storage went. Pick a drive, then click folders to drill down. Sizes are computed on the fly and cached.')) | Out-Null
    $ctrl = New-Object System.Windows.Controls.WrapPanel
    $ctrl.Orientation = 'Horizontal'; $ctrl.Margin = '0,10,0,0'
    $cmb = New-Object System.Windows.Controls.ComboBox
    $cmb.Width = 170; $cmb.Height = 30; $cmb.FontSize = 12.5; $cmb.VerticalContentAlignment = 'Center'
    foreach ($d in @(Get-StDriveList)) { [void]$cmb.Items.Add($d) }
    if ($cmb.Items.Count -gt 0) { $cmb.SelectedIndex = 0 }
    $ctrl.Children.Add($cmb) | Out-Null
    $bGo = New-StButton 'ANALYZE' 'AccentBtn'; $bGo.Margin = '12,0,0,0'
    $bRef = New-StButton 'Refresh folder'; $bRef.Margin = '8,0,0,0'
    $bCancel = New-StButton 'Cancel'; $bCancel.Margin = '8,0,0,0'
    $ctrl.Children.Add($bGo) | Out-Null
    $ctrl.Children.Add($bRef) | Out-Null
    $ctrl.Children.Add($bCancel) | Out-Null
    [System.Windows.Controls.Grid]::SetRow($ctrl, 0)
    $top.Children.Add($ctrl) | Out-Null
    [System.Windows.Controls.Grid]::SetRow($top, 0)
    $grid.Children.Add($top) | Out-Null
    $crumb = New-Object System.Windows.Controls.StackPanel
    $crumb.Orientation = 'Horizontal'; $crumb.Margin = '0,10,0,0'
    $script:AlCrumb = $crumb
    [System.Windows.Controls.Grid]::SetRow($crumb, 1)
    $grid.Children.Add($crumb) | Out-Null
    $scv = New-Object System.Windows.Controls.ScrollViewer
    $scv.VerticalScrollBarVisibility = 'Auto'; $scv.Margin = '0,8,0,0'
    $rowsP = New-Object System.Windows.Controls.StackPanel
    $script:AlRows = $rowsP
    $scv.Content = $rowsP
    [System.Windows.Controls.Grid]::SetRow($scv, 2)
    $grid.Children.Add($scv) | Out-Null
    $bottom = New-Object System.Windows.Controls.StackPanel
    $bottom.Margin = '0,8,0,0'
    $bottom.Children.Add((New-StText 'Largest files in this folder:' 12 '#878DAB')) | Out-Null
    $topFiles = New-Object System.Windows.Controls.StackPanel
    $topFiles.Margin = '0,4,0,0'
    $script:AlTop = $topFiles
    $bottom.Children.Add($topFiles) | Out-Null
    $lbl = New-StText '' 11.5 '#878DAB'
    $script:AlProg = $lbl
    $bottom.Children.Add($lbl) | Out-Null
    [System.Windows.Controls.Grid]::SetRow($bottom, 3)
    $grid.Children.Add($bottom) | Out-Null
    $host1.Children.Add($grid) | Out-Null
    $script:AlCache = @{}
    $script:AlPath = ''
    $script:AlRoot = ''
    $bCancel.Add_Click({ Set-StCancel $true; if ($lbl) { $lbl.Text = 'Cancelling...' } }.GetNewClosure())
    $bGo.Add_Click({
        $root = [string]$cmb.SelectedItem
        if (-not $root) { return }
        $rt = $root.TrimEnd('\')
        Set-ScriptVar 'AlRoot' $rt
        Set-ScriptVar 'AlCache' @{}
        Navigate-StAnalyzer $rt
    }.GetNewClosure())
    $bRef.Add_Click({
        $p = Get-ScriptVar 'AlPath'
        if ($p) {
            (Get-ScriptVar 'AlCache').Remove($p)
            Navigate-StAnalyzer $p
        }
    }.GetNewClosure())
}

# ================= PROJECTS =================
function script:Build-StorageProjects {
    $host1 = Get-Control 'stPanelProjects'; $host1.Children.Clear()
    $grid = New-Object System.Windows.Controls.Grid
    $r1 = New-Object System.Windows.Controls.RowDefinition; $r1.Height = 'Auto'
    $r2 = New-Object System.Windows.Controls.RowDefinition; $r2.Height = '*'
    $r3 = New-Object System.Windows.Controls.RowDefinition; $r3.Height = 'Auto'
    $grid.RowDefinitions.Add($r1); $grid.RowDefinitions.Add($r2); $grid.RowDefinitions.Add($r3)
    $top = New-Object System.Windows.Controls.StackPanel
    $top.Children.Add((New-StText 'Developer/project cleanup: finds rebuildable artifact folders (node_modules, target, dist, build output...) inside source projects. Deleting them requires a rebuild afterwards; source files are never touched. This is opt-in - pick a code folder and scan.')) | Out-Null
    $ctrl = New-Object System.Windows.Controls.WrapPanel
    $ctrl.Orientation = 'Horizontal'; $ctrl.Margin = '0,10,0,0'
    $bPick = New-StButton 'Pick folder...'
    $bScan = New-StButton 'SCAN' 'AccentBtn'; $bScan.Margin = '8,0,0,0'
    $bCancel = New-StButton 'Cancel'; $bCancel.Margin = '8,0,0,0'; $bCancel.IsEnabled = $false
    $ctrl.Children.Add($bPick) | Out-Null
    $ctrl.Children.Add($bScan) | Out-Null
    $ctrl.Children.Add($bCancel) | Out-Null
    $lblProg = New-StText 'no folder picked' 11.5 '#878DAB'; $lblProg.Margin = '14,0,0,0'; $lblProg.VerticalAlignment = 'Center'
    $ctrl.Children.Add($lblProg) | Out-Null
    $top.Children.Add($ctrl) | Out-Null
    [System.Windows.Controls.Grid]::SetRow($top, 0)
    $grid.Children.Add($top) | Out-Null
    $lv = New-StListView @( @('Project', 'ProjectName', 200), @('Artifact', 'ArtifactName', 140), @('Size', 'SizeText', 90), @('Path', 'ArtifactPath', 500) )
    $lv.Margin = '0,10,0,0'
    $lv.SelectionMode = 'Extended'
    [System.Windows.Controls.Grid]::SetRow($lv, 1)
    $grid.Children.Add($lv) | Out-Null
    $bottom = New-Object System.Windows.Controls.WrapPanel
    $bottom.Orientation = 'Horizontal'; $bottom.Margin = '0,10,0,0'
    $bOpen = New-StButton 'Open location'
    $bDel = New-StButton 'Delete selected artifacts'; $bDel.Margin = '8,0,0,0'
    $lblSum = New-StText '' 12 '#DBE3FB'; $lblSum.Margin = '14,0,0,0'; $lblSum.VerticalAlignment = 'Center'
    $bottom.Children.Add($bOpen) | Out-Null
    $bottom.Children.Add($bDel) | Out-Null
    $bottom.Children.Add($lblSum) | Out-Null
    [System.Windows.Controls.Grid]::SetRow($bottom, 2)
    $grid.Children.Add($bottom) | Out-Null
    $host1.Children.Add($grid) | Out-Null
    $script:ProjRoot = ''
    $bPick.Add_Click({
        $p = Select-StFolder (Get-ScriptVar 'ProjRoot')
        if ($p) { Set-ScriptVar 'ProjRoot' $p; $lblProg.Text = $p }
    }.GetNewClosure())
    $bCancel.Add_Click({ Set-StCancel $true; $lblProg.Text = 'Cancelling...' }.GetNewClosure())
    $bScan.Add_Click({
        $projRoot = Get-ScriptVar 'ProjRoot'
        if (-not $projRoot) { Write-StLog 'Pick a folder first.'; return }
        if (-not (Test-Path -LiteralPath $projRoot)) { Write-StLog ('Folder not reachable: ' + $projRoot); return }
        $why = ''
        try { $why = & (Get-ScriptVar 'Storage').ProtectReason $projRoot } catch { }
        if ($why -eq 'drive or share root' -or $why -eq 'system folder' -or $why -eq 'contains a system folder') { Write-StLog ('Pick your code folder, not ' + $projRoot + ' (' + $why + ').'); return }
        if (-not (Enter-StScan 'a project scan')) { return }
        $bScan.IsEnabled = $false; $bCancel.IsEnabled = $true
        try {
            Write-StLog ("Scanning projects under {0} ..." -f $projRoot)
            $progCb = { param($m) $lblProg.Text = $m; Flush-UI }.GetNewClosure()
            $cancelCb = { return (Get-StCancel) }
            $stMod = Get-ScriptVar 'Storage'
            $rows = @(& $stMod.ScanProjects $projRoot $progCb $cancelCb)
            $arr = New-Object System.Collections.ArrayList
            $totalB = [int64]0
            foreach ($r in ($rows | Sort-Object Bytes -Descending)) {
                [void]$arr.Add([pscustomobject]@{
                    ProjectName = $r.ProjectName
                    ArtifactName = $r.ArtifactName
                    SizeText = (& $stMod.FormatSize $r.Bytes)
                    SizeBytes = [int64]$r.Bytes
                    ArtifactPath = $r.ArtifactPath
                })
                $totalB += [int64]$r.Bytes
            }
            $lv.ItemsSource = $arr
            $lblSum.Text = ("{0} artifact folder(s), {1} total" -f $arr.Count, (& $stMod.FormatSize $totalB))
            Write-StLog ("Project scan {0}: {1} artifact(s), {2}." -f $(if (Get-StCancel) { 'cancelled' } else { 'done' }), $arr.Count, (& $stMod.FormatSize $totalB))
        } catch {
            Write-StLog ('Project scan failed: ' + $_.Exception.Message)
        } finally {
            $bScan.IsEnabled = $true; $bCancel.IsEnabled = $false
            Exit-StScan
        }
    }.GetNewClosure())
    $bOpen.Add_Click({
        $sel = @($lv.SelectedItems)
        if ($sel.Count -eq 0) { Write-StLog 'Select a row first.'; return }
        Open-StExplorerFolder (Split-Path $sel[0].ArtifactPath -Parent)
    }.GetNewClosure())
    $bDel.Add_Click({
        $sel = @($lv.SelectedItems)
        if ($sel.Count -eq 0) { Write-StLog 'Select artifact folders first.'; return }
        $bytes = [int64]0; foreach ($s in $sel) { $bytes += [int64]$s.SizeBytes }
        $stMod = Get-ScriptVar 'Storage'
        $msg = ("PERMANENTLY delete {0} artifact folder(s) ({1})? You will need to reinstall dependencies / rebuild afterwards. Source files are not touched." -f $sel.Count, (& $stMod.FormatSize $bytes))
                Set-ScriptVar 'StActPaths' @($sel | ForEach-Object { $_.ArtifactPath })
        Set-ScriptVar 'StActLv' $lv
        Set-ScriptVar 'StActLbl' $lblSum
        Show-Confirm 'Projects - Delete artifacts' $msg { Invoke-StProjDelete }
    }.GetNewClosure())
}
function script:Build-StorageStartup {
    $host1 = Get-Control 'stPanelStartup'; $host1.Children.Clear()
    $grid = New-Object System.Windows.Controls.Grid
    $r1 = New-Object System.Windows.Controls.RowDefinition; $r1.Height = 'Auto'
    $r2 = New-Object System.Windows.Controls.RowDefinition; $r2.Height = '*'
    $r3 = New-Object System.Windows.Controls.RowDefinition; $r3.Height = 'Auto'
    $grid.RowDefinitions.Add($r1); $grid.RowDefinitions.Add($r2); $grid.RowDefinitions.Add($r3)
    $top = New-Object System.Windows.Controls.StackPanel
    $top.Children.Add((New-StText 'Startup items: programs that launch at sign-in - registry Run/RunOnce keys (user + machine + 32-bit), both Startup folders and non-Microsoft logon/boot scheduled tasks (Autoruns-style "Logon" scope; driver services and Winlogon entries are deliberately left alone). Disabling is reversible: entries are stashed and RESTORE ALL brings everything back.')) | Out-Null
    $ctrl = New-Object System.Windows.Controls.WrapPanel
    $ctrl.Orientation = 'Horizontal'; $ctrl.Margin = '0,10,0,0'
    $bRef = New-StButton 'Refresh list'
    $bDis = New-StButton 'Disable selected'; $bDis.Margin = '8,0,0,0'
    $bEn = New-StButton 'Enable selected'; $bEn.Margin = '8,0,0,0'
    $ctrl.Children.Add($bRef) | Out-Null
    $bAll = New-StButton 'DISABLE ALL STARTUP APPS' 'AccentBtn'
    $bAll.Margin = '8,0,0,0'; $bAll.VerticalAlignment = 'Center'
    $ctrl.Children.Add($bAll) | Out-Null
    $bRestoreAll = New-StButton 'RESTORE ALL (undo ONYX disables)'
    $bRestoreAll.Margin = '8,0,0,0'; $bRestoreAll.VerticalAlignment = 'Center'
    $ctrl.Children.Add($bRestoreAll) | Out-Null
    $ctrl.Children.Add($bDis) | Out-Null
    $ctrl.Children.Add($bEn) | Out-Null
    $lblCnt = New-StText '' 12 '#DBE3FB'; $lblCnt.Margin = '14,0,0,0'; $lblCnt.VerticalAlignment = 'Center'
    $ctrl.Children.Add($lblCnt) | Out-Null
    $top.Children.Add($ctrl) | Out-Null
    [System.Windows.Controls.Grid]::SetRow($top, 0)
    $grid.Children.Add($top) | Out-Null
    $lv = New-StListView @( @('State', 'StateText', 110), @('Name', 'Name', 240), @('Source', 'Source', 200), @('Command', 'Command', 450) )
    $lv.Margin = '0,10,0,0'
    $lv.SelectionMode = 'Extended'
    [System.Windows.Controls.Grid]::SetRow($lv, 1)
    $grid.Children.Add($lv) | Out-Null
    $bottom = New-Object System.Windows.Controls.WrapPanel
    $bottom.Orientation = 'Horizontal'; $bottom.Margin = '0,10,0,0'
    $bOpen = New-StButton 'Open location (file items)'
    $bottom.Children.Add($bOpen) | Out-Null
    [System.Windows.Controls.Grid]::SetRow($bottom, 2)
    $grid.Children.Add($bottom) | Out-Null
    $host1.Children.Add($grid) | Out-Null
    $script:StartupItems = New-Object System.Collections.ArrayList
    $script:LvStartup = $lv
    $script:LblStartupCnt = $lblCnt
    $bRef.Add_Click({ Reload-StStartup; Write-StLog 'Startup list refreshed.' }.GetNewClosure())
    $bDis.Add_Click({
        if (Test-Busy) { Write-StLog 'Another operation is running - try again in a moment.'; return }
        $stMod = Get-ScriptVar 'Storage'; $stBk = Get-ScriptVar 'StStartupBackup'
        $sel = @($lv.SelectedItems)
        if ($sel.Count -eq 0) { Write-StLog 'Select items first.'; return }
        Enter-Busy 'Disabling startup items'
        try {
            $n = 0
            foreach ($s in $sel) {
                if (-not $s.Raw.Enabled) { continue }
                $msg = & $stMod.SetStartupState $s.Raw $false $stBk
                Write-StLog ("[startup] " + $msg)
                if ($msg -notmatch 'failed|Could not') { $n++ }
            }
            Add-HistoryRecord 'Startup items disabled' $n 0 'completed'
        } finally { Exit-Busy; try { Reload-StStartup } catch { } }
    }.GetNewClosure())
    $bEn.Add_Click({
        if (Test-Busy) { Write-StLog 'Another operation is running - try again in a moment.'; return }
        $stMod = Get-ScriptVar 'Storage'; $stBk = Get-ScriptVar 'StStartupBackup'
        $sel = @($lv.SelectedItems)
        if ($sel.Count -eq 0) { Write-StLog 'Select items first.'; return }
        Enter-Busy 'Enabling startup items'
        try {
            $n = 0
            foreach ($s in $sel) {
                if ($s.Enabled) { continue }
                $msg = & $stMod.SetStartupState $s.Raw $true $stBk
                Write-StLog ("[startup] " + $msg)
                if ($msg -notmatch 'failed|Could not|Nothing to restore') { $n++ }
            }
            Add-HistoryRecord 'Startup items re-enabled' $n 0 'completed'
        } finally { Exit-Busy; try { Reload-StStartup } catch { } }
    }.GetNewClosure())
    $bAll.Add_Click({ Start-DisableAllStartupFlow })
    $bRestoreAll.Add_Click({
        if (Test-Busy) { Write-StLog 'Another operation is running - try again in a moment.'; return }
        $stBk = Get-ScriptVar 'StStartupBackup'
        $recs = @(Get-StBackupRecords $stBk)
        if ($recs.Count -eq 0) { Write-StLog 'Nothing to restore - no ONYX-disabled startup items recorded.'; return }
        $items = @($recs | ForEach-Object { [pscustomobject]@{ Id = $_.id; Kind = $_.kind; Name = $_.name; Location = $_.location; TaskPath = $_.location; Command = $_.value; Value = $_.value; Enabled = $false } })
        Write-StLog ('Restoring {0} startup item(s)...' -f $items.Count)
        Start-StartupBulk $items $true
    }.GetNewClosure())
    $bOpen.Add_Click({
        $sel = @($lv.SelectedItems)
        if ($sel.Count -eq 0) { return }
        $p = [string]$sel[0].Raw.ExePath
        if (-not $p) { $p = [string]$sel[0].Raw.Command }
        $ok = $false
        try { $ok = ($p -and (Test-Path -LiteralPath $p -PathType Leaf)) } catch { }
        if ($ok) { Open-StExplorerSelect $p } else { Write-StLog ('No file on disk for this item (' + $p + ').') }
    }.GetNewClosure())
    Reload-StStartup
}

# ================= HISTORY =================
function script:Build-StorageHistory {
    $host1 = Get-Control 'stPanelHistory'; $host1.Children.Clear()
    $grid = New-Object System.Windows.Controls.Grid
    $r1 = New-Object System.Windows.Controls.RowDefinition; $r1.Height = 'Auto'
    $r2 = New-Object System.Windows.Controls.RowDefinition; $r2.Height = '*'
    $grid.RowDefinitions.Add($r1); $grid.RowDefinitions.Add($r2)
    $top = New-Object System.Windows.Controls.StackPanel
    $top.Children.Add((New-StText 'Operation history: every cleanup, repair and startup change made from the Storage hub, with recovered space. Stored in data\history.jsonl.')) | Out-Null
    $ctrl = New-Object System.Windows.Controls.WrapPanel
    $ctrl.Orientation = 'Horizontal'; $ctrl.Margin = '0,10,0,0'
    $bRef = New-StButton 'Refresh'
    $bCsv = New-StButton 'Export CSV...'; $bCsv.Margin = '8,0,0,0'
    $lblTot = New-StText '' 12.5 '#DBE3FB'; $lblTot.Margin = '14,0,0,0'; $lblTot.VerticalAlignment = 'Center'
    $ctrl.Children.Add($bRef) | Out-Null
    $ctrl.Children.Add($bCsv) | Out-Null
    $ctrl.Children.Add($lblTot) | Out-Null
    $top.Children.Add($ctrl) | Out-Null
    [System.Windows.Controls.Grid]::SetRow($top, 0)
    $grid.Children.Add($top) | Out-Null
    $lv = New-StListView @( @('Time', 'Time', 150), @('Operation', 'Op', 260), @('Items', 'CountText', 70), @('Size', 'SizeText', 100), @('Outcome', 'Outcome', 120) )
    $lv.Margin = '0,10,0,0'
    [System.Windows.Controls.Grid]::SetRow($lv, 1)
    $grid.Children.Add($lv) | Out-Null
    $host1.Children.Add($grid) | Out-Null
    $script:LvHistory = $lv
    $script:LblHistTot = $lblTot
    $bRef.Add_Click({ Reload-StHistory }.GetNewClosure())
    $bCsv.Add_Click({
        $out = Select-StSaveFile 'CSV files (*.csv)|*.csv' 'optimiser-history.csv'
        if (-not $out) { return }
        $n = & $script:Storage.ExportHistory $script:HistoryPath $out
        if ($n -ge 0) { Write-StLog ("Exported {0} record(s) to {1}" -f $n, $out) } else { Write-StLog 'Export failed.' }
    }.GetNewClosure())
    Reload-StHistory
}

# ---- deferred storage confirm actions (invoked by the confirm overlay) ----
# Shared runner: guarded (Test-Busy), never throws into the confirm overlay, reports blocked
# paths, and only drops list rows whose file/folder is actually gone.
$script:StActRunning = $false
function script:Invoke-StPathAction([string]$verb, [string]$histOp, [string]$what) {
    if ($script:StActRunning) { Write-StLog 'A delete is already running.'; return $null }
    $stMod = Get-ScriptVar 'Storage'
    $paths = @(Get-ScriptVar 'StActPaths' | Where-Object { $_ })
    Set-ScriptVar 'StActPaths' @()
    if ($paths.Count -eq 0) { Write-StLog 'Nothing to do.'; return $null }
    $script:StActRunning = $true
    try { Enter-Busy ($verb + ' ' + $paths.Count + ' ' + $what) } catch { }
    $res = $null
    try {
        if ($verb -eq 'Recycling') { $res = & $stMod.RecyclePaths $paths } else { $res = & $stMod.DeletePaths $paths }
        $done = if ($verb -eq 'Recycling') { 'Recycled' } else { 'Deleted' }
        Write-StLog ("{0} {1} {2}, {3}; failed {4}." -f $done, $res.Ok, $what, (& $stMod.FormatSize $res.Bytes), $res.Fail)
        if ([int]$res.Blocked -gt 0) { Write-StLog ("Refused {0} protected path(s) (system / program / profile folders or system files)." -f $res.Blocked) }
        Add-HistoryRecord $histOp $res.Ok $res.Bytes 'completed'
    } catch {
        Write-StLog ($verb + ' failed: ' + $_.Exception.Message)
    } finally {
        $script:StActRunning = $false
        try { Exit-Busy } catch { }
    }
    $gone = @{}
    foreach ($p in $paths) { $still = $true; try { $still = Test-Path -LiteralPath $p } catch { }; if (-not $still) { $gone[[string]$p] = $true } }
    return $gone
}
function script:Invoke-StLfRecycle {
    $gone = Invoke-StPathAction 'Recycling' 'Large-file cleanup (recycle)' 'item(s)'
    if ($null -eq $gone) { return }
    $lv = Get-ScriptVar 'StActLv'; $lb = Get-ScriptVar 'StActLbl'
    if ($lv) { $lv.ItemsSource = @($lv.Items | Where-Object { -not $gone.ContainsKey([string]$_.Path) }) }
    if ($lb -and $lv) { $lb.Text = ("{0} file(s) left in list" -f @($lv.Items).Count) }
}
function script:Invoke-StLfDelete {
    $gone = Invoke-StPathAction 'Deleting' 'Large-file cleanup (delete)' 'item(s)'
    if ($null -eq $gone) { return }
    $lv = Get-ScriptVar 'StActLv'; $lb = Get-ScriptVar 'StActLbl'
    if ($lv) { $lv.ItemsSource = @($lv.Items | Where-Object { -not $gone.ContainsKey([string]$_.Path) }) }
    if ($lb -and $lv) { $lb.Text = ("{0} file(s) left in list" -f @($lv.Items).Count) }
}
function script:Invoke-StDupRecycle {
    $gone = Invoke-StPathAction 'Recycling' 'Duplicate cleanup (recycle)' 'duplicate(s)'
    if ($null -eq $gone) { return }
    $kept = New-Object System.Collections.ArrayList
    foreach ($r in (Get-ScriptVar 'DupRows')) { if (-not $gone.ContainsKey([string]$r.Path)) { [void]$kept.Add($r) } }
    Set-ScriptVar 'DupRows' $kept
    try { Rebuild-DupView } catch { }
}
function script:Invoke-StDupDelete {
    $gone = Invoke-StPathAction 'Deleting' 'Duplicate cleanup (delete)' 'duplicate(s)'
    if ($null -eq $gone) { return }
    $kept = New-Object System.Collections.ArrayList
    foreach ($r in (Get-ScriptVar 'DupRows')) { if (-not $gone.ContainsKey([string]$r.Path)) { [void]$kept.Add($r) } }
    Set-ScriptVar 'DupRows' $kept
    try { Rebuild-DupView } catch { }
}
function script:Invoke-StProjDelete {
    $gone = Invoke-StPathAction 'Deleting' 'Project artifacts cleanup' 'artifact(s)'
    if ($null -eq $gone) { return }
    $lv = Get-ScriptVar 'StActLv'; $lb = Get-ScriptVar 'StActLbl'
    if ($lv) { $lv.ItemsSource = @($lv.Items | Where-Object { -not $gone.ContainsKey([string]$_.ArtifactPath) }) }
    if ($lb -and $lv) { $lb.Text = ("{0} artifact folder(s) left in list" -f @($lv.Items).Count) }
}
