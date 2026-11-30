# ONYX module: bios (BIOS adviser - motherboard/CPU detection with vendor+socket specific guidance).
# Returns @{ Build = { param($sys, $panel, $root) } }; loaded by Optimiser.ps1 into $script:BiosModule.
$BUILD = {
    param($sys, $panel, $root)
    $self = $script:BiosModule.Build

    $vpTable = @{
        'ASRock'   = @{ Mem = 'OC Tweaker -> DRAM Frequency -> choose XMP/EXPO Profile 1'
                        Rebar = 'Advanced -> PCI Configuration: Above 4G Decoding = Enabled, Re-Size BAR = Enabled'
                        PBO = 'Advanced -> AMD Overclocking -> Precision Boost Overdrive -> Advanced / Curve Optimizer' }
        'ASUS'     = @{ Mem = 'Ai Tweaker -> Ai Overclock Tuner -> XMP/EXPO'
                        Rebar = 'Advanced -> PCI Subsystem Settings: Above 4G Decoding + Resizable BAR Support = Auto/Enabled'
                        PBO = 'Ai Tweaker -> Precision Boost Overdrive / PBO Advanced -> Curve Optimizer' }
        'MSI'      = @{ Mem = 'OC -> Extreme Memory Profile (XMP) / Memory Try It'
                        Rebar = 'Settings -> Advanced -> PCI Subsystem: Above 4G memory decoding + Resizable BAR'
                        PBO = 'OC -> Advanced CPU Configuration -> AMD Overclocking -> PBO + Curve Optimizer' }
        'Gigabyte' = @{ Mem = 'Tweaker -> XMP/EXPO -> Profile 1'
                        Rebar = 'Settings -> IO Ports: Above 4G Decoding + Re-Size BAR Support'
                        PBO = 'Tweaker -> Advanced CPU Settings -> Precision Boost Overdrive + Curve Optimizer' }
    }
    $vp = @{ Mem = 'Look for XMP / EXPO / DOCP in the OC or Tweaker menu'
             Rebar = 'Look for Above 4G Decoding + Resizable BAR in PCI/Advanced settings'
             PBO = 'Look for AMD Overclocking / Precision Boost Overdrive menu' }
    # WMI reports MSI boards as "Micro-Star International", Gigabyte as "GIGA-BYTE"; VMs report odd or empty strings
    $vpMatch = @{ 'ASRock' = 'ASRock'; 'ASUS' = 'ASUS'; 'MSI' = '\bMSI\b|Micro-Star'; 'Gigabyte' = 'Gigabyte|GIGA-BYTE' }
    $mbName = [string]$sys.Motherboard
    foreach ($k in $vpTable.Keys) { if ($mbName -match $vpMatch[$k]) { $vp = $vpTable[$k]; break } }

    $S1 = 'Free performance (do these first)'
    $S2 = 'CPU + power tuning (biggest 1% lows)'
    $S3 = 'Leave alone'
    $S4 = 'Firmware and updates'

    $items = @()
    $items += @{ Sec = $S1; Title = 'Memory: enable XMP / EXPO / DOCP'; Risk = 'Safe'; Detail = $vp.Mem + '. Memory must run at its rated speed, not 2133/2400/4800.' }
    $items += @{ Sec = $S1; Title = 'Resizable BAR + Above 4G Decoding'; Risk = 'Safe'; Detail = $vp.Rebar + '. Fortnite and most modern games gain FPS. Verify with nvidia-smi BAR1 = ~8192 MiB after reboot.' }
    if ($sys.Socket -eq 'AM4' -or $sys.Socket -eq 'AM5') {
        $items += @{ Sec = $S2; Title = 'AMD: Precision Boost Overdrive + Curve Optimizer'; Risk = 'Medium'; Detail = $vp.PBO + '. PBO Limits = Motherboard, Curve Optimizer = All Core, Negative 15 (work up to -20/-25 if stable). Biggest 1% lows gain on Ryzen. Test stability after each step.' }
        $items += @{ Sec = $S2; Title = 'AMD: fTPM (stutter fix)'; Risk = 'Medium'; Detail = 'Advanced -> AMD fTPM configuration -> Disabled (Windows 10 does not need TPM; Win11 does). Eliminates the documented AMD fTPM periodic-stutter problem. Re-enable only for a future Windows 11 upgrade.' }
        if ($sys.Socket -eq 'AM4') {
            $items += @{ Sec = $S2; Title = 'AMD: Infinity Fabric check (FCLK 1:1)'; Risk = 'Medium'; Detail = 'OC Tweaker -> Infinity Fabric Frequency and Dividers (FCLK) = 1600MHz (1:1 with DDR4-3200). Auto is usually correct - verify it is not 1200 or 1800.' }
        }
        $items += @{ Sec = $S3; Title = 'Leave alone: Global C-State Control'; Risk = 'Safe'; Detail = 'Leave Auto/Enabled - Windows-side idle disable already handles latency; BIOS-off only adds idle heat.' }
    }
    if ($sys.Socket -eq 'LGA1700' -or $sys.Socket -eq 'LGA1851') {
        $items += @{ Sec = $S2; Title = 'Intel: microcode + Intel Default Settings (13th/14th gen)'; Risk = 'Safe'; Detail = 'Update BIOS to the latest version - 2024 microcode fixes for Raptor Lake degradation also stabilize sustained boost behavior.' }
        $items += @{ Sec = $S2; Title = 'Intel: undervolt (BIOS VF offset or XTU)'; Risk = 'Medium'; Detail = 'A modest core offset (-0.05V) lowers temps and sustains turbo. Stability-test with Cinebench; instability shows as app crashes. Skip if locked (non-K + board-locked).' }
        $items += @{ Sec = $S3; Title = 'Leave alone: C-states / Speed Shift'; Risk = 'Safe'; Detail = 'Leave enabled - Windows power plan handles responsiveness.' }
    }
    $items += @{ Sec = $S4; Title = 'Update BIOS to latest'; Risk = 'Safe'; Detail = ('Search for your board + BIOS update. Updates bring AGESA/microcode fixes that directly affect boost behavior and memory stability. Current: ' + $sys.BIOS) }

    $panel.Children.Clear()
    $bc = New-Object System.Windows.Media.BrushConverter
    $tickFile = Join-Path $root 'data\bios-ticks.txt'
    $done = @()
    try { if (Test-Path -LiteralPath $tickFile) { $done = @(Get-Content -LiteralPath $tickFile -ErrorAction Stop) } } catch { }
    $st = @{ Done = @($done); Total = $items.Count }

    # ---- header card (progress + actions) ----
    $hdr = New-Object System.Windows.Controls.Border
    $hdr.Background = $bc.ConvertFromString('#0C0C10'); $hdr.BorderBrush = $bc.ConvertFromString('#1B1B20')
    $hdr.BorderThickness = '1'; $hdr.CornerRadius = '12'; $hdr.Padding = '18,14'; $hdr.Margin = '0,0,0,16'
    $hsp = New-Object System.Windows.Controls.StackPanel

    $hrow = New-Object System.Windows.Controls.StackPanel
    $hrow.Orientation = 'Horizontal'
    $hT = New-Object System.Windows.Controls.TextBlock
    $hT.Text = 'Setup checklist'; $hT.FontSize = 14; $hT.FontWeight = 'SemiBold'; $hT.Foreground = $bc.ConvertFromString('#EEF1FC')
    $hrow.Children.Add($hT) | Out-Null
    $hCount = New-Object System.Windows.Controls.TextBlock
    $hCount.FontSize = 12.5; $hCount.FontWeight = 'SemiBold'; $hCount.Foreground = $bc.ConvertFromString('#4ADE80')
    $hCount.Margin = '12,2,0,0'
    $hrow.Children.Add($hCount) | Out-Null
    $hsp.Children.Add($hrow) | Out-Null

    $hBar = New-Object System.Windows.Controls.ProgressBar
    $hBar.Height = 10; $hBar.Minimum = 0; $hBar.Maximum = $items.Count; $hBar.Margin = '0,10,0,0'
    $hsp.Children.Add($hBar) | Out-Null

    $hrow2 = New-Object System.Windows.Controls.StackPanel
    $hrow2.Orientation = 'Horizontal'; $hrow2.Margin = '0,10,0,0'
    $lnkReset = New-Object System.Windows.Controls.TextBlock
    $lnkReset.Text = 'Reset ticks'; $lnkReset.FontSize = 11.5; $lnkReset.FontWeight = 'SemiBold'
    $lnkReset.Foreground = $bc.ConvertFromString('#DBE3FB'); $lnkReset.Cursor = [System.Windows.Input.Cursors]::Hand
    $hrow2.Children.Add($lnkReset) | Out-Null
    $lnkSearch = New-Object System.Windows.Controls.TextBlock
    $lnkSearch.Text = 'Search board guides'; $lnkSearch.FontSize = 11.5; $lnkSearch.FontWeight = 'SemiBold'
    $lnkSearch.Foreground = $bc.ConvertFromString('#DBE3FB'); $lnkSearch.Cursor = [System.Windows.Input.Cursors]::Hand
    $lnkSearch.Margin = '18,0,0,0'
    $hrow2.Children.Add($lnkSearch) | Out-Null
    $hsp.Children.Add($hrow2) | Out-Null
    $hdr.Child = $hsp
    $panel.Children.Add($hdr) | Out-Null

    $lnkSearch.Tag = $sys.Motherboard
    $lnkSearch.Add_MouseLeftButtonUp({
        $mb = $this.Tag
        try { Start-Process ("https://duckduckgo.com/?q=" + [uri]::EscapeDataString("$mb BIOS best settings guide")) } catch { }
    }.GetNewClosure())
    $lnkReset.Add_MouseLeftButtonUp({
        $tf = Join-Path $root 'data\bios-ticks.txt'
        try { Set-Content -LiteralPath $tf -Value '' -ErrorAction Stop } catch { }
        & $self $sys $panel $root
    }.GetNewClosure())

    $upd = {
        $n = @($st.Done | Where-Object { $_ -ne '' }).Count
        $hCount.Text = "$n of $($st.Total) done"
        $hBar.Value = $n
    }.GetNewClosure()
    & $upd

    # ---- sections + item cards ----
    $lastSec = ''
    foreach ($it in $items) {
        if ($it.Sec -ne $lastSec) {
            $sh = New-Object System.Windows.Controls.TextBlock
            $sh.Text = $it.Sec.ToUpper(); $sh.FontSize = 11; $sh.FontWeight = 'Bold'
            $sh.Foreground = $bc.ConvertFromString('#DBE3FB'); $sh.Margin = '2,10,0,8'
            $panel.Children.Add($sh) | Out-Null
            $lastSec = $it.Sec
        }

        $b = New-Object System.Windows.Controls.Border
        $b.Background = $bc.ConvertFromString('#0C0C10'); $b.BorderBrush = $bc.ConvertFromString('#1B1B20')
        $b.BorderThickness = '1'; $b.CornerRadius = '12'; $b.Padding = '16,12'; $b.Margin = '0,0,0,10'
        $g = New-Object System.Windows.Controls.Grid
        $gc0 = New-Object System.Windows.Controls.ColumnDefinition; $gc0.Width = '*'
        $gc1 = New-Object System.Windows.Controls.ColumnDefinition; $gc1.Width = 'Auto'
        $g.ColumnDefinitions.Add($gc0); $g.ColumnDefinitions.Add($gc1)

        $sp = New-Object System.Windows.Controls.StackPanel
        $row = New-Object System.Windows.Controls.StackPanel
        $row.Orientation = 'Horizontal'
        $cb = New-Object System.Windows.Controls.CheckBox
        $cb.IsChecked = ($done -contains $it.Title)
        $cb.Tag = $it.Title
        $cb.VerticalAlignment = 'Center'
        $row.Children.Add($cb) | Out-Null

        $risk = New-Object System.Windows.Controls.TextBlock
        $risk.Text = "  $($it.Risk)  "; $risk.FontSize = 10; $risk.FontWeight = 'Bold'
        $col = @{ Safe = '#4ADE80'; Medium = '#FBBF24'; Risky = '#F87171' }[$it.Risk]
        $risk.Background = $bc.ConvertFromString($col)
        $risk.Foreground = $bc.ConvertFromString('#0A0A0C')
        $risk.Padding = '6,2'; $risk.Margin = '12,0,0,0'; $risk.VerticalAlignment = 'Center'
        $row.Children.Add($risk) | Out-Null

        $t = New-Object System.Windows.Controls.TextBlock
        $t.Text = $it.Title; $t.FontSize = 14; $t.FontWeight = 'Bold'
        $t.Foreground = $bc.ConvertFromString('#EEF1FC')
        $t.Margin = '12,0,0,0'; $t.VerticalAlignment = 'Center'; $t.TextWrapping = 'Wrap'
        $row.Children.Add($t) | Out-Null
        $sp.Children.Add($row) | Out-Null

        $d = New-Object System.Windows.Controls.TextBlock
        $d.Text = $it.Detail; $d.TextWrapping = 'Wrap'; $d.FontSize = 12.5
        $d.Foreground = $bc.ConvertFromString('#878DAB')
        $d.Margin = '30,6,0,0'
        $sp.Children.Add($d) | Out-Null
        $g.Children.Add($sp) | Out-Null

        $guide = New-Object System.Windows.Controls.TextBlock
        $guide.Text = 'Search guide'; $guide.FontSize = 11.5; $guide.FontWeight = 'SemiBold'
        $guide.Foreground = $bc.ConvertFromString('#DBE3FB'); $guide.Cursor = [System.Windows.Input.Cursors]::Hand
        $guide.VerticalAlignment = 'Top'; $guide.Margin = '14,2,0,0'
        $guide.Tag = @{ q = $it.Title; mb = $sys.Motherboard }
        $guide.ToolTip = 'Opens an online search for this setting on your board'
        $guide.Add_MouseLeftButtonUp({
            $q = $this.Tag.q; $mb = $this.Tag.mb
            try { Start-Process ("https://duckduckgo.com/?q=" + [uri]::EscapeDataString("$q $mb BIOS")) } catch { }
        }.GetNewClosure())
        [System.Windows.Controls.Grid]::SetColumn($guide, 1)
        $g.Children.Add($guide) | Out-Null

        $b.Child = $g
        $panel.Children.Add($b) | Out-Null

        $cb.Add_Click({
            $title = $this.Tag
            $tf = Join-Path $root 'data\bios-ticks.txt'
            $cur = @(); try { if (Test-Path -LiteralPath $tf) { $cur = @(Get-Content -LiteralPath $tf -ErrorAction Stop) } } catch { }
            if ($this.IsChecked) { if ($cur -notcontains $title) { $cur += $title } }
            else { $cur = @($cur | Where-Object { $_ -ne $title }) }
            # -Value (not the pipeline) so un-ticking the last item really empties the file; read-only data folder = ticks just not saved
            try { Set-Content -LiteralPath $tf -Value @($cur | Where-Object { $_ -ne '' }) -ErrorAction Stop } catch { }
            $st.Done = @($cur)
            & $upd
        }.GetNewClosure())
    }

    $hint = New-Object System.Windows.Controls.TextBlock
    $hint.Text = 'Tick items as you complete them in BIOS setup (Del/F2 at boot). Ticks are saved automatically.'
    $hint.FontSize = 11.5; $hint.Foreground = $bc.ConvertFromString('#6F7590'); $hint.Margin = '2,6,0,0'
    $panel.Children.Add($hint) | Out-Null
}

@{ Build = $BUILD }
