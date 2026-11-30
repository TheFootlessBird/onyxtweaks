# =====================================================================
#  UI SNAPSHOT HARNESS (dev only)
#  Optimiser.ps1 -SelfTest -Snapshot <dir>
#  Shows the main window off-screen (no activation, no taskbar entry),
#  visits every page the way the nav dock does and saves one PNG per page
#  via RenderTargetBitmap. Nothing here applies tweaks or touches the system:
#  it only switches pages and opens/closes the confirm + apply overlays with
#  no-op actions.
# =====================================================================
function Wait-UiSnap([int]$ms) {
    # Pump the dispatcher (input, layout, render, timers, animations) for $ms.
    $script:SnapFrame = New-Object System.Windows.Threading.DispatcherFrame
    $script:SnapTimer = New-Object System.Windows.Threading.DispatcherTimer
    $script:SnapTimer.Interval = [TimeSpan]::FromMilliseconds([Math]::Max(1, $ms))
    $script:SnapTimer.Add_Tick({ try { $script:SnapTimer.Stop() } catch { }; $script:SnapFrame.Continue = $false })
    $script:SnapTimer.Start()
    [System.Windows.Threading.Dispatcher]::PushFrame($script:SnapFrame)
}
function Save-UiSnap([string]$dir, [string]$name) {
    $w = $script:window
    $root = $w.Content
    $root.UpdateLayout()
    $pw = [int][Math]::Ceiling($root.ActualWidth); $ph = [int][Math]::Ceiling($root.ActualHeight)
    if ($pw -lt 10 -or $ph -lt 10) { return $null }
    # paint the window background first (RenderTargetBitmap of the content alone is transparent)
    $dv = New-Object System.Windows.Media.DrawingVisual
    $dc = $dv.RenderOpen()
    $bg = $w.Background; if (-not $bg) { $bg = [System.Windows.Media.Brushes]::Black }
    $dc.DrawRectangle($bg, $null, (New-Object System.Windows.Rect(0, 0, $pw, $ph)))
    $vb = New-Object System.Windows.Media.VisualBrush($root)
    $vb.Stretch = 'None'; $vb.AlignmentX = 'Left'; $vb.AlignmentY = 'Top'
    $dc.DrawRectangle($vb, $null, (New-Object System.Windows.Rect(0, 0, $pw, $ph)))
    $dc.Close()
    $rtb = New-Object System.Windows.Media.Imaging.RenderTargetBitmap($pw, $ph, 96, 96, [System.Windows.Media.PixelFormats]::Pbgra32)
    $rtb.Render($dv)
    $enc = New-Object System.Windows.Media.Imaging.PngBitmapEncoder
    $enc.Frames.Add([System.Windows.Media.Imaging.BitmapFrame]::Create($rtb))
    $path = Join-Path $dir ($name + '.png')
    $fs = [System.IO.File]::Create($path)
    try { $enc.Save($fs) } finally { $fs.Close() }
    return $path
}
function Invoke-UiSnapshot([string]$dir, [int]$width = 1420, [int]$height = 920) {
    # behaviour fingerprint: the Recommended set must not change when display names change
    try {
        $rec = @(Get-Recommended | ForEach-Object { [string]$_.Id } | Sort-Object)
        $lap = @(Get-LaptopRecommended | ForEach-Object { [string]$_.Id } | Sort-Object)
        $md5 = [System.Security.Cryptography.MD5]::Create()
        $h1 = [BitConverter]::ToString($md5.ComputeHash([Text.Encoding]::UTF8.GetBytes(($rec -join ',')))).Replace('-', '').Substring(0, 12)
        $h2 = [BitConverter]::ToString($md5.ComputeHash([Text.Encoding]::UTF8.GetBytes(($lap -join ',')))).Replace('-', '').Substring(0, 12)
        Write-Output ('RECOMMENDED: {0} ids hash={1}  LAPTOP: {2} ids hash={3}' -f $rec.Count, $h1, $lap.Count, $h2)
    } catch { }
    if ($env:ONYX_SNAP_NOPNG) { return }
    if (-not [System.IO.Path]::IsPathRooted($dir)) { $dir = Join-Path (Get-Location).Path $dir }
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    # ONYX_SNAP_SIZE=1150x720 renders at another size (e.g. the window minimum) to catch clipped toolbars
    if ($env:ONYX_SNAP_SIZE -match '^\s*(\d{3,4})\s*[xX]\s*(\d{3,4})\s*$') { $width = [int]$Matches[1]; $height = [int]$Matches[2] }
    $w = $script:window
    $w.WindowStartupLocation = 'Manual'
    $w.Left = -32000; $w.Top = -32000
    $w.Width = $width; $w.Height = $height
    $w.ShowInTaskbar = $false; $w.ShowActivated = $false
    $w.Show()
    Wait-UiSnap 700
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $pages = @('Home', 'Tweaks', 'Games', 'Bios', 'Junk', 'Apps', 'Store', 'Tools', 'Design', 'Network', 'Log', 'AI')
    $saved = 0
    foreach ($p in $pages) {
        if (-not $script:Pages.ContainsKey($p) -or -not $script:Pages[$p]) { continue }
        try {
            $t0 = $sw.ElapsedMilliseconds
            Show-Page $p
            if ($p -eq 'Store') { Show-Store }
            if ($p -eq 'Junk') { Update-JunkSummary }
            if ($p -eq 'Network') { try { Build-NetworkPage } catch { } }
            if ($p -eq 'AI') { try { Build-AssistantPage } catch { } }
            $t1 = $sw.ElapsedMilliseconds
            Wait-UiSnap 900
            $out = Save-UiSnap $dir ('page-' + $p.ToLower())
            if ($out) { $saved++; Write-Output ('SNAPSHOT: ' + $out + '  (switch ' + ($t1 - $t0) + ' ms)') }
        } catch { Write-Output ('SNAPSHOT FAILED: ' + $p + ' :: ' + $_.Exception.Message) }
    }
    # overlays: confirm dialog (no-op action), apply progress, welcome layer
    try {
        Show-Page 'Tweaks'
        Show-Confirm 'Apply 12 staged tweaks?' 'A restore point is recommended before large batches. Every change can be reverted from the Log page.' { }
        Wait-UiSnap 500
        $out = Save-UiSnap $dir 'overlay-confirm'; if ($out) { $saved++; Write-Output ('SNAPSHOT: ' + $out) }
        [void](Hide-Confirm)
    } catch { Write-Output ('SNAPSHOT FAILED: confirm :: ' + $_.Exception.Message) }
    try {
        $al = $w.FindName('applyLayer')
        if ($al) {
            $prev = $al.Visibility
            $al.Visibility = 'Visible'
            try { ($w.FindName('apCount')).Text = '7 / 12' } catch { }
            Wait-UiSnap 500
            $out = Save-UiSnap $dir 'overlay-apply'; if ($out) { $saved++; Write-Output ('SNAPSHOT: ' + $out) }
            $al.Visibility = $prev
        }
    } catch { Write-Output ('SNAPSHOT FAILED: apply :: ' + $_.Exception.Message) }
    try {
        Show-Welcome
        try { Start-WelcomeEntrance } catch { }
        Wait-UiSnap 1600
        $out = Save-UiSnap $dir 'overlay-welcome'; if ($out) { $saved++; Write-Output ('SNAPSHOT: ' + $out) }
        Hide-Welcome
    } catch { Write-Output ('SNAPSHOT FAILED: welcome :: ' + $_.Exception.Message) }
    Write-Output ('SNAPSHOT DONE: ' + $saved + ' PNG(s) in ' + $dir)
}
