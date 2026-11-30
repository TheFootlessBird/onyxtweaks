# ONYX NETWORK TOOLS
# Network Fixer (Quick Wi-Fi fix, Rescan & repair, Bounce adapters, Deep reset) lives here. The steps for
# Network Cleaner, Network Optimiser, DHCP refresh, TCP reset and the DNS tools are in modules\network-pro.ps1
# (loaded into $script:NetPro by Optimiser.ps1).
# All long runs use the paced runner, all disruptive actions ask for confirmation, everything logs to the
# log page + history.

$script:NetProPending = $null
$script:NetStatus = $null
$script:NetBuilt = $false
$script:NetSteps = $null
# Step kinds understood by the paced runner (one step per tick, the UI thread never waits on a tool):
#   @{ N = name; F = { ... } }          quick in-process step; return 'SKIP: why' when it does not apply
#   @{ N = name; C = 'command'; T = s }  command line run by a hidden cmd.exe in the background (timeout T, default 90 s)
#   @{ N = name; S = 'ServiceName' }     restart a service (dependents too) in the background, then verify it is running
#   @{ N = name; W = ms }                non-blocking pause
$script:NetBounced = @()
$script:NetClosedHooked = $false
function Get-NetSysDir {
    $d = ''
    try { $d = [Environment]::SystemDirectory } catch { }
    if (-not $d -and $env:SystemRoot) { $d = Join-Path $env:SystemRoot 'System32' }
    return $d
}
function Start-NetProcess([string]$cmdLine) {
    $sys = Get-NetSysDir
    $exe = $env:ComSpec
    if (-not $exe -or -not (Test-Path -LiteralPath $exe -PathType Leaf)) { $exe = $(if ($sys) { Join-Path $sys 'cmd.exe' } else { 'cmd.exe' }) }
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $exe
    $psi.Arguments = '/d /s /c "' + $cmdLine + '"'
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    if ($sys -and (Test-Path -LiteralPath $sys)) { $psi.WorkingDirectory = $sys }
    return [System.Diagnostics.Process]::Start($psi)
}
function Get-NetServiceCommand([string]$name) {
    # 'sc stop X & sc start X' does not wait for STOP_PENDING, so the start failed and left the service
    # stopped (no Wi-Fi until reboot). net stop waits; /y also stops dependents, which are restarted after.
    $svc = $null
    try { $svc = Get-Service -Name $name -ErrorAction Stop } catch { }
    if (-not $svc) { return @{ Skip = ('service ' + $name + ' is not installed on this PC') } }
    $stt = ''
    try { $stt = [string]$svc.StartType } catch { }
    if ($stt -eq 'Disabled') { return @{ Skip = ('service ' + $name + ' is disabled on this PC - left alone') } }
    $netExe = 'net'
    $sys = Get-NetSysDir
    if ($sys -and (Test-Path -LiteralPath (Join-Path $sys 'net.exe'))) { $netExe = '"' + (Join-Path $sys 'net.exe') + '"' }
    $deps = @()
    try { $deps = @($svc.DependentServices | Where-Object { [string]$_.Status -eq 'Running' } | ForEach-Object { [string]$_.ServiceName }) } catch { }
    if ([array]::IndexOf($deps, $name) -ge 0) { $deps = @($deps | Where-Object { $_ -ne $name }) }
    $cmd = ''
    if ([string]$svc.Status -ne 'Stopped') { $cmd = $netExe + ' stop "' + $svc.ServiceName + '" /y >nul 2>&1 & ' }
    $cmd += $netExe + ' start "' + $svc.ServiceName + '" >nul 2>&1'
    [array]::Reverse($deps)
    foreach ($d in $deps) { $cmd += ' & ' + $netExe + ' start "' + $d + '" >nul 2>&1' }
    return @{ Cmd = $cmd; Name = $svc.ServiceName; Deps = $deps }
}
function Test-NetAdapterCmdlets {
    return [bool](Get-Command Get-NetAdapter -ErrorAction SilentlyContinue)
}
function Disable-NetBounce {
    if (-not (Test-NetAdapterCmdlets)) { throw 'the NetAdapter cmdlets are not available on this Windows edition - use Device Manager instead' }
    # only adapters that are enabled now: adapters the user switched off stay off afterwards
    $names = @(Get-NetAdapter -Physical -ErrorAction SilentlyContinue | Where-Object { [string]$_.Status -ne 'Disabled' -and $_.Name } | ForEach-Object { [string]$_.Name })
    if ($names.Count -eq 0) { return 'SKIP: no enabled Wi-Fi or Ethernet adapter found' }
    $done = @()
    foreach ($a in $names) {
        try { Disable-NetAdapter -Name ([System.Management.Automation.WildcardPattern]::Escape($a)) -Confirm:$false -ErrorAction Stop; $done += $a } catch { Write-StLog ('    could not disable ' + $a + ': ' + $_.Exception.Message) '#FBBF24' }
    }
    $script:NetBounced = @($done)
    if ($done.Count -eq 0) { throw 'no adapter could be disabled (needs administrator rights)' }
    Write-StLog ('    disabled: ' + ($done -join ', '))
}
function Enable-NetBounce {
    $names = @($script:NetBounced | Where-Object { $_ })
    if ($names.Count -eq 0) { return 'SKIP: no adapter was disabled' }
    $bad = @()
    foreach ($a in $names) {
        try { Enable-NetAdapter -Name ([System.Management.Automation.WildcardPattern]::Escape($a)) -Confirm:$false -ErrorAction Stop }
        catch { if (Get-NetAdapter -Name ([System.Management.Automation.WildcardPattern]::Escape($a)) -ErrorAction SilentlyContinue) { $bad += $a } }
    }
    $script:NetBounced = @($bad)
    if ($bad.Count) { throw ('could not re-enable ' + ($bad -join ', ') + ' - switch it back on in Settings > Network') }
}
function Register-NetClosed {
    if ($script:NetClosedHooked) { return }
    try {
        $window.Add_Closed({
            try { if ($script:NetSteps -and $script:NetSteps.Tm) { $script:NetSteps.Tm.Stop() } } catch { }
            # never leave adapters switched off because the window was closed between 'disable' and 'enable'
            try { if (@($script:NetBounced).Count) { Enable-NetBounce | Out-Null } } catch { }
        })
        $script:NetClosedHooked = $true
    } catch { }
}
function Complete-NetStep($r, [string]$kind, [string]$msg) {
    $st = $r.Cur
    $r.Cur = $null
    if ($r.Proc) { try { $r.Proc.Dispose() } catch { }; $r.Proc = $null }
    $nm = [string]$st.N
    if ($kind -eq 'ok') { $r.Ok++; Write-StLog ('  [OK] ' + $nm + $(if ($msg) { ' - ' + $msg } else { '' })) '#4ADE80' }
    elseif ($kind -eq 'skip') { $r.Skip++; Write-StLog ('  [SKIP] ' + $nm + ': ' + $msg) '#FBBF24' }
    else { $r.Fail++; Write-StLog ('  [FAIL] ' + $nm + ': ' + $msg) '#F87171' }
}
function Invoke-NetTick($r) {
    if ($r.Cur) {
        $st = $r.Cur
        $age = ([DateTime]::UtcNow - $r.T0).TotalMilliseconds
        if ($st.W) { if ($age -ge [double]$st.W) { Complete-NetStep $r 'ok' '' }; return }
        $p = $r.Proc
        $exited = $true
        try { $exited = $p.HasExited } catch { }
        if (-not $exited) {
            if ($age -lt $r.Limit) { return }
            # never kill it: a half-finished 'net stop' or 'ipconfig /release' is worse than letting it finish
            Complete-NetStep $r 'fail' ('still running after ' + [int]($r.Limit / 1000) + ' s - left to finish in the background')
            return
        }
        $code = 0
        try { $code = [int]$p.ExitCode } catch { }
        if ($st.S) {
            $now = ''
            try { $now = [string](Get-Service -Name $r.SvcName -ErrorAction Stop).Status } catch { }
            if ($now -eq 'Running' -or $now -eq 'StartPending') { Complete-NetStep $r 'ok' $(if (@($r.SvcDeps).Count) { 'dependents restarted: ' + (@($r.SvcDeps) -join ', ') } else { '' }) }
            elseif ($now) { Complete-NetStep $r 'fail' ('service is ' + $now + ' after the restart (needs administrator rights?)') }
            else { Complete-NetStep $r 'fail' 'service could not be queried' }
        } elseif ($code -eq 0) { Complete-NetStep $r 'ok' '' }
        else { Complete-NetStep $r 'skip' ('Windows returned code ' + $code + ' (not supported on this version, nothing to do, or needs administrator rights)') }
        return
    }
    if ($r.I -ge $r.List.Count) { return 'done' }
    $st = $r.List[$r.I]; $r.I++
    if (-not $st) { return }
    try { if ($script:NetStatus) { $script:NetStatus.Text = ('Working: ' + $st.N + ' ...') } } catch { }
    Write-StLog ('  -> ' + $st.N)
    $r.Cur = $st; $r.T0 = [DateTime]::UtcNow
    try {
        if ($st.W) { return }
        if ($st.S) {
            $sc = Get-NetServiceCommand ([string]$st.S)
            if ($sc.Skip) { Complete-NetStep $r 'skip' $sc.Skip; return }
            $r.SvcName = $sc.Name; $r.SvcDeps = $sc.Deps; $r.Limit = 60000
            $r.Proc = Start-NetProcess $sc.Cmd
            return
        }
        if ($st.C) {
            $r.Limit = $(if ($st.T) { [int]$st.T * 1000 } else { 90000 })
            $r.Proc = Start-NetProcess ([string]$st.C)
            return
        }
        $out = @(& $st.F)
        $last = $(if ($out.Count) { [string]$out[$out.Count - 1] } else { '' })
        if ($last -like 'SKIP:*') { Complete-NetStep $r 'skip' $last.Substring(5).Trim() }
        else { Complete-NetStep $r 'ok' '' }
    } catch {
        if ($r.Cur) { Complete-NetStep $r 'fail' $_.Exception.Message }
    }
}
function Start-NetPaced($steps, [string]$label) {
    if (Test-Busy) { try { if ($script:NetStatus) { $script:NetStatus.Text = 'Another operation is running - try again in a moment.' } } catch { }; return }
    $list = @($steps | Where-Object { $_ })
    if ($list.Count -eq 0) { return }
    Register-NetClosed
    Enter-Busy $label
    Write-StLog ("$label - running {0} step(s), UI stays live..." -f $list.Count)
    $script:NetSteps = @{ List = $list; I = 0; Ok = 0; Fail = 0; Skip = 0; Label = $label; Tm = $null; Cur = $null; Proc = $null; T0 = [DateTime]::UtcNow; Limit = 90000; SvcName = ''; SvcDeps = @() }
    $tm = New-Object System.Windows.Threading.DispatcherTimer
    $tm.Interval = [TimeSpan]::FromMilliseconds(60)
    $script:NetSteps.Tm = $tm
    $tm.Add_Tick({
        $r = $script:NetSteps
        if (-not $r) { try { $this.Stop() } catch { }; return }
        $fin = $false
        try { $fin = (@(Invoke-NetTick $r) -contains 'done') }
        catch { $fin = $true; try { Write-StLog ('  [FAIL] ' + $_.Exception.Message) '#F87171' } catch { } }
        if (-not $fin) { return }
        try { $r.Tm.Stop() } catch { }
        $script:NetSteps = $null
        try {
            $sum = ('{0} done: {1} ok, {2} failed' -f $r.Label, $r.Ok, $r.Fail) + $(if ($r.Skip) { ', ' + $r.Skip + ' skipped.' } else { '.' })
            try { if ($script:NetStatus) { $script:NetStatus.Text = $sum } } catch { }
            Write-StLog $sum $(if ($r.Fail) { '#FBBF24' } else { '#4ADE80' })
            try { Add-HistoryRecord $r.Label $r.Ok 0 'completed' } catch { }
        } finally { Exit-Busy }
    })
    $tm.Start()
}

# Cleaner / Optimiser / DHCP / TCP / DNS actions: the steps come from modules\network-pro.ps1 ($script:NetPro).
function Invoke-NetProAction([string]$id, [string]$what) {
    $a = $null
    try { if ($script:NetPro -and $script:NetPro.Actions) { $a = $script:NetPro.Actions[$id] } } catch { }
    if (-not $a) {
        try { if ($script:NetStatus) { $script:NetStatus.Text = ($what + ' is unavailable: modules\network-pro.ps1 is missing (antivirus?). Re-extract ONYX to restore it.') } } catch { }
        return
    }
    if ($a.Confirm) {
        $script:NetProPending = $a
        Show-Confirm ([string]$a.Title) ([string]$a.Confirm) { $p = $script:NetProPending; $script:NetProPending = $null; if ($p) { Start-NetPaced $p.Steps ([string]$p.Label) } }
    } else {
        Start-NetPaced $a.Steps ([string]$a.Label)
    }
}
function Get-NetFixerQuickSteps {
    return @(
        @{ N = 'Restart WLAN AutoConfig service'; S = 'WlanSvc' },
        @{ N = 'Restart Network Location Awareness (NlaSvc)'; S = 'NlaSvc' },
        @{ N = 'Restart Network List Service (netprofm)'; S = 'netprofm' },
        @{ N = 'Restart DHCP client (Dhcp)'; S = 'Dhcp' },
        @{ N = 'Re-scan wireless networks'; C = 'netsh wlan show interfaces >nul 2>&1'; T = 30 },
        @{ N = 'Report wireless interfaces'; F = {
                if (-not (Get-Service -Name WlanSvc -ErrorAction SilentlyContinue)) { return 'SKIP: no Wi-Fi service on this PC (wired-only or Server edition)' }
                $o = cmd /c "netsh wlan show interfaces 2>&1"
                foreach ($l in @($o)) { if ("$l".Trim()) { Write-StLog ("    " + "$l".Trim()) } } } }
    )
}
function Get-NetFixerStackSteps {
    return @(
        @{ N = 'Reset Winsock catalog'; C = 'netsh winsock reset >nul 2>&1'; T = 60 },
        @{ N = 'Reset IPv4 stack'; C = 'netsh int ip reset >nul 2>&1'; T = 60 },
        @{ N = 'Reset IPv6 stack'; C = 'netsh int ipv6 reset >nul 2>&1'; T = 60 },
        @{ N = 'Release DHCP lease'; C = 'ipconfig /release >nul 2>&1'; T = 60 },
        @{ N = 'Renew DHCP lease'; C = 'ipconfig /renew >nul 2>&1'; T = 120 },
        @{ N = 'Flush DNS cache'; C = 'ipconfig /flushdns >nul 2>&1'; T = 30 },
        @{ N = 'Mark: REBOOT required for full effect'; F = { Write-StLog 'Network stack reset - please reboot to finish.' '#FBBF24' } }
    )
}
function Get-NetFixerRescanSteps {
    return @(
        @{ N = 'Re-scan Plug & Play devices'; C = 'pnputil /scan-devices >nul 2>&1'; T = 120 },
        @{ N = 'List problem network devices'; F = {
                if (-not (Get-Command Get-PnpDevice -ErrorAction SilentlyContinue)) { return 'SKIP: Get-PnpDevice is not available on this Windows edition - check Device Manager' }
                $bad = @(Get-PnpDevice -PresentOnly -ErrorAction SilentlyContinue | Where-Object { $_.Status -ne 'OK' -and $_.Class -in @('Net','SCSIAdapter','USB','System') })
                if ($bad.Count -eq 0) { Write-StLog '    No problem devices found.' '#4ADE80' }
                foreach ($d in $bad) { Write-StLog ('    [' + $d.Status + '] ' + $d.FriendlyName) '#FBBF24' }
                # only network adapters are power-cycled: bouncing a PCI bridge / USB root in error can take other devices down with it
                $errs = @($bad | Where-Object { $_.Status -eq 'Error' -and $_.Class -eq 'Net' -and "$($_.InstanceId)" -like 'PCI*' })
                foreach ($e in $errs) {
                    try { Disable-PnpDevice -InstanceId $e.InstanceId -Confirm:$false -ErrorAction Stop } catch { Write-StLog ('    could not restart ' + $e.FriendlyName + ': ' + $_.Exception.Message) '#FBBF24'; continue }
                    $en = $false
                    for ($k = 0; $k -lt 2 -and -not $en; $k++) { try { Enable-PnpDevice -InstanceId $e.InstanceId -Confirm:$false -ErrorAction Stop; $en = $true } catch { } }
                    if ($en) { Write-StLog ('    restarted: ' + $e.FriendlyName) '#4ADE80' } else { Write-StLog ('    ' + $e.FriendlyName + ' is disabled and could not be re-enabled - enable it in Device Manager') '#F87171' }
                }
            } }
    )
}

function Build-NetworkPage {
    if ($script:NetBuilt) { return }
    $pgHost = Get-Control 'pageNet'
    if (-not $pgHost) { return }
    $script:NetBuilt = $true
    $scv = New-Object System.Windows.Controls.ScrollViewer
    $scv.VerticalScrollBarVisibility = 'Auto'
    $scv.HorizontalScrollBarVisibility = 'Disabled'
    $sp = New-Object System.Windows.Controls.StackPanel
    $sp.Margin = '0,0,0,8'
    $scv.Content = $sp
    $pgHost.Children.Add($scv) | Out-Null

    $t = New-Object System.Windows.Controls.TextBlock
    $t.Text = 'Network'; try { $t.Style = $window.Resources['PageTitle'] } catch { $t.FontSize = '22'; $t.Foreground = Br 'EEF1FC' }
    $sp.Children.Add($t) | Out-Null
    $t2 = New-Object System.Windows.Controls.TextBlock
    $t2.Text = 'Clean, tune and repair your connection - caches, the TCP stack and stuck adapters.'
    try { $t2.Style = $window.Resources['PageSub'] } catch { $t2.FontSize = '12.5'; $t2.Foreground = Br '878DAB' }
    $sp.Children.Add($t2) | Out-Null
    $script:NetStatus = New-Object System.Windows.Controls.TextBlock
    $script:NetStatus.Text = 'Ready - nothing has been changed yet.'; $script:NetStatus.FontSize = '12'; $script:NetStatus.Foreground = Br '6F7590'; $script:NetStatus.Margin = '0,8,0,14'
    $sp.Children.Add($script:NetStatus) | Out-Null

    $card1 = New-Object System.Windows.Controls.Border
    try { $card1.Style = $window.Resources['Card'] } catch { }
    $card1.Padding = '16'; $card1.Margin = '0,0,0,12'
    $c1 = New-Object System.Windows.Controls.StackPanel
    $h1 = New-Object System.Windows.Controls.TextBlock
    $h1.Text = 'Network Cleaner'; $h1.FontSize = '16'; $h1.FontWeight = 'Bold'; $h1.Foreground = Br 'EEF1FC'
    $c1.Children.Add($h1) | Out-Null
    $d1 = New-Object System.Windows.Controls.TextBlock
    $d1.Text = 'Flushes the DNS cache, clears ARP and NetBIOS caches, re-registers this PC with DNS and removes hijacked WinHTTP proxies. Non-disruptive - safe to run any time the net feels stale.'
    $d1.FontSize = '12'; $d1.Foreground = Br '878DAB'; $d1.TextWrapping = 'Wrap'; $d1.Margin = '0,6,0,10'
    $c1.Children.Add($d1) | Out-Null
    $r1 = New-Object System.Windows.Controls.WrapPanel; $r1.Orientation = 'Horizontal'
    $b1 = New-StButton 'Run Network Cleaner'
    try { $b1.Style = $window.Resources['AccentBtn'] } catch { }
    $r1.Children.Add($b1) | Out-Null
    $b1b = New-StButton 'Refresh DHCP lease'
    $b1b.Margin = '10,0,0,0'
    $r1.Children.Add($b1b) | Out-Null
    $c1.Children.Add($r1) | Out-Null
    $card1.Child = $c1
    $wrap1 = New-Object System.Windows.Controls.Grid
    $wrap1.Children.Add($card1) | Out-Null
    $sp.Children.Add($wrap1) | Out-Null

    $card2 = New-Object System.Windows.Controls.Border
    try { $card2.Style = $window.Resources['Card'] } catch { }
    $card2.Padding = '16'; $card2.Margin = '0,0,0,12'
    $c2 = New-Object System.Windows.Controls.StackPanel
    $h2 = New-Object System.Windows.Controls.TextBlock
    $h2.Text = 'Network Optimiser'; $h2.FontSize = '16'; $h2.FontWeight = 'Bold'; $h2.Foreground = Br 'EEF1FC'
    $c2.Children.Add($h2) | Out-Null
    $d2 = New-Object System.Windows.Controls.TextBlock
    $d2.Text = 'Applies a tuned TCP/IP profile (TCP Optimiser style): autotuning, RSS, SACK, timestamps, no heuristics and a lower-latency RSC setting. Reset returns everything to Windows defaults. DNS buttons switch this PC to fast public resolvers.'
    $d2.FontSize = '12'; $d2.Foreground = Br '878DAB'; $d2.TextWrapping = 'Wrap'; $d2.Margin = '0,6,0,10'
    $c2.Children.Add($d2) | Out-Null
    $r2 = New-Object System.Windows.Controls.WrapPanel; $r2.Orientation = 'Horizontal'
    $b2 = New-StButton 'Apply optimal TCP profile'
    try { $b2.Style = $window.Resources['AccentBtn'] } catch { }
    $r2.Children.Add($b2) | Out-Null
    $b2b = New-StButton 'Reset TCP (Windows defaults)'; $b2b.Margin = '10,0,0,0'
    $r2.Children.Add($b2b) | Out-Null
    $b2c = New-StButton 'DNS: Cloudflare 1.1.1.1'; $b2c.Margin = '10,0,0,0'
    $r2.Children.Add($b2c) | Out-Null
    $b2d = New-StButton 'DNS: Quad9'; $b2d.Margin = '10,0,0,0'
    $r2.Children.Add($b2d) | Out-Null
    $b2e = New-StButton 'DNS: automatic'; $b2e.Margin = '10,0,0,0'
    $r2.Children.Add($b2e) | Out-Null
    $c2.Children.Add($r2) | Out-Null
    $card2.Child = $c2
    $wrap2 = New-Object System.Windows.Controls.Grid
    $wrap2.Children.Add($card2) | Out-Null
    $sp.Children.Add($wrap2) | Out-Null

    $card3 = New-Object System.Windows.Controls.Border
    try { $card3.Style = $window.Resources['Card'] } catch { }
    $card3.Padding = '16'; $card3.Margin = '0,0,0,12'
    $c3 = New-Object System.Windows.Controls.StackPanel
    $h3 = New-Object System.Windows.Controls.TextBlock
    $h3.Text = 'Network Fixer'; $h3.FontSize = '16'; $h3.FontWeight = 'Bold'; $h3.Foreground = Br 'EEF1FC'
    $c3.Children.Add($h3) | Out-Null
    $d3 = New-Object System.Windows.Controls.TextBlock
    $d3.Text = 'Repairs broken connections: Wi-Fi missing from the tray, adapters stuck, devices in error. Quick fix restarts the related services; Rescan re-detects hardware; the stack reset fixes deep corruption (reboot required).'
    $d3.FontSize = '12'; $d3.Foreground = Br '878DAB'; $d3.TextWrapping = 'Wrap'; $d3.Margin = '0,6,0,10'
    $c3.Children.Add($d3) | Out-Null
    $r3 = New-Object System.Windows.Controls.WrapPanel; $r3.Orientation = 'Horizontal'
    $b3 = New-StButton 'Quick Wi-Fi fix'
    try { $b3.Style = $window.Resources['AccentBtn'] } catch { }
    $r3.Children.Add($b3) | Out-Null
    $b3b = New-StButton 'Rescan & repair devices'; $b3b.Margin = '10,0,0,0'
    $r3.Children.Add($b3b) | Out-Null
    $b3c = New-StButton 'Bounce all adapters'; $b3c.Margin = '10,0,0,0'
    $r3.Children.Add($b3c) | Out-Null
    $b3d = New-StButton 'Deep reset (winsock + IP)'; $b3d.Margin = '10,0,0,0'
    $r3.Children.Add($b3d) | Out-Null
    $c3.Children.Add($r3) | Out-Null
    $card3.Child = $c3
    $sp.Children.Add($card3) | Out-Null

    $b1.Add_Click({ Invoke-NetProAction 'cleaner' 'Network Cleaner' })
    $b1b.Add_Click({ Invoke-NetProAction 'dhcp' 'DHCP refresh' })
    $b2.Add_Click({ Invoke-NetProAction 'optimiser' 'Network Optimiser' })
    $b2b.Add_Click({ Invoke-NetProAction 'tcpreset' 'TCP reset' })
    $b2c.Add_Click({ Invoke-NetProAction 'dns-cf' 'DNS tools' })
    $b2d.Add_Click({ Invoke-NetProAction 'dns-q9' 'DNS tools' })
    $b2e.Add_Click({ Invoke-NetProAction 'dns-auto' 'DNS tools' })
    $b3.Add_Click({ Start-NetPaced (Get-NetFixerQuickSteps) 'Quick Wi-Fi fix' })
    $b3b.Add_Click({ Start-NetPaced (Get-NetFixerRescanSteps) 'Rescan & repair' })
    $b3c.Add_Click({
        Show-Confirm 'Bounce all adapters' 'Disable and re-enable every network adapter? The connection drops for a few seconds.' {
            Start-NetPaced @(
                @{ N = 'Disable connected network adapters'; F = { Disable-NetBounce } },
                @{ N = 'Wait for adapters to settle'; W = 3000 },
                @{ N = 'Re-enable those network adapters'; F = { Enable-NetBounce } },
                @{ N = 'Restart DHCP client'; S = 'Dhcp' }
            ) 'Adapter bounce'
        }
    })
    $b3d.Add_Click({
        Show-Confirm 'Deep network reset' 'Resets Winsock, IPv4 and IPv6 stacks, then renews the DHCP lease. A reboot is required afterwards. Continue?' { Start-NetPaced (Get-NetFixerStackSteps) 'Deep network reset' }
    })

    try { Start-EntranceAnim @($wrap1, $wrap2, $card3) 90 380 16 } catch { }
}
