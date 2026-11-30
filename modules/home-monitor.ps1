# HOME MONITOR - compact resource usage strip on the Home page.
# CPU / RAM / disk / network at a glance, top memory processes, and a Free-memory button.
$script:MonTimer = $null
$script:MonPaused = $false
$script:MonTick = 0

# Background runspace: probes run OFF the UI thread so the window never stalls on CIM queries.
# The same probe text is used by the in-process fallback (Get-MonSnapshot).
# CPU source order: ProcessorInformation (covers every processor group, > 64 logical CPUs), then
# PerfOS_Processor (group 0 only), then Win32_Processor.LoadPercentage (still works when the perf
# counters are corrupt/disabled). The first source that answers is remembered for later ticks.
$script:MonRS = $null
$script:MonJob = $null
$script:MonErrLogged = $false
$script:MonClosed = $false
$script:MonSnapSrc = @'
param($heavy)
$out = [pscustomobject]@{ CPU = -1; RamUsedGB = 0; RamTotalGB = 0; RamPct = 0; Disk = ''; Net = ''; Top = @(); Err = '' }
$errs = @()
if ($null -eq $global:OnyxCpuSrc) { $global:OnyxCpuSrc = 0 }
for ($i = [int]$global:OnyxCpuSrc; $i -lt 3 -and $out.CPU -lt 0; $i++) {
    try {
        $v = $null
        if ($i -eq 0) { $c = Get-CimInstance Win32_PerfFormattedData_Counters_ProcessorInformation -Filter "Name='_Total'" -ErrorAction Stop | Select-Object -First 1; if ($c) { $v = $c.PercentProcessorTime } }
        elseif ($i -eq 1) { $c = Get-CimInstance Win32_PerfFormattedData_PerfOS_Processor -Filter "Name='_Total'" -ErrorAction Stop | Select-Object -First 1; if ($c) { $v = $c.PercentProcessorTime } }
        else { $v = (@(Get-CimInstance Win32_Processor -ErrorAction Stop) | Measure-Object -Property LoadPercentage -Average).Average }
        if ($null -ne $v) { $out.CPU = [int][Math]::Max(0, [Math]::Min(100, [double]$v)); $global:OnyxCpuSrc = $i }
    } catch { $errs += ('cpu: ' + $_.Exception.Message) }
}
try {
    $os = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop
    $totMB = [double]$os.TotalVisibleMemorySize / 1024; $freeMB = [double]$os.FreePhysicalMemory / 1024; $usedMB = $totMB - $freeMB
    $out.RamTotalGB = [Math]::Round($totMB / 1024, 1); $out.RamUsedGB = [Math]::Round($usedMB / 1024, 1)
    if ($totMB -gt 0) { $out.RamPct = [int](100 * $usedMB / $totMB) }
} catch { $errs += ('ram: ' + $_.Exception.Message) }
if ($heavy) { try { $disk = Get-CimInstance Win32_PerfFormattedData_PerfDisk_PhysicalDisk -Filter "Name='_Total'" -ErrorAction Stop | Select-Object -First 1; if ($disk) { $out.Disk = ("disk r {0:N1} w {1:N1} MB/s" -f ([double]$disk.DiskReadBytesPerSec / 1MB), ([double]$disk.DiskWriteBytesPerSec / 1MB)) } } catch { $errs += ('disk: ' + $_.Exception.Message) } }
if ($heavy) { try { $nics = Get-CimInstance Win32_PerfFormattedData_Tcpip_NetworkInterface -ErrorAction Stop | Where-Object { $_.Name -notmatch 'Loopback|isatap|Teredo|Pseudo' }; $rx = 0.0; $tx = 0.0; foreach ($n in @($nics)) { $rx += [double]$n.BytesReceivedPersec; $tx += [double]$n.BytesSentPersec }; $out.Net = ("net dn {0:N1} up {1:N1} MB/s" -f ($rx / 1MB), ($tx / 1MB)) } catch { $errs += ('net: ' + $_.Exception.Message) } }
if ($heavy) { try { $procs = @(Get-Process -ErrorAction SilentlyContinue | Sort-Object WS -Descending | Select-Object -First 5); $out.Top = @($procs | ForEach-Object { [pscustomobject]@{ Name = $_.ProcessName; WS = ('{0:N0} MB' -f ($_.WS / 1MB)) } }) } catch { } }
$out.Err = ($errs -join ' | ')
$out
'@
function Get-MonSnapshot([bool]$Heavy = $true) {
    try { return (@(& ([scriptblock]::Create($script:MonSnapSrc)) $Heavy) | Select-Object -Last 1) } catch { return $null }
}
function Start-MonJob([bool]$heavy) {
    try {
        if (-not $script:MonRS) {
            $script:MonRS = [runspacefactory]::CreateRunspace()
            $script:MonRS.Open()
        }
        $ps = [powershell]::Create()
        $ps.Runspace = $script:MonRS
        [void]$ps.AddScript($script:MonSnapSrc).AddArgument($heavy)
        $h = $ps.BeginInvoke()
        return @{ PS = $ps; H = $h; Heavy = $heavy; T0 = [DateTime]::UtcNow }
    } catch { return $null }
}
function Stop-HomeMonitor {
    # window closed: no timer may keep firing into a dead UI, no runspace may stay open
    $script:MonClosed = $true
    foreach ($t in @($script:MonTimer, $script:MonKick)) { try { if ($t) { $t.Stop() } } catch { } }
    $job = $script:MonJob; $script:MonJob = $null
    if ($job) { try { [void]$job.PS.BeginStop($null, $null) } catch { } }
    try { if ($script:MonRS) { $script:MonRS.Dispose() } } catch { }
    $script:MonRS = $null
    try { if ($script:FreeMemRun -and $script:FreeMemRun.Tm) { $script:FreeMemRun.Tm.Stop() } } catch { }
}
function Write-MonErrOnce([string]$what) {
    if ($script:MonErrLogged -or -not $what) { return }
    $script:MonErrLogged = $true
    if ($what.Length -gt 160) { $what = $what.Substring(0, 160) + '...' }
    try { Write-StLog ('Home monitor: some readings are unavailable on this PC (' + $what + '). Shown as --.') '#FBBF24' } catch { }
}
function Apply-MonSnapshot($s) {
    if (-not $s) { return }
    try {
        if ($script:MonCpu) { $script:MonCpu.Text = ("CPU {0}%" -f $(if ($s.CPU -ge 0) { $s.CPU } else { '--' })) }
        if ($script:MonRam) { $script:MonRam.Text = $(if ($s.RamTotalGB -gt 0) { "RAM {0} / {1} GB ({2}%)" -f $s.RamUsedGB, $s.RamTotalGB, $s.RamPct } else { 'RAM --' }) }
        if ($script:MonDisk -and $s.Disk) { $script:MonDisk.Text = $s.Disk }
        if ($script:MonNet -and $s.Net) { $script:MonNet.Text = $s.Net }
        if ($script:MonTop -and @($s.Top).Count) {
            $parts = @($s.Top | ForEach-Object { $_.Name + ' (' + $_.WS + ')' })
            $script:MonTop.Text = ('Top memory: ' + ($parts -join ', '))
        }
        if ($s.Err) { Write-MonErrOnce ([string]$s.Err) }
    } catch { }
}
function Update-HomeMonitor {
    if ($script:MonPaused -or $script:MonClosed) { return }
    try { $pg = Get-Control 'pageHome'; if ($script:MonTick -gt 0 -and $pg -and $pg.Visibility -ne 'Visible') { return } } catch { }
    # minimised / hidden window: nobody can see the numbers, do not spend CIM queries on them
    try { if ($script:MonTick -gt 0 -and $window -and ([string]$window.WindowState -eq 'Minimized' -or -not $window.IsVisible)) { return } } catch { }
    if ($script:MonJob) {
        $job = $script:MonJob
        $state = 'Running'
        try { $state = [string]$job.PS.InvocationStateInfo.State } catch { }
        if ($state -eq 'Completed') {
            $script:MonJob = $null
            try { $res = @($job.PS.EndInvoke($job.H)) | Select-Object -Last 1; if ($res) { Apply-MonSnapshot $res } } catch { }
            try { $job.PS.Dispose() } catch { }
        } elseif ($state -eq 'Failed' -or $state -eq 'Stopped') {
            $script:MonJob = $null
            try { Write-MonErrOnce ([string]$job.PS.InvocationStateInfo.Reason.Message) } catch { }
            try { $job.PS.Dispose() } catch { }
        } elseif (([DateTime]::UtcNow - $job.T0).TotalSeconds -gt 30) {
            # WMI hung (broken repository / overloaded service): abandon this probe, try again next tick
            $script:MonJob = $null
            try { [void]$job.PS.BeginStop($null, $null) } catch { }
            # the stuck pipeline still owns that runspace: start the next probe in a fresh one
            $old = $script:MonRS; $script:MonRS = $null
            try { if ($old) { $old.CloseAsync() } } catch { }
            Write-MonErrOnce 'WMI did not answer within 30 s'
            return
        } else { return }
    }
    $script:MonTick = [int]$script:MonTick + 1
    $heavy = (($script:MonTick % 3) -eq 1)
    $script:MonJob = Start-MonJob $heavy
    if (-not $script:MonJob) {
        try { Apply-MonSnapshot (Get-MonSnapshot -Heavy $heavy) } catch { }
    }
}

function Invoke-FreeMemory {
    if (Test-Busy) { try { if ($script:MonClean) { $script:MonClean.Text = 'Free memory: another operation is running - try again in a moment.' } } catch { }; return }
    $msg = 'Trim the working sets of the top memory-heavy user apps? This asks Windows to page out unused memory. Apps keep running but may hitch for a moment.' + [Environment]::NewLine + [Environment]::NewLine + 'Do not run while gaming.'
    Show-Confirm 'Free memory' $msg { Invoke-FreeMemoryCore }
}

$script:FreeMemRun = $null
function Invoke-FreeMemoryCore {
    if (-not ('StMon.Psapi' -as [type])) {
        try { Add-Type -MemberDefinition '[DllImport("psapi.dll")] public static extern bool EmptyWorkingSet(IntPtr hProcess);' -Name Psapi -Namespace StMon -ErrorAction Stop } catch { }
    }
    # re-check: something may have started while the confirm dialog was open
    if (Test-Busy) { try { if ($script:MonClean) { $script:MonClean.Text = 'Free memory: another operation is running - try again in a moment.' } } catch { }; return }
    Enter-Busy 'Freeing memory'
    $started = $false
    try {
        $freeBefore = 0.0
        try { $freeBefore = [double](Get-CimInstance Win32_OperatingSystem -ErrorAction Stop).FreePhysicalMemory } catch { }
        $self = $PID
        $excl = '^(System|Registry|Idle|Memory Compression|csrss|wininit|services|lsass|smss|winlogon|dwm|audiodg)$'
        $targets = @(Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.Id -ne $self -and $_.ProcessName -notmatch $excl } | Sort-Object WS -Descending | Select-Object -First 15)
        $n = 0
        foreach ($p in $targets) {
            # protected / other-user processes refuse the handle: skipped, and every handle is released
            try { if ([StMon.Psapi]::EmptyWorkingSet($p.Handle)) { $n++ } } catch { } finally { try { $p.Dispose() } catch { } }
        }
        # Measure on a timer so the window never blocks for the settle delay.
        $script:FreeMemRun = @{ Before = $freeBefore; N = $n; Tm = $null }
        $tm = New-Object System.Windows.Threading.DispatcherTimer
        $tm.Interval = [TimeSpan]::FromMilliseconds(1300)
        $script:FreeMemRun.Tm = $tm
        $tm.Add_Tick({
            $r = $script:FreeMemRun
            if (-not $r) { try { $this.Stop() } catch { }; return }
            try { $r.Tm.Stop() } catch { }
            $script:FreeMemRun = $null
            try {
                $freeAfter = $r.Before
                try { $freeAfter = [double](Get-CimInstance Win32_OperatingSystem -ErrorAction Stop).FreePhysicalMemory } catch { }
                $freedKB = [int64][Math]::Max(0, ($freeAfter - $r.Before))
                $freedBytes = $freedKB * 1024
                $msg = $(if ($r.N -gt 0) { "Free memory: trimmed {0} process(es), freed {1}." -f $r.N, (& $script:Storage.FormatSize $freedBytes) } else { 'Free memory: no app could be trimmed (needs administrator rights).' })
                try { Write-StLog $msg } catch { }
                try { if ($script:MonClean) { $script:MonClean.Text = $msg } } catch { }
                try { Add-HistoryRecord 'Free memory trim' $r.N $freedBytes 'completed' } catch { }
                Update-HomeMonitor
            } catch { } finally { Exit-Busy }
        })
        $tm.Start()
        $started = $true
    } finally {
        if (-not $started) { $script:FreeMemRun = $null; Exit-Busy }
    }
}

function Invoke-MemoryCleaner {
    if (Test-Busy) { try { if ($script:MonClean) { $script:MonClean.Text = 'Memory cleaner: another operation is running - try again in a moment.' } } catch { }; return }
    $msg = 'Run the full memory clean now?' + [Environment]::NewLine + [Environment]::NewLine + 'Flushes the standby list, trims working sets, clears the system file cache and modified pages. Apps stay open; cached files reload on next use. Do not run while gaming.'
    Show-Confirm 'Memory cleaner' $msg { Invoke-MemoryCleanerCore }
}

function Invoke-MemoryCleanerCore {
    if (Test-Busy) { try { if ($script:MonClean) { $script:MonClean.Text = 'Memory cleaner: another operation is running - try again in a moment.' } } catch { }; return }
    Enter-Busy 'Memory cleaner'
    try {
        try { if ($script:MonClean) { $script:MonClean.Text = 'Memory cleaner: working...' } } catch { }
        try { Flush-UI } catch { }
        $r = $null
        try { $r = Invoke-MemClean -Modes @('Standby','Modified','FileCache','WorkingSet') } catch { $r = @{ Ok = $false; Note = $_.Exception.Message } }
        if ($r -and $r.Ok) {
            $fr = [int64]$r.FreedMB
            if ($fr -lt 0) { $fr = 0 }
            $freedTxt = '?'
            try { $freedTxt = & $script:Storage.FormatSize ($fr * 1MB) } catch { }
            $tail = $(if ($r.Note) { ' - ' + $r.Note } else { '' })
            try { Write-StLog ("Memory cleaner: freed {0} (available now {1} MB){2}." -f $freedTxt, $r.AvailMB, $tail) } catch { }
            try { Add-HistoryRecord 'Memory clean' 0 ($fr * 1MB) 'completed' } catch { }
            try { if ($script:MonClean) { $script:MonClean.Text = ("Memory cleaner: freed {0}" -f $freedTxt) + $(if ($r.Note) { ' (some steps need admin)' } else { '' }) } } catch { }
        } else {
            $why = $(if ($r -and $r.Note) { [string]$r.Note } else { 'engine unavailable' })
            try { Write-StLog ('Memory cleaner: nothing was cleaned - ' + $why) '#FBBF24' } catch { }
            try { if ($script:MonClean) { $script:MonClean.Text = $(if ($why -like '*administrator*') { 'Memory cleaner: needs administrator rights' } else { 'Memory cleaner: ' + $why }) } } catch { }
        }
        try { Update-HomeMonitor } catch { }
    } finally { Exit-Busy }
}

function New-MonTile($tb) {
    $bd = New-Object System.Windows.Controls.Border
    $bd.Background = Br '08080A'; $bd.BorderBrush = Br '1B1B20'; $bd.BorderThickness = '1'
    $bd.CornerRadius = '6'; $bd.Padding = '10,7'; $bd.Margin = '0,0,6,6'
    $tb.TextTrimming = 'CharacterEllipsis'; $tb.TextWrapping = 'NoWrap'
    $bd.Child = $tb
    return $bd
}
function Initialize-HomeMonitor {
    $pg = Get-Control 'pageHome'
    if (-not $pg) { return }
    # v6.6 UI: the monitor lives in its own side card (homeMonHost); older layouts fall back to the hero card
    $sp = Get-Control 'homeMonHost'
    if (-not $sp) {
        try { $hero = $pg.Children[0] } catch { return }
        if (-not $hero -or -not $hero.Child) { return }
        $sp = $hero.Child
    }
    if (-not ($sp -is [System.Windows.Controls.Panel])) { return }
    $mon = New-Object System.Windows.Controls.StackPanel
    $grid = New-Object System.Windows.Controls.Primitives.UniformGrid
    $grid.Columns = 2; $grid.Margin = '0,2,-6,0'
    $script:MonCpu = New-StText 'CPU --' 12.5 'EEF1FC' 'SemiBold'
    $script:MonRam = New-StText 'RAM --' 12.5 'EEF1FC' 'SemiBold'
    $script:MonDisk = New-StText 'Disk --' 12.5 'CDD4EE'
    $script:MonNet = New-StText 'Net --' 12.5 'CDD4EE'
    foreach ($tb in @($script:MonCpu, $script:MonRam, $script:MonDisk, $script:MonNet)) { $grid.Children.Add((New-MonTile $tb)) | Out-Null }
    $mon.Children.Add($grid) | Out-Null
    $script:MonTop = New-StText 'Top memory: measuring...' 11.5 '6F7590'; $script:MonTop.Margin = '0,6,0,0'
    $script:MonTop.TextTrimming = 'CharacterEllipsis'; $script:MonTop.TextWrapping = 'NoWrap'
    $mon.Children.Add($script:MonTop) | Out-Null
    $row2 = New-Object System.Windows.Controls.WrapPanel
    $row2.Margin = '0,12,0,0'
    $bClean = New-StButton 'Optimize memory'
    $bClean.ToolTip = 'Trim standby lists and working sets (safe, nothing closes)'
    $bFree = New-StButton 'Free memory'
    $bFree.Margin = '6,0,0,0'
    $bPause = New-StButton 'Pause'
    $bPause.Margin = '6,0,0,0'; $bPause.ToolTip = 'Pause / resume the live readings'
    $row2.Children.Add($bClean) | Out-Null
    $row2.Children.Add($bFree) | Out-Null
    $row2.Children.Add($bPause) | Out-Null
    $mon.Children.Add($row2) | Out-Null
    $script:MonClean = New-StText 'Memory cleaner: ready' 11.5 '6F7590'
    $script:MonClean.Margin = '0,6,0,0'
    $mon.Children.Add($script:MonClean) | Out-Null
    $sep = New-Object System.Windows.Controls.Border
    $sep.Height = 1; $sep.Background = Br '1B1B20'; $sep.Margin = '0,12,0,12'
    $mon.Children.Add($sep) | Out-Null
    $row4 = New-Object System.Windows.Controls.DockPanel
    $bStartup = New-StButton 'Disable startup apps'
    $bStartup.Margin = '10,0,0,0'; $bStartup.VerticalAlignment = 'Center'
    $bStartup.ToolTip = 'Disable every startup app in one go - entries are stashed and reversible'
    [System.Windows.Controls.DockPanel]::SetDock($bStartup, 'Right')
    $row4.Children.Add($bStartup) | Out-Null
    $script:MonStartup = New-StText 'Startup apps slow every boot. Turn them all off in one click.' 11.5 '878DAB'
    $script:MonStartup.VerticalAlignment = 'Center'
    $row4.Children.Add($script:MonStartup) | Out-Null
    $mon.Children.Add($row4) | Out-Null
    $bClean.Add_Click({ Invoke-MemoryCleaner })
    $sp.Children.Add($mon) | Out-Null
    $bFree.Add_Click({ Invoke-FreeMemory })
    $bStartup.Add_Click({
        try { $script:MonStartup.Text = 'Startup sweep started - entries are stashed and reversible.' } catch { }
        Start-DisableAllStartupFlow
    })
    $bPause.Add_Click({
        $script:MonPaused = -not $script:MonPaused
        $this.Content = $(if ($script:MonPaused) { 'Resume' } else { 'Pause' })
        if (-not $script:MonPaused) { Update-HomeMonitor }
    })
    # first reading lands ~1 s after start instead of on the first 4 s tick
    try {
        $script:MonKick = New-Object System.Windows.Threading.DispatcherTimer
        $script:MonKick.Interval = [TimeSpan]::FromMilliseconds(900)
        $script:MonKick.Add_Tick({ try { $script:MonKick.Stop() } catch { }; Update-HomeMonitor })
        $script:MonKick.Start()
    } catch { }
    if (-not $script:MonTimer) {
        $script:MonTimer = New-Object System.Windows.Threading.DispatcherTimer
        $script:MonTimer.Interval = [TimeSpan]::FromSeconds(4)
        $script:MonTimer.Add_Tick({ try { Update-HomeMonitor } catch { } })
        $script:MonTimer.Start()
        try { $window.Add_Closed({ Stop-HomeMonitor }) } catch { }
    }
    Update-HomeMonitor
}
