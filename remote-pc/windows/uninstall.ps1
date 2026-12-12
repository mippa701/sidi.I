#Requires -Version 5.1
<#
.SYNOPSIS  Désinstalle l'agent RemotePC (et optionnellement Tailscale/RustDesk/OpenSSH).
.EXAMPLE   powershell -ExecutionPolicy Bypass -File .\uninstall.ps1
.EXAMPLE   powershell -ExecutionPolicy Bypass -File .\uninstall.ps1 -All
#>
[CmdletBinding()]
param([string]$InstallDir = "C:\RemotePC", [switch]$All)
$ErrorActionPreference = "Stop"

if (-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator)) {
    $a = @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", "`"$PSCommandPath`"", "-InstallDir", "`"$InstallDir`"")
    if ($All) { $a += "-All" }
    Start-Process powershell.exe -Verb RunAs -ArgumentList $a
    exit
}

$task = Get-ScheduledTask -TaskName "RemotePC Agent" -ErrorAction SilentlyContinue
if ($task) {
    Stop-ScheduledTask -TaskName "RemotePC Agent" -ErrorAction SilentlyContinue
    Unregister-ScheduledTask -TaskName "RemotePC Agent" -Confirm:$false
    Write-Host "[OK] Tâche planifiée supprimée"
}
Get-CimInstance Win32_Process -Filter "Name='pythonw.exe'" |
    Where-Object { $_.CommandLine -like "*$InstallDir*app.py*" } |
    ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
Get-NetFirewallRule -DisplayName "RemotePC Agent (Tailscale)" -ErrorAction SilentlyContinue | Remove-NetFirewallRule
Write-Host "[OK] Règle pare-feu supprimée"
if (Test-Path $InstallDir) { Remove-Item -Recurse -Force $InstallDir; Write-Host "[OK] $InstallDir supprimé" }

if ($All) {
    foreach ($id in "RustDesk.RustDesk", "Tailscale.Tailscale") {
        & winget uninstall --id $id -e --silent --accept-source-agreements
    }
    Stop-Service sshd -ErrorAction SilentlyContinue
    Set-Service sshd -StartupType Disabled -ErrorAction SilentlyContinue
    $cap = Get-WindowsCapability -Online -Name "OpenSSH.Server*" | Select-Object -First 1
    if ($cap.State -eq "Installed") { Remove-WindowsCapability -Online -Name $cap.Name | Out-Null }
    Write-Host "[OK] Tailscale, RustDesk et OpenSSH Server désinstallés"
}
Write-Host "Désinstallation terminée."
