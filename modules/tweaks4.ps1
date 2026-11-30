# CATALOG WAVE 4
function Add-Tweak([string]$Id,[string]$Cat,[string]$Name,[string]$CpuVendor,[string]$GpuVendor,[string]$OS,[string]$Risk,[string]$Desc,[string]$Apply,[string]$Revert) {
    $tag = 'All'
    if ($CpuVendor -ne 'All') { $tag = "$CpuVendor CPU" } elseif ($GpuVendor -ne 'All') { $tag = "$GpuVendor GPU" } elseif ($OS -ne 'All') { $tag = $OS }
    $script:Tweaks.Add([pscustomobject]@{
        Id=$Id; Cat=$Cat; Name=$Name; CpuVendor=$CpuVendor; GpuVendor=$GpuVendor; OS=$OS
        Risk=$Risk; Desc=$Desc; Apply=$Apply; Revert=$Revert
        Tag=$tag; Applied=$false; Staged=$false
    }) | Out-Null
}
$S='Services Debloat'; $P='Privacy & Telemetry'; $X='Security Trade-offs'

Add-Tweak 'sv4-bth' $S 'Disable Bluetooth Support Service' 'All' 'All' 'All' 'Medium' 'bthserv: breaks Bluetooth mice/headsets. Desktops without BT gear lose nothing.' 'Set-Service bthserv -StartupType Disabled -ErrorAction SilentlyContinue; sc.exe stop bthserv 2>$null | Out-Null' 'Set-Service bthserv -StartupType Manual -ErrorAction SilentlyContinue'
Add-Tweak 'sv4-pworkflow' $S 'Disable PrintWorkflow' 'All' 'All' 'All' 'Safe' 'Print reprocessing pipeline - pairs with Print Spooler off.' 'Set-Service PrintWorkflowUserSvc -StartupType Disabled -ErrorAction SilentlyContinue; sc.exe stop PrintWorkflowUserSvc 2>$null | Out-Null' 'Set-Service PrintWorkflowUserSvc -StartupType Manual -ErrorAction SilentlyContinue'
Add-Tweak 'sv4-tiworker' $S 'Disable Windows Modules Installer (TiWorker)' 'All' 'All' 'All' 'Risky' 'Stops update installs ENTIRELY (even manual ones from Settings). Peak background-CPU killer, but you are frozen on the current build until re-enabled.' 'Set-Service TrustedInstaller -StartupType Disabled -ErrorAction SilentlyContinue; sc.exe stop TrustedInstaller 2>$null | Out-Null' 'Set-Service TrustedInstaller -StartupType Manual -ErrorAction SilentlyContinue'
Add-Tweak 'priv-clipboard' $P 'Disable cloud clipboard sync' 'All' 'All' 'All' 'Safe' 'Clipboard history stays local: copied data never crosses to other devices via Microsoft cloud.' 'if (-not (Test-Path -LiteralPath "HKLM:\SOFTWARE\Policies\Microsoft\Windows\Clipboard")) { New-Item "HKLM:\SOFTWARE\Policies\Microsoft\Windows\Clipboard" -Force | Out-Null }; Set-ItemProperty "HKLM:\SOFTWARE\Policies\Microsoft\Windows\Clipboard" -Name AllowCrossDeviceClipboard -Value 0 -Type DWord' 'Remove-ItemProperty "HKLM:\SOFTWARE\Policies\Microsoft\Windows\Clipboard" -Name AllowCrossDeviceClipboard -ErrorAction SilentlyContinue'
Add-Tweak 'priv-locationicon' $P 'Disable location sensor icon + OneDrive status ads' 'All' 'All' 'All' 'Safe' 'Cleans taskbar/system tray chatter.' 'Set-ItemProperty "HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Search" -Name "LocationLoggingEnabled" -Value 0 -Type DWord -ErrorAction SilentlyContinue' ''
