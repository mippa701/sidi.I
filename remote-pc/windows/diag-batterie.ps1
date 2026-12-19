<#
.SYNOPSIS
  Diagnostic logiciel complet de la batterie / charge d'un PC portable Windows 10/11.
.DESCRIPTION
  Objectif : trancher "logiciel ou materiel" quand une batterie neuve ne charge pas.
  Verifie : detection batterie par Windows (WMI/ACPI), source secteur, taux de charge reel
  (echantillonnage), peripheriques et pilotes (batterie, adaptateur secteur, controleur integre,
  USB-C/UCSI), codes d'erreur Gestionnaire de peripheriques, journaux d'evenements,
  seuils/logiciels constructeur, demarrage rapide, BIOS, mises a jour pilotes recentes,
  rapports powercfg. Sortie : rapport texte + JSON + rapports powercfg dans le dossier de sortie.
  Par defaut : LECTURE SEULE. Seul -ResetBatteryDevices modifie l'etat (desactive/reactive
  les peripheriques de classe Battery, reversible).
.PARAMETER OutDir
  Dossier de sortie (defaut : Bureau\DiagBatterie).
.PARAMETER EventDays
  Profondeur d'analyse du journal Systeme, en jours (defaut 14).
.PARAMETER SkipPowercfg
  Saute powercfg /batteryreport et /energy (le dernier dure ~10 s).
.PARAMETER ResetBatteryDevices
  Apres le diagnostic initial : desactive puis reactive chaque peripherique de classe Battery
  (batterie ACPI, adaptateur secteur), lance un rescan PnP, puis refait un echantillonnage.
.EXAMPLE
  powershell -ExecutionPolicy Bypass -File .\diag-batterie.ps1
.EXAMPLE
  powershell -ExecutionPolicy Bypass -File .\diag-batterie.ps1 -ResetBatteryDevices
#>
[CmdletBinding()]
param(
    [string]$OutDir = (Join-Path ([Environment]::GetFolderPath('Desktop')) 'DiagBatterie'),
    [ValidateRange(1, 365)][int]$EventDays = 14,
    [switch]$SkipPowercfg,
    [switch]$ResetBatteryDevices
)

Set-StrictMode -Off
$ErrorActionPreference = 'Continue'

# ------------------------------------------------------------------ utilitaires
$stamp      = Get-Date -Format 'yyyyMMdd-HHmmss'
$null       = New-Item -ItemType Directory -Force -Path $OutDir
$reportPath = Join-Path $OutDir "diag-batterie-$stamp.txt"
$jsonPath   = Join-Path $OutDir "diag-batterie-$stamp.json"
$findings   = New-Object System.Collections.Generic.List[object]

try { Start-Transcript -Path $reportPath -Force | Out-Null } catch { }

function Safe([scriptblock]$Block) { try { & $Block } catch { $null } }

function Section([string]$Title) {
    Write-Host ""
    Write-Host ("=== {0} ===" -f $Title) -ForegroundColor Cyan
}

function Add-Finding([ValidateSet('OK', 'INFO', 'WARN', 'FAIL')][string]$Level, [string]$Area, [string]$Message) {
    $findings.Add([pscustomobject]@{ Level = $Level; Area = $Area; Message = $Message })
    $color = switch ($Level) { 'OK' { 'Green' } 'INFO' { 'Gray' } 'WARN' { 'Yellow' } 'FAIL' { 'Red' } }
    Write-Host ("[{0,-4}] {1}: {2}" -f $Level, $Area, $Message) -ForegroundColor $color
}

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
           ).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)

$batStatusMap = @{
    1 = 'Decharge (sur batterie)'; 2 = 'Secteur present, pas forcement en charge'; 3 = 'Pleine'
    4 = 'Faible'; 5 = 'Critique'; 6 = 'En charge'; 7 = 'En charge (niveau haut)'
    8 = 'En charge (niveau bas)'; 9 = 'En charge (niveau critique)'; 10 = 'Indefini'; 11 = 'Partiellement chargee'
}

function Get-PowerSample {
    # Instantane de l'etat electrique tel que Windows le voit.
    $bs  = @(Safe { Get-CimInstance -Namespace root\wmi -ClassName BatteryStatus -ErrorAction Stop })
    $w32 = @(Safe { Get-CimInstance -ClassName Win32_Battery -ErrorAction Stop })
    [pscustomobject]@{
        Time        = Get-Date
        BatteryObjs = $w32.Count
        WmiObjs     = $bs.Count
        PowerOnline = [bool](@($bs | Where-Object { $_.PowerOnline }).Count)
        Charging    = [bool](@($bs | Where-Object { $_.Charging }).Count)
        Discharging = [bool](@($bs | Where-Object { $_.Discharging }).Count)
        Critical    = [bool](@($bs | Where-Object { $_.Critical }).Count)
        ChargeRate  = [int](($bs | Measure-Object -Property ChargeRate -Sum).Sum)
        DischargeRate = [int](($bs | Measure-Object -Property DischargeRate -Sum).Sum)
        Voltage_mV  = [int](($bs | Measure-Object -Property Voltage -Maximum).Maximum)
        RemainingCap = [int](($bs | Measure-Object -Property RemainingCapacity -Sum).Sum)
        Percent     = if ($w32.Count) { [int]($w32[0].EstimatedChargeRemaining) } else { $null }
        Win32Status = if ($w32.Count) { [int]$w32[0].BatteryStatus } else { $null }
    }
}

function Show-Samples([int]$Count = 4, [int]$DelaySec = 3) {
    $out = @()
    for ($i = 1; $i -le $Count; $i++) {
        $s = Get-PowerSample
        $out += $s
        Write-Host ("  #{0}  secteur={1}  charge={2}  decharge={3}  tauxCharge={4} mW  tauxDecharge={5} mW  V={6} mV  restant={7} mWh  niveau={8}%" -f `
            $i, $s.PowerOnline, $s.Charging, $s.Discharging, $s.ChargeRate, $s.DischargeRate, $s.Voltage_mV, $s.RemainingCap, $s.Percent)
        if ($i -lt $Count) { Start-Sleep -Seconds $DelaySec }
    }
    return , $out
}

Write-Host "Diagnostic batterie - $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')" -ForegroundColor White
if (-not $isAdmin) {
    Write-Host "ATTENTION : non administrateur. Certaines lectures (powercfg /energy, journaux, peripheriques) seront incompletes. Relancer en administrateur est conseille." -ForegroundColor Yellow
}

# ------------------------------------------------------------------ 1. systeme
Section '1. Systeme, BIOS, chassis'
$cs   = Safe { Get-CimInstance Win32_ComputerSystem }
$bios = Safe { Get-CimInstance Win32_BIOS }
$os   = Safe { Get-CimInstance Win32_OperatingSystem }
$enc  = Safe { Get-CimInstance Win32_SystemEnclosure }
$sysInfo = [ordered]@{
    Fabricant = $cs.Manufacturer; Modele = $cs.Model
    BIOS      = ("{0} {1} ({2:yyyy-MM-dd})" -f $bios.Manufacturer, $bios.SMBIOSBIOSVersion, $bios.ReleaseDate)
    Windows   = ("{0} build {1}" -f $os.Caption, $os.BuildNumber)
    Demarrage = $os.LastBootUpTime
    Chassis   = ($enc.ChassisTypes -join ',')
}
$sysInfo.GetEnumerator() | ForEach-Object { Write-Host ("  {0,-10}: {1}" -f $_.Key, $_.Value) }
$laptopChassis = @(8, 9, 10, 11, 12, 14, 18, 21, 30, 31, 32)
if (@($enc.ChassisTypes | Where-Object { $laptopChassis -contains [int]$_ }).Count -eq 0) {
    Add-Finding 'WARN' 'Systeme' "Chassis ($($enc.ChassisTypes -join ',')) non reconnu comme portable : Windows ne s'attend peut-etre pas a une batterie."
}
if ($bios.ReleaseDate -and ((Get-Date) - $bios.ReleaseDate).TotalDays -gt 1095) {
    Add-Finding 'INFO' 'BIOS' ("BIOS date de plus de 3 ans ({0:yyyy-MM-dd}) : des MAJ BIOS/EC corrigent parfois la reconnaissance de batterie." -f $bios.ReleaseDate)
}

# ------------------------------------------------------------------ 2. detection Windows
Section '2. Batterie vue par Windows (WMI / ACPI)'
$w32bat   = @(Safe { Get-CimInstance Win32_Battery -ErrorAction Stop })
$wmiStat  = @(Safe { Get-CimInstance -Namespace root\wmi -ClassName BatteryStatus -ErrorAction Stop })
$wmiStatic = @(Safe { Get-CimInstance -Namespace root\wmi -ClassName BatteryStaticData -ErrorAction Stop })
$wmiFull  = @(Safe { Get-CimInstance -Namespace root\wmi -ClassName BatteryFullChargedCapacity -ErrorAction Stop })
$wmiCycle = @(Safe { Get-CimInstance -Namespace root\wmi -ClassName BatteryCycleCount -ErrorAction Stop })

$batteryDetected = ($w32bat.Count -gt 0) -or ($wmiStat.Count -gt 0)
$designCap = 0; $fullCap = 0
if ($wmiStatic.Count) { $designCap = [int]($wmiStatic | Measure-Object -Property DesignedCapacity -Sum).Sum }
if ($wmiFull.Count)   { $fullCap   = [int]($wmiFull   | Measure-Object -Property FullChargedCapacity -Sum).Sum }

if (-not $batteryDetected) {
    Add-Finding 'FAIL' 'Detection' "Windows ne voit AUCUNE batterie (Win32_Battery et root\wmi\BatteryStatus vides)."
} else {
    foreach ($b in $w32bat) {
        Write-Host ("  Win32_Battery : {0} | niveau={1}% | etat={2} ({3}) | chimie={4} | statut={5} | erreurCfg={6}" -f `
            $b.Name, $b.EstimatedChargeRemaining, $b.BatteryStatus, $batStatusMap[[int]$b.BatteryStatus], $b.Chemistry, $b.Status, $b.ConfigManagerErrorCode)
    }
    foreach ($s in $wmiStatic) {
        Write-Host ("  Statique      : fabricant={0} | nom={1} | serie={2} | capacite design={3} mWh | chimie={4}" -f `
            $s.ManufactureName, $s.DeviceName, $s.SerialNumber, $s.DesignedCapacity, $s.Chemistry)
    }
    foreach ($c in $wmiCycle) { Write-Host ("  Cycles        : {0}" -f $c.CycleCount) }
    Write-Host ("  Capacite design={0} mWh | capacite pleine charge={1} mWh" -f $designCap, $fullCap)

    if ($designCap -le 0 -or $fullCap -le 0) {
        Add-Finding 'WARN' 'Capacite' "Capacite design ou pleine charge = 0 : le gestionnaire de batterie (BMS) ne renseigne pas ses valeurs. Typique d'une batterie non initialisee, non conforme ou defectueuse."
    } else {
        $pct = [math]::Round(100.0 * $fullCap / $designCap, 1)
        if ($pct -lt 50)     { Add-Finding 'WARN' 'Capacite' "Pleine charge = $pct % de la capacite design : valeur anormale pour une batterie neuve (batterie de remplacement non conforme / reconditionnee ?)." }
        elseif ($pct -gt 130){ Add-Finding 'WARN' 'Capacite' "Pleine charge = $pct % de la capacite design : valeur incoherente (BMS non calibre / valeurs de design erronees)." }
        else                 { Add-Finding 'OK'   'Capacite' "Pleine charge = $pct % de la capacite design." }
    }
}

# ------------------------------------------------------------------ 3. echantillonnage electrique
Section '3. Etat electrique en direct (4 mesures, 3 s d''intervalle)'
Write-Host "  Branchez le chargeur AVANT de continuer si ce n'est pas deja fait."
$samples = Show-Samples -Count 4 -DelaySec 3
$last     = $samples[-1]
$acSeen   = [bool](@($samples | Where-Object { $_.PowerOnline }).Count)
$chgSeen  = [bool](@($samples | Where-Object { $_.Charging -or $_.ChargeRate -gt 0 }).Count)
$fullNow  = ($last.Percent -ge 100) -or ($last.Win32Status -eq 3)

function Add-ElectricalVerdict($acSeen, $chgSeen, $fullNow, $last, $prefix) {
    if (-not $acSeen) {
        Add-Finding 'FAIL' "$prefix Secteur" "Windows ne detecte AUCUNE alimentation secteur (PowerOnline=False). Si le chargeur est bien branche : le probleme est en amont du logiciel (chargeur, jack/USB-C, carte-mere, controleur integre)."
    } elseif ($chgSeen) {
        Add-Finding 'OK' "$prefix Charge" "Windows signale une charge en cours (Charging/ChargeRate>0). Le logiciel fonctionne."
    } elseif ($fullNow) {
        Add-Finding 'INFO' "$prefix Charge" "Batterie a 100 % : pas de charge attendue."
    } else {
        Add-Finding 'FAIL' "$prefix Charge" "Secteur detecte mais AUCUNE charge (ChargeRate=0, niveau=$($last.Percent)%). Windows voit le chargeur et la batterie, mais le BMS/EC refuse ou n'envoie pas de courant (seuil constructeur, batterie rejetee, protection thermique, capteur)."
    }
}
Add-ElectricalVerdict $acSeen $chgSeen $fullNow $last ''

# ------------------------------------------------------------------ 4. peripheriques et pilotes
Section '4. Peripheriques et pilotes lies a l''alimentation'
$nameRx = 'batter|AC Adapter|adaptateur secteur|ACPI.*(Embedded|Control Method)|Embedded Controller|Contr.leur int.gr.|UCM|UCSI|Type-C|USB-C|Power Delivery|Thunderbolt|Intel.*Management Engine|Dynamic Platform|DPTF|Thermal'
$pnp = @(Safe { Get-CimInstance Win32_PnPEntity -ErrorAction Stop | Where-Object { $_.PNPClass -eq 'Battery' -or $_.Name -match $nameRx } })
$pnpErrors = @()
foreach ($d in ($pnp | Sort-Object PNPClass, Name)) {
    Write-Host ("  [{0}] {1} | statut={2} | codeErreur={3}" -f $d.PNPClass, $d.Name, $d.Status, $d.ConfigManagerErrorCode)
    if ($d.ConfigManagerErrorCode -ne 0) { $pnpErrors += $d }
}
if ($pnp.Count -eq 0) {
    Add-Finding 'FAIL' 'Peripheriques' "Aucun peripherique de classe Battery / adaptateur secteur / controleur ACPI : le pilote ACPI ne cree meme pas l'entree batterie."
}
$errMeaning = @{ 1 = 'mal configure'; 10 = 'ne demarre pas'; 18 = 'reinstaller le pilote'; 22 = 'DESACTIVE'; 24 = 'absent/ne fonctionne pas'; 28 = 'pilote non installe'; 31 = 'ne fonctionne pas correctement'; 37 = 'pilote: echec d''initialisation'; 39 = 'pilote corrompu/absent'; 43 = 'arrete par Windows (probleme signale)'; 45 = 'non connecte' }
foreach ($e in $pnpErrors) {
    $m = $errMeaning[[int]$e.ConfigManagerErrorCode]
    Add-Finding 'FAIL' 'Pilote' ("'{0}' en erreur, code {1} {2}." -f $e.Name, $e.ConfigManagerErrorCode, $(if ($m) { "($m)" } else { '' }))
}
$batDevs = @($pnp | Where-Object { $_.PNPClass -eq 'Battery' })
if ($pnp.Count -gt 0 -and $pnpErrors.Count -eq 0) { Add-Finding 'OK' 'Pilotes' "Tous les peripheriques d'alimentation presents sont sans code d'erreur." }
if ($batDevs.Count -gt 0 -and -not (@($batDevs | Where-Object { $_.Name -match 'Adapter|Adaptateur' }).Count)) {
    Add-Finding 'WARN' 'Pilotes' "Pas d'entree 'Adaptateur secteur Microsoft' : Windows n'a pas enregistre de source secteur."
}

$drv = @(Safe { Get-CimInstance Win32_PnPSignedDriver -ErrorAction Stop | Where-Object { $_.DeviceClass -eq 'BATTERY' -or $_.DeviceName -match $nameRx } })
foreach ($x in ($drv | Sort-Object DeviceName)) {
    Write-Host ("  Pilote : {0} | v{1} | {2:yyyy-MM-dd} | {3} | {4}" -f $x.DeviceName, $x.DriverVersion, $x.DriverDate, $x.Manufacturer, $x.InfName)
}

$ghosts = @(Safe { Get-PnpDevice -Class Battery -ErrorAction Stop | Where-Object { $_.Status -eq 'Unknown' } })
if ($ghosts.Count) {
    Add-Finding 'INFO' 'Fantomes' ("{0} peripherique(s) Battery fantome(s) (ancienne batterie) : {1}. Normal apres un echange, sans effet en soi." -f $ghosts.Count, (($ghosts | ForEach-Object FriendlyName) -join '; '))
}

# ------------------------------------------------------------------ 5. config alimentation
Section '5. Configuration d''alimentation et logiciels constructeur'
Safe { powercfg /getactivescheme } | ForEach-Object { Write-Host "  $_" }
$fs = Safe { (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Power' -Name HiberbootEnabled -ErrorAction Stop).HiberbootEnabled }
if ($fs -eq 1) {
    Add-Finding 'INFO' 'Demarrage rapide' "Active : 'Arreter' ne reinitialise pas completement l'ACPI/EC. Apres un echange de batterie, faire un arret complet : 'shutdown /s /f /t 0' puis rallumer (ou Redemarrer)."
}
$vendorRx = 'Lenovo|Vantage|ImController|Legion|ASUS|Armoury|ATK|MyASUS|HP |Omen|HPSupport|Dell|SupportAssist|Power Manager|DellCommand|Samsung|Acer|Care Center|MSI|Dragon|Toshiba|Fujitsu|Gigabyte|Razer|Battery|Batter'
$vsvc = @(Safe { Get-Service | Where-Object { $_.Name -match $vendorRx -or $_.DisplayName -match $vendorRx } })
foreach ($s in $vsvc) { Write-Host ("  Service : {0} [{1}] ({2})" -f $s.DisplayName, $s.Status, $s.Name) }
$vapp = @(Safe { Get-AppxPackage -ErrorAction Stop | Where-Object { $_.Name -match 'Lenovo|MyASUS|ASUS|HPSupport|HPPowerManager|Dell|Acer|MSI|Samsung|Razer|Gigabyte' } })
foreach ($a in $vapp) { Write-Host ("  App     : {0} {1}" -f $a.Name, $a.Version) }
if ($vsvc.Count -or $vapp.Count) {
    Add-Finding 'WARN' 'Seuil de charge' "Logiciel(s) constructeur detecte(s) : verifiez dedans le 'mode conservation / seuil de charge / charge adaptative / battery care' (limite de charge a 55-80 % ou 'Conservation Mode' bloque la charge). Pas lisible de facon fiable depuis Windows : controle manuel."
} else {
    Add-Finding 'INFO' 'Seuil de charge' "Aucun logiciel constructeur detecte. Si le BIOS/UEFI propose 'Battery Charge Limit / Conservation / Adaptive charging', verifiez-le dans le BIOS."
}

# ------------------------------------------------------------------ 6. journaux
Section "6. Journal Systeme ($EventDays derniers jours)"
$since = (Get-Date).AddDays(-$EventDays)
$prvRx = 'Kernel-Power|Kernel-PnP|ACPI|Batter|CmBatt|UCM|UserModePower|Power-Troubleshooter|DriverFrameworks|WHEA'
$evts = @(Safe { Get-WinEvent -FilterHashtable @{ LogName = 'System'; StartTime = $since; Level = 1, 2, 3 } -ErrorAction Stop |
        Where-Object { $_.ProviderName -match $prvRx -or $_.Message -match 'batter|AC adapter|adaptateur secteur|UCM' } })
if ($evts.Count) {
    $evts | Group-Object ProviderName, Id | Sort-Object Count -Descending | Select-Object -First 15 | ForEach-Object {
        $e = $_.Group[0]
        $msg = ($e.Message -split "`r?`n")[0]
        if ($msg.Length -gt 140) { $msg = $msg.Substring(0, 140) + '...' }
        Write-Host ("  x{0,-3} {1} #{2} (dernier {3:MM-dd HH:mm}) {4}" -f $_.Count, $e.ProviderName, $e.Id, $e.TimeCreated, $msg)
    }
    $battEvt = @($evts | Where-Object { $_.Message -match 'batter|AC adapter|adaptateur secteur' })
    if ($battEvt.Count) { Add-Finding 'WARN' 'Journaux' "$($battEvt.Count) evenement(s) erreur/avertissement mentionnant batterie/secteur sur $EventDays j (voir ci-dessus)." }
    $k41 = @($evts | Where-Object { $_.ProviderName -eq 'Microsoft-Windows-Kernel-Power' -and $_.Id -eq 41 })
    if ($k41.Count) { Add-Finding 'WARN' 'Journaux' "$($k41.Count) arret(s) inattendu(s) (Kernel-Power 41) : coupure d'alimentation brutale, coherent avec une batterie/secteur instable." }
} else {
    Add-Finding 'OK' 'Journaux' "Aucune erreur/avertissement lie a l'alimentation sur $EventDays jours."
}
$pw = @(Safe { Get-WinEvent -FilterHashtable @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-Kernel-Power'; Id = 105; StartTime = (Get-Date).AddDays(-30) } -MaxEvents 8 -ErrorAction Stop })
if ($pw.Count) {
    Write-Host "  Changements de source d'alimentation (Kernel-Power 105), plus recents d'abord :"
    foreach ($p in $pw) { Write-Host ("    {0:yyyy-MM-dd HH:mm:ss}  {1}" -f $p.TimeCreated, (($p.Message -split "`r?`n") -join ' ')) }
} else {
    Add-Finding 'INFO' 'Source' "Aucun evenement 'changement de source d'alimentation' sur 30 j : Windows n'a jamais vu basculer secteur/batterie."
}

# ------------------------------------------------------------------ 7. MAJ recentes
Section '7. Mises a jour pilotes/firmware recentes (90 jours)'
$wu = @(Safe { Get-WinEvent -FilterHashtable @{ LogName = 'Microsoft-Windows-WindowsUpdateClient/Operational'; Id = 19; StartTime = (Get-Date).AddDays(-90) } -ErrorAction Stop |
        Where-Object { $_.Message -match 'Batter|ACPI|Firmware|BIOS|UCSI|Type-C|Chipset|Management Engine|Embedded|System Controller|Power' } })
if ($wu.Count) { $wu | Select-Object -First 8 | ForEach-Object { Write-Host ("  {0:yyyy-MM-dd} {1}" -f $_.TimeCreated, (($_.Message -split "`r?`n")[0])) } }
else { Write-Host "  Aucune mise a jour pilote/firmware d'alimentation recente." }
$rebootPending = (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') -or
                 (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired')
if ($rebootPending) { Add-Finding 'WARN' 'Redemarrage' "Un redemarrage Windows est en attente : redemarrez avant de conclure." }

# ------------------------------------------------------------------ 8. powercfg
if (-not $SkipPowercfg) {
    Section '8. Rapports powercfg'
    $br = Join-Path $OutDir "batteryreport-$stamp.html"
    $en = Join-Path $OutDir "energy-$stamp.html"
    Safe { powercfg /batteryreport /output $br | Out-Null }
    if (Test-Path $br) { Write-Host "  Rapport batterie : $br" }
    if ($isAdmin) {
        Write-Host "  powercfg /energy en cours (10 s, ne touchez a rien)..."
        Safe { powercfg /energy /duration 10 /output $en | Out-Null }
        if (Test-Path $en) { Write-Host "  Rapport energie  : $en (section 'Batterie' et erreurs en rouge)" }
    } else {
        Write-Host "  powercfg /energy ignore (necessite administrateur)."
    }
    Write-Host "  Requetes bloquant la veille :"
    Safe { powercfg /requests } | ForEach-Object { if ($_.Trim()) { Write-Host "    $_" } }
}

# ------------------------------------------------------------------ 9. reinitialisation optionnelle
if ($ResetBatteryDevices) {
    Section '9. Reinitialisation des peripheriques Battery (reversible)'
    if (-not $isAdmin) {
        Add-Finding 'FAIL' 'Reset' "-ResetBatteryDevices exige un PowerShell administrateur."
    } else {
        $targets = @(Safe { Get-PnpDevice -Class Battery -PresentOnly -ErrorAction Stop })
        foreach ($t in $targets) {
            try {
                Write-Host "  Desactivation : $($t.FriendlyName)"
                Disable-PnpDevice -InstanceId $t.InstanceId -Confirm:$false -ErrorAction Stop
                Start-Sleep -Seconds 2
                Enable-PnpDevice -InstanceId $t.InstanceId -Confirm:$false -ErrorAction Stop
                Write-Host "  Reactivation  : OK"
            } catch {
                Add-Finding 'WARN' 'Reset' "Echec sur '$($t.FriendlyName)' : $($_.Exception.Message)"
                Safe { Enable-PnpDevice -InstanceId $t.InstanceId -Confirm:$false } | Out-Null
            }
        }
        Safe { pnputil /scan-devices | Out-Null }
        Start-Sleep -Seconds 5
        Write-Host "  Nouvel echantillonnage apres reinitialisation :"
        $samples2 = Show-Samples -Count 4 -DelaySec 3
        $l2 = $samples2[-1]
        $ac2  = [bool](@($samples2 | Where-Object { $_.PowerOnline }).Count)
        $chg2 = [bool](@($samples2 | Where-Object { $_.Charging -or $_.ChargeRate -gt 0 }).Count)
        Add-ElectricalVerdict $ac2 $chg2 (($l2.Percent -ge 100) -or ($l2.Win32Status -eq 3)) $l2 'APRES RESET '
    }
}

# ------------------------------------------------------------------ verdict
Section 'VERDICT'
$fails = @($findings | Where-Object { $_.Level -eq 'FAIL' })
$pnpBad = $pnpErrors.Count -gt 0
$capZero = $batteryDetected -and ($designCap -le 0 -or $fullCap -le 0)

if ($pnpBad) {
    $verdict = "PISTE LOGICIELLE POSSIBLE : un peripherique d'alimentation est en erreur/desactive (section 4). Corrigez-le (relancez avec -ResetBatteryDevices, sinon Gestionnaire de peripheriques > Desinstaller le peripherique > Redemarrer), puis retestez."
} elseif (-not $batteryDetected -and $pnp.Count -gt 0) {
    $verdict = "LOGICIEL ECARTE (pilotes ACPI sains) : Windows ne voit pas la batterie. Cause en amont : connecteur/nappe de la batterie, batterie non conforme ou BMS mort, ou BIOS/EC a mettre a jour."
} elseif (-not $batteryDetected) {
    $verdict = "ACPI NE CREE PAS D'ENTREE BATTERIE : verifiez le BIOS (reset par defaut + MAJ) ; sinon materiel (connecteur/batterie/carte-mere)."
} elseif (-not $acSeen) {
    $verdict = "LOGICIEL ECARTE : la batterie est vue, mais aucun secteur n'est detecte. Testez un autre chargeur (meme specification), l'etat du jack/USB-C, puis le port d'alimentation de la carte-mere."
} elseif ($acSeen -and -not $chgSeen -and -not $fullNow) {
    if ($vsvc.Count -or $vapp.Count) {
        $verdict = "A VERIFIER EN PRIORITE : secteur + batterie vus, pas de charge. Controlez le seuil/mode conservation dans le logiciel constructeur et dans le BIOS. Sinon : batterie refusee par le BMS (reference non compatible) -> materiel."
    } else {
        $verdict = "LOGICIEL TRES PROBABLEMENT ECARTE : secteur + batterie vus, pilotes sains, aucune charge. Verifiez le seuil de charge dans le BIOS, puis suspectez la batterie (non conforme/defectueuse) ou le circuit de charge."
    }
} elseif ($chgSeen) {
    $verdict = "TOUT FONCTIONNE COTE LOGICIEL : Windows signale une charge. Si le niveau ne monte pas, laissez 30 min et relancez le script."
} else {
    $verdict = "Etat indetermine : relancez le script avec le chargeur branche."
}
if ($capZero -and -not $pnpBad) { $verdict += " Indice supplementaire : capacites design/pleine charge a 0 -> batterie non initialisee ou non compatible." }
Write-Host $verdict -ForegroundColor White

Write-Host ""
Write-Host "Test manuel complementaire (si LOGICIEL ECARTE) : eteindre, debrancher chargeur ET batterie, maintenir le bouton power 30 s (decharge de l'EC), remonter la batterie, brancher le chargeur, rallumer." -ForegroundColor Gray

[pscustomobject]@{
    Date = (Get-Date); Systeme = $sysInfo; Verdict = $verdict
    Capacite = @{ Design_mWh = $designCap; PleineCharge_mWh = $fullCap }
    Echantillons = $samples; Findings = $findings; PeripheriquesEnErreur = @($pnpErrors | Select-Object Name, ConfigManagerErrorCode, DeviceID)
} | ConvertTo-Json -Depth 6 | Set-Content -Path $jsonPath -Encoding UTF8

Write-Host ""
Write-Host "Rapport texte : $reportPath"
Write-Host "Rapport JSON  : $jsonPath"
Write-Host "Dossier       : $OutDir"
try { Stop-Transcript | Out-Null } catch { }
