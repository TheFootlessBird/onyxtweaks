# ONYX module: network-pro (Network Cleaner, Network Optimiser, DHCP refresh, TCP reset, DNS tools).
# Returns @{ SetDns; Actions } used by Invoke-NetProAction in modules\network.ps1. Steps use the paced
# runner's step kinds (N = name; F = in-process step; C = hidden command line, T = timeout s; S = service; W = pause).
$setDns = {
    param($servers)
    if (-not (Get-Command Get-NetAdapter -ErrorAction SilentlyContinue)) { throw 'the NetAdapter cmdlets are not available on this Windows edition' }
    # physical Wi-Fi/Ethernet only: VPN, Hyper-V, VirtualBox and other virtual adapters are left alone
    $ads = @(Get-NetAdapter -Physical -ErrorAction SilentlyContinue | Where-Object { [string]$_.Status -eq 'Up' -and $_.Name })
    if ($ads.Count -eq 0) { throw 'no connected Wi-Fi or Ethernet adapter found - nothing was changed' }
    if (-not (Get-Command Set-DnsClientServerAddress -ErrorAction SilentlyContinue)) { throw 'Set-DnsClientServerAddress is not available on this Windows edition' }
    $ok = @(); $bad = @()
    foreach ($a in $ads) {
        try {
            if ($servers) { Set-DnsClientServerAddress -InterfaceIndex $a.ifIndex -ServerAddresses $servers -ErrorAction Stop }
            else { Set-DnsClientServerAddress -InterfaceIndex $a.ifIndex -ResetServerAddresses -ErrorAction Stop }
            $ok += [string]$a.Name
        } catch { $bad += ([string]$a.Name + ' (' + $_.Exception.Message + ')') }
    }
    if ($ok.Count) { Write-StLog ('    updated: ' + ($ok -join ', ')) }
    if ($bad.Count) { Write-StLog ('    not changed: ' + ($bad -join '; ')) '#FBBF24' }
    if ($ok.Count -eq 0) { throw 'no adapter accepted the change' }
}
@{
    SetDns = $setDns
    Actions = @{
        'cleaner' = @{ Label = 'Network Cleaner'; Steps = @(
            @{ N = 'Flush DNS cache (ipconfig /flushdns)'; C = 'ipconfig /flushdns >nul 2>&1'; T = 30 },
            @{ N = 'Clear resolver cache (Clear-DnsClientCache)'; F = { if (-not (Get-Command Clear-DnsClientCache -ErrorAction SilentlyContinue)) { return 'SKIP: Clear-DnsClientCache is not available on this Windows edition (flushdns above did the job)' }; Clear-DnsClientCache -ErrorAction Stop } },
            @{ N = 'Clear ARP cache'; C = 'netsh interface ip delete arpcache >nul 2>&1'; T = 30 },
            @{ N = 'Clear NetBIOS name cache (nbtstat -R)'; C = 'nbtstat -R >nul 2>&1'; T = 30 },
            @{ N = 'Re-register DNS names (ipconfig /registerdns)'; C = 'ipconfig /registerdns >nul 2>&1'; T = 30 },
            @{ N = 'Reset WinHTTP proxy (clears hijacked proxies)'; C = 'netsh winhttp reset proxy >nul 2>&1'; T = 30 }
        ) }
        'dhcp' = @{ Label = 'DHCP refresh'; Title = 'Refresh DHCP lease'; Confirm = 'This briefly drops the connection while the lease is renewed. Continue?'; Steps = @(
            @{ N = 'Release DHCP lease'; C = 'ipconfig /release >nul 2>&1'; T = 60 },
            @{ N = 'Renew DHCP lease'; C = 'ipconfig /renew >nul 2>&1'; T = 120 }
        ) }
        'optimiser' = @{ Label = 'Network Optimiser'; Steps = @(
            @{ N = 'TCP autotuning = normal'; C = 'netsh int tcp set global autotuninglevel=normal >nul 2>&1'; T = 30 },
            @{ N = 'Disable TCP heuristics (Windows throttling)'; C = 'netsh int tcp set heuristics disabled >nul 2>&1'; T = 30 },
            @{ N = 'Enable RSS (receive-side scaling)'; C = 'netsh int tcp set global rss=enabled >nul 2>&1'; T = 30 },
            @{ N = 'Disable ECN'; C = 'netsh int tcp set global ecncapability=disabled >nul 2>&1'; T = 30 },
            @{ N = 'Allow TCP timestamps'; C = 'netsh int tcp set global timestamps=allowed >nul 2>&1'; T = 30 },
            @{ N = 'Enable SACK'; C = 'netsh int tcp set global sack=enabled >nul 2>&1'; T = 30 },
            @{ N = 'Disable TCP chimney offload'; C = 'netsh int tcp set global chimney=disabled >nul 2>&1'; T = 30 },
            @{ N = 'Disable DCA'; C = 'netsh int tcp set global dca=disabled >nul 2>&1'; T = 30 },
            @{ N = 'Disable RSC (lower latency)'; C = 'netsh int tcp set global rsc=disabled >nul 2>&1'; T = 30 },
            @{ N = 'Initial RTO = 3000ms'; C = 'netsh int tcp set global initialRto=3000 >nul 2>&1'; T = 30 }
        ) }
        'tcpreset' = @{ Label = 'TCP reset'; Title = 'Reset TCP to Windows defaults'; Confirm = 'This restores the default Windows TCP/IP global settings. Continue?'; Steps = @(
            @{ N = 'Reset TCP global settings (netsh int tcp reset)'; C = 'netsh int tcp reset >nul 2>&1'; T = 60 }
        ) }
        'dns-cf' = @{ Label = 'DNS: Cloudflare'; Title = 'Use Cloudflare DNS'; Confirm = 'Set active adapters to Cloudflare DNS (1.1.1.1 + 1.0.0.1)?'; Steps = @(
            @{ N = 'Set DNS to 1.1.1.1 / 1.0.0.1'; F = { & $script:NetPro.SetDns @('1.1.1.1', '1.0.0.1') } }
        ) }
        'dns-q9' = @{ Label = 'DNS: Quad9'; Title = 'Use Quad9 DNS'; Confirm = 'Set active adapters to Quad9 DNS (9.9.9.9 + 149.112.112.112)?'; Steps = @(
            @{ N = 'Set DNS to 9.9.9.9 / 149.112.112.112'; F = { & $script:NetPro.SetDns @('9.9.9.9', '149.112.112.112') } }
        ) }
        'dns-auto' = @{ Label = 'DNS: automatic'; Title = 'Automatic DNS'; Confirm = 'Return active adapters to automatic (DHCP) DNS?'; Steps = @(
            @{ N = 'Reset DNS to automatic'; F = { & $script:NetPro.SetDns $null } }
        ) }
    }
}
