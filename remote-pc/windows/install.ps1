#Requires -Version 5.1
<#
.SYNOPSIS
    Configure le PC Windows pour être piloté à distance depuis un téléphone.

.DESCRIPTION
    Installe et configure :
      1. Tailscale        - VPN maillé chiffré (PC <-> téléphone), aucun port ouvert sur Internet
      2. RustDesk         - contrôle complet écran / clavier / souris (mot de passe permanent)
      3. OpenSSH Server   - terminal distant, restreint au réseau Tailscale
      4. Agent RemotePC   - web-app (PWA) d'actions rapides : verrouiller, veille, éteindre,
                            volume, média, capture, processus, commandes perso
    Idempotent : peut être relancé sans casser la configuration (token conservé).

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\install.ps1
    powershell -ExecutionPolicy Bypass -File .\install.ps1 -KeepAwake -Port 8765
#>
[CmdletBinding()]
param(
    [ValidateRange(1024, 65535)][int]$Port = 8765,
    [string]$InstallDir = "C:\RemotePC",
    [string]$RustDeskPassword = "",
    [switch]$SkipTailscale,
    [switch]$SkipRustDesk,
    [switch]$SkipSSH,
    [switch]$KeepAwake,
    [switch]$RegenerateToken
)

$ErrorActionPreference = "Stop"
$TailscaleCidr4 = "100.64.0.0/10"
$TailscaleCidr6 = "fd7a:115c:a1e0::/48"
$TaskName = "RemotePC Agent"
$FwRuleName = "RemotePC Agent (Tailscale)"
$AgentSrc = Join-Path (Split-Path -Parent $PSScriptRoot) "agent"

function Write-Step($msg) { Write-Host "`n==> $msg" -ForegroundColor Cyan }
function Write-Ok($msg)   { Write-Host "    [OK] $msg" -ForegroundColor Green }
function Write-Warn2($msg){ Write-Host "    [!]  $msg" -ForegroundColor Yellow }

function New-RandomSecret([int]$Bytes = 32) {
    $buf = New-Object byte[] $Bytes
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    $rng.GetBytes($buf); $rng.Dispose()
    return ([Convert]::ToBase64String($buf)).TrimEnd('=').Replace('+', '-').Replace('/', '_')
}

function New-ReadablePassword([int]$Length = 16) {
    $chars = "ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789".ToCharArray()
    $buf = New-Object byte[] $Length
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    $rng.GetBytes($buf); $rng.Dispose()
    return -join ($buf | ForEach-Object { $chars[$_ % $chars.Length] })
}

function Update-SessionPath {
    $env:Path = [Environment]::GetEnvironmentVariable("Path", "Machine") + ";" +
                [Environment]::GetEnvironmentVariable("Path", "User")
}

function Install-WingetPackage([string]$Id, [string]$Name, [string[]]$Extra = @()) {
    & winget list --id $Id -e --accept-source-agreements *> $null
    if ($LASTEXITCODE -eq 0) { Write-Ok "$Name déjà installé"; return }
    Write-Host "    Installation de $Name ..."
    $wgArgs = @("install", "--id", $Id, "-e", "--silent", "--accept-package-agreements",
              "--accept-source-agreements") + $Extra
    & winget @wgArgs
    # 0x8A15002B = déjà à jour ; 0x8A150061 = déjà installé (versions récentes)
    if ($LASTEXITCODE -ne 0 -and $LASTEXITCODE -ne -1978335189 -and $LASTEXITCODE -ne -1978335135) {
        throw "Échec de l'installation de $Name (winget code $LASTEXITCODE)"
    }
    Update-SessionPath
    Write-Ok "$Name installé"
}

function Find-Python {
    $cands = New-Object System.Collections.Generic.List[string]
    foreach ($v in "313", "312", "311", "310") {
        $cands.Add("$env:ProgramFiles\Python$v\python.exe")
        $cands.Add("$env:LOCALAPPDATA\Programs\Python\Python$v\python.exe")
    }
    $py = Get-Command py.exe -ErrorAction SilentlyContinue
    if ($py) {
        $exe = (& $py.Source -3 -c "import sys;print(sys.executable)" 2>$null | Select-Object -First 1)
        if ($exe) { $cands.Insert(0, $exe.Trim()) }
    }
    foreach ($c in $cands) {
        if ($c -and (Test-Path $c) -and ($c -notlike "*WindowsApps*")) {
            $ver = & $c -c "import sys;print(1 if sys.version_info>=(3,9) else 0)" 2>$null
            if ($ver -eq "1") { return $c }
        }
    }
    return $null
}

# ----------------------------------------------------------------------------- 0. Pré-requis
if (-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Write-Host "Relance en administrateur..." -ForegroundColor Yellow
    $argList = @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", "`"$PSCommandPath`"")
    foreach ($kv in $PSBoundParameters.GetEnumerator()) {
        if ($kv.Value -is [switch]) { if ($kv.Value) { $argList += "-$($kv.Key)" } }
        else { $argList += "-$($kv.Key)"; $argList += "`"$($kv.Value)`"" }
    }
    Start-Process powershell.exe -Verb RunAs -ArgumentList $argList
    exit
}

if (-not (Test-Path (Join-Path $AgentSrc "app.py"))) {
    throw "Agent introuvable dans $AgentSrc. Lance ce script depuis le dossier remote-pc\windows du kit."
}
if (-not (Get-Command winget.exe -ErrorAction SilentlyContinue)) {
    throw "winget absent. Installe 'App Installer' depuis le Microsoft Store puis relance."
}
$CurrentUser = "$env:USERDOMAIN\$env:USERNAME"
Write-Host "Installation RemotePC pour l'utilisateur $CurrentUser" -ForegroundColor White

# ----------------------------------------------------------------------------- 1. Logiciels
Write-Step "Installation des logiciels (winget)"
if (-not $SkipTailscale) { Install-WingetPackage "Tailscale.Tailscale" "Tailscale" }
if (-not $SkipRustDesk)  { Install-WingetPackage "RustDesk.RustDesk" "RustDesk" }
$Python = Find-Python
if (-not $Python) {
    Install-WingetPackage "Python.Python.3.12" "Python 3.12" @("--scope", "machine")
    $Python = Find-Python
    if (-not $Python) { throw "Python installé mais introuvable. Ouvre un nouveau terminal et relance le script." }
}
Write-Ok "Python : $Python"

# ----------------------------------------------------------------------------- 2. Agent
Write-Step "Déploiement de l'agent dans $InstallDir"
New-Item -ItemType Directory -Force -Path $InstallDir, "$InstallDir\logs" | Out-Null
$existingTask = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
if ($existingTask) { Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue; Start-Sleep 1 }
Copy-Item -Path (Join-Path $AgentSrc "*") -Destination $InstallDir -Recurse -Force -Exclude "config.json"

$Venv = Join-Path $InstallDir "venv"
if (-not (Test-Path "$Venv\Scripts\python.exe")) {
    & $Python -m venv $Venv
    if ($LASTEXITCODE -ne 0) { throw "Création du venv échouée" }
}
& "$Venv\Scripts\python.exe" -m pip install --disable-pip-version-check -q --upgrade pip
& "$Venv\Scripts\python.exe" -m pip install --disable-pip-version-check -q -r "$InstallDir\requirements.txt"
if ($LASTEXITCODE -ne 0) { throw "pip install a échoué" }
Write-Ok "Environnement Python prêt"

$ConfigPath = Join-Path $InstallDir "config.json"
if ((Test-Path $ConfigPath) -and -not $RegenerateToken) {
    $cfg = Get-Content $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
    $cfg.port = $Port
    Write-Ok "Configuration existante conservée (token inchangé)"
} else {
    $example = Get-Content (Join-Path $InstallDir "config.example.json") -Raw -Encoding UTF8 | ConvertFrom-Json
    if ((Test-Path $ConfigPath) -and $RegenerateToken) {
        $cfg = Get-Content $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
    } else { $cfg = $example }
    $cfg.token = New-RandomSecret 32
    $cfg.port = $Port
    Write-Ok "Nouveau token généré"
}
$cfg.host = "0.0.0.0"
$cfg.allowed_networks = @("127.0.0.1/32", "::1/128", $TailscaleCidr4, $TailscaleCidr6)
[IO.File]::WriteAllText($ConfigPath, ($cfg | ConvertTo-Json -Depth 10), (New-Object Text.UTF8Encoding($false)))
# Config lisible uniquement par l'utilisateur, SYSTEM et les admins
& icacls $ConfigPath /inheritance:r /grant:r "${CurrentUser}:(R,W)" "*S-1-5-18:(F)" "*S-1-5-32-544:(F)" | Out-Null

& "$Venv\Scripts\python.exe" -c "import sys;sys.path.insert(0,r'$InstallDir');import app;app.load_config(__import__('pathlib').Path(r'$ConfigPath'))"
if ($LASTEXITCODE -ne 0) { throw "config.json invalide" }
Write-Ok "Configuration validée"

# ----------------------------------------------------------------------------- 3. Pare-feu
Write-Step "Pare-feu : port $Port ouvert uniquement au réseau Tailscale"
Get-NetFirewallRule -DisplayName $FwRuleName -ErrorAction SilentlyContinue | Remove-NetFirewallRule
New-NetFirewallRule -DisplayName $FwRuleName -Direction Inbound -Action Allow -Protocol TCP `
    -LocalPort $Port -RemoteAddress $TailscaleCidr4, $TailscaleCidr6 -Profile Any | Out-Null
Write-Ok "Règle '$FwRuleName' créée"

# ----------------------------------------------------------------------------- 4. Tâche planifiée
Write-Step "Démarrage automatique de l'agent (à l'ouverture de session)"
$action = New-ScheduledTaskAction -Execute "$Venv\Scripts\pythonw.exe" `
    -Argument "`"$InstallDir\app.py`" --config `"$ConfigPath`" --log-file `"$InstallDir\logs\agent.log`"" `
    -WorkingDirectory $InstallDir
$trigger = New-ScheduledTaskTrigger -AtLogOn -User $CurrentUser
$principal = New-ScheduledTaskPrincipal -UserId $CurrentUser -LogonType Interactive -RunLevel Highest
$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
    -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1) `
    -MultipleInstances IgnoreNew -StartWhenAvailable
Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Principal $principal `
    -Settings $settings -Force | Out-Null
Start-ScheduledTask -TaskName $TaskName
Start-Sleep -Seconds 3
try {
    $ping = Invoke-RestMethod -Uri "http://127.0.0.1:$Port/api/ping" -TimeoutSec 5
    Write-Ok "Agent en ligne (v$($ping.version))"
} catch {
    Write-Warn2 "L'agent ne répond pas encore. Voir $InstallDir\logs\agent.log"
}

# ----------------------------------------------------------------------------- 5. OpenSSH
if (-not $SkipSSH) {
    Write-Step "OpenSSH Server"
    $cap = Get-WindowsCapability -Online -Name "OpenSSH.Server*" | Select-Object -First 1
    if ($cap.State -ne "Installed") { Add-WindowsCapability -Online -Name $cap.Name | Out-Null }
    Set-Service -Name sshd -StartupType Automatic
    Start-Service sshd
    $sshRule = Get-NetFirewallRule -Name "OpenSSH-Server-In-TCP" -ErrorAction SilentlyContinue
    if ($sshRule) {
        $sshRule | Set-NetFirewallRule -RemoteAddress $TailscaleCidr4, $TailscaleCidr6 -Enabled True
    } else {
        New-NetFirewallRule -Name "OpenSSH-Server-In-TCP" -DisplayName "OpenSSH Server (Tailscale)" `
            -Direction Inbound -Protocol TCP -LocalPort 22 -Action Allow `
            -RemoteAddress $TailscaleCidr4, $TailscaleCidr6 | Out-Null
    }
    # Shell par défaut = PowerShell
    New-ItemProperty -Path "HKLM:\SOFTWARE\OpenSSH" -Name DefaultShell -PropertyType String -Force `
        -Value "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" | Out-Null
    Write-Ok "sshd actif, port 22 restreint à Tailscale"
}

# ----------------------------------------------------------------------------- 6. RustDesk
$RustDeskId = "(inconnu)"
if (-not $SkipRustDesk) {
    Write-Step "RustDesk : mot de passe permanent"
    $rd = "$env:ProgramFiles\RustDesk\rustdesk.exe"
    if (Test-Path $rd) {
        if (-not (Get-Service -Name RustDesk -ErrorAction SilentlyContinue)) {
            Start-Process $rd -ArgumentList "--install-service" -Wait
            Start-Sleep -Seconds 5
        }
        Start-Service RustDesk -ErrorAction SilentlyContinue
        Start-Sleep -Seconds 3
        if (-not $RustDeskPassword) { $RustDeskPassword = New-ReadablePassword 16 }
        & $rd --password $RustDeskPassword | Out-Null
        Start-Sleep -Seconds 2
        $RustDeskId = ((& $rd --get-id | Out-String).Trim())
        if (-not $RustDeskId) { $RustDeskId = "(ouvre RustDesk sur le PC pour lire l'ID)" }
        Write-Ok "ID RustDesk : $RustDeskId"
    } else {
        Write-Warn2 "rustdesk.exe introuvable dans $rd"
    }
}

# ----------------------------------------------------------------------------- 7. Alimentation
if ($KeepAwake) {
    Write-Step "Alimentation : pas de veille automatique sur secteur"
    & powercfg /change standby-timeout-ac 0
    & powercfg /change hibernate-timeout-ac 0
    Write-Ok "Veille secteur désactivée (écran toujours éteint selon tes réglages)"
}

# ----------------------------------------------------------------------------- 8. Tailscale
$TsIp = $null
if (-not $SkipTailscale) {
    Write-Step "Tailscale : connexion au réseau privé"
    $ts = "$env:ProgramFiles\Tailscale\tailscale.exe"
    if (-not (Test-Path $ts)) { throw "tailscale.exe introuvable" }
    $TsIp = (& $ts ip -4 2>$null | Select-Object -First 1)
    if (-not $TsIp) {
        Write-Host "    Une page de connexion va s'ouvrir : connecte-toi avec le compte que tu utiliseras sur le téléphone."
        & $ts up --unattended --hostname ($env:COMPUTERNAME.ToLower())
        $TsIp = (& $ts ip -4 2>$null | Select-Object -First 1)
    }
    if ($TsIp) { $TsIp = $TsIp.Trim(); Write-Ok "IP Tailscale : $TsIp" }
    else { Write-Warn2 "Tailscale non connecté. Lance 'tailscale up' puis relance ce script." }
}

# ----------------------------------------------------------------------------- 9. Récapitulatif
$HostForUrl = if ($TsIp) { $TsIp } else { $env:COMPUTERNAME }
$PairUrl = "http://${HostForUrl}:$Port/#token=$($cfg.token)"
$summary = @"
=====================================================================
 RemotePC - accès à distance de $env:COMPUTERNAME
=====================================================================
 Tailscale IP      : $TsIp   (nom MagicDNS : $($env:COMPUTERNAME.ToLower()))
 Web-app (PWA)     : http://${HostForUrl}:$Port
 Token             : $($cfg.token)
 URL d'appairage   : $PairUrl
 RustDesk ID       : $RustDeskId
 RustDesk mot de passe : $RustDeskPassword
 SSH               : ssh $env:USERNAME@$HostForUrl
 Logs agent        : $InstallDir\logs\agent.log
=====================================================================
 Ce fichier contient des secrets : ne le partage pas.
"@
$SummaryPath = Join-Path $InstallDir "ACCES.txt"
[IO.File]::WriteAllText($SummaryPath, $summary, (New-Object Text.UTF8Encoding($true)))
& icacls $SummaryPath /inheritance:r /grant:r "${CurrentUser}:(R,W)" "*S-1-5-32-544:(F)" | Out-Null

Write-Host "`n$summary" -ForegroundColor White
Write-Host "QR code d'appairage (scanne-le avec l'appareil photo du téléphone, Tailscale actif) :" -ForegroundColor Cyan
& "$Venv\Scripts\python.exe" "$InstallDir\app.py" --config $ConfigPath --pairing --host $HostForUrl
Write-Host "`nRécapitulatif enregistré dans $SummaryPath" -ForegroundColor Green
