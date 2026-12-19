# RemotePC : piloter le PC Windows depuis le téléphone

Kit clé en main : un script à lancer une seule fois sur le PC, puis trois applications à installer sur le téléphone.

```
Téléphone (Android/iOS)                    PC Windows (DESKTOP-…)
┌──────────────────────┐   Tailscale     ┌───────────────────────────────┐
│ Tailscale  (VPN)     │◀──WireGuard────▶│ Tailscale                     │
│ RustDesk   (écran)   │   chiffré,      │ RustDesk  : écran/clavier/souris│
│ Navigateur → PWA     │   aucun port    │ Agent RemotePC :8765 (PWA)    │
│ Termius    (SSH)     │   ouvert        │ OpenSSH Server :22            │
└──────────────────────┘   sur Internet  └───────────────────────────────┘
```

| Besoin | Outil | Sur le téléphone |
|---|---|---|
| Voir l'écran et contrôler souris et clavier | RustDesk | app RustDesk |
| Actions rapides : verrouiller, veille, éteindre, volume, média, capture, processus, commandes perso | Agent RemotePC | navigateur, puis « Ajouter à l'écran d'accueil » |
| Terminal PowerShell | OpenSSH | Termius / JuiceSSH / Termux |

L'agent et SSH n'acceptent que les connexions venant du réseau Tailscale : pare-feu Windows limité à `100.64.0.0/10`, avec une double vérification côté agent. L'API exige un token Bearer de 256 bits et bloque une adresse IP après 10 échecs d'authentification en 5 minutes.

---

## 1. Sur le PC (une seule fois, environ 5 minutes)

Prérequis : Windows 10 (21H2 ou plus récent) ou Windows 11, `winget` (déjà présent sur ces versions), et un compte Tailscale gratuit (connexion via Google, Microsoft ou GitHub).

1. Copie le dossier `remote-pc` sur le PC (`git clone` ou ZIP).
2. Double-clique sur **`remote-pc\windows\install.bat`** et accepte l'élévation UAC.
   Ou bien, en PowerShell :
   ```powershell
   powershell -ExecutionPolicy Bypass -File .\remote-pc\windows\install.ps1 -KeepAwake
   ```
3. Quand la page Tailscale s'ouvre, connecte-toi avec le **même compte** que sur le téléphone.
4. À la fin, le script affiche les éléments suivants (aussi enregistrés dans `C:\RemotePC\ACCES.txt`) :
   - l'IP Tailscale du PC (`100.x.y.z`)
   - l'**URL d'appairage**, accompagnée d'un **QR code**
   - l'**ID RustDesk** et son **mot de passe permanent**
   - la commande SSH

Options de `install.ps1` :

| Paramètre | Effet |
|---|---|
| `-Port 8765` | port de l'agent |
| `-KeepAwake` | désactive la mise en veille automatique sur secteur (sinon le PC devient injoignable en veille) |
| `-RustDeskPassword "..."` | impose le mot de passe RustDesk (sinon il est généré aléatoirement) |
| `-RegenerateToken` | génère un nouveau token d'API (l'ancien appairage devient invalide) |
| `-SkipTailscale` `-SkipRustDesk` `-SkipSSH` | saute un composant |
| `-InstallDir C:\RemotePC` | dossier d'installation |

Le script est idempotent : tu peux le relancer pour mettre à jour l'agent, le token est conservé.

## 2. Sur le téléphone

1. **Tailscale** ([Play Store](https://play.google.com/store/apps/details?id=com.tailscale.ipn) / [App Store](https://apps.apple.com/app/tailscale/id1470499037)) : connecte-toi avec le même compte, puis active le VPN. Le PC apparaît dans la liste.
2. **Agent RemotePC** : scanne le QR code affiché sur le PC avec l'appareil photo, ou ouvre l'URL d'appairage `http://100.x.y.z:8765/#token=…`. Le token est mémorisé, puis retiré de l'URL. Ensuite :
   - Android/Chrome : menu ⋮ → « Ajouter à l'écran d'accueil »
   - iOS/Safari : Partager → « Sur l'écran d'accueil »
3. **RustDesk** ([Play Store](https://play.google.com/store/apps/details?id=com.carriez.flutter_hbb) / [App Store](https://apps.apple.com/app/rustdesk-remote-desktop/id1581225015)) : saisis l'ID RustDesk du PC, puis le mot de passe permanent.
   Optionnel, pour passer par Tailscale sans relais : sur le PC, RustDesk → Paramètres → Sécurité → **Activer l'accès IP direct**. Sur le téléphone, saisis ensuite `100.x.y.z` à la place de l'ID.
4. **SSH** (facultatif) : Termius, puis hôte `100.x.y.z`, utilisateur et mot de passe de ta session Windows.

## 3. Commandes personnalisées

Édite `C:\RemotePC\config.json`, section `commands`. Seules les commandes déclarées ici peuvent être lancées depuis le téléphone, jamais de commande libre :

```json
"commands": {
  "ollama_ps":  { "label": "Ollama : modèles",  "cmd": ["ollama", "ps"] },
  "restart_ollama": { "label": "Relancer Ollama", "cmd": ["powershell", "-NoProfile", "-Command",
                      "Stop-Process -Name ollama* -Force; Start-Process ollama -ArgumentList serve"], "confirm": true },
  "domoticz":   { "label": "Statut Domoticz", "cmd": ["curl", "-s", "http://127.0.0.1:8080/json.htm?type=command&param=getversion"] }
}
```

Puis redémarre l'agent : `Restart-ScheduledTask "RemotePC Agent"`, ou ferme et rouvre ta session.

## 4. API (pour automatiser : scripts, Tasker, Shortcuts iOS, Home Assistant…)

Toutes les routes `/api/*`, sauf `/api/ping`, exigent l'en-tête `Authorization: Bearer <token>`.

| Méthode | Route | Corps / réponse |
|---|---|---|
| GET | `/api/ping` | `{"ok":true,"version":…}` (sans authentification) |
| GET | `/api/status` | nom d'hôte, OS, temps de fonctionnement, RAM, disque, batterie |
| POST | `/api/action` | `{"action":"lock\|sleep\|hibernate\|shutdown\|restart\|logoff\|cancel_shutdown\|monitor_off\|vol_up\|vol_down\|mute\|play_pause\|next\|prev","delay":5}` |
| GET | `/api/screenshot` | JPEG (tous les écrans) |
| GET | `/api/processes` | liste triée par mémoire |
| POST | `/api/processes/kill` | `{"pid":1234}` |
| POST | `/api/open` | `{"url":"https://…"}` (http/https uniquement) |
| GET | `/api/commands` | commandes perso disponibles |
| POST | `/api/commands/run` | `{"name":"ollama_ps"}` → `returncode`, `stdout`, `stderr` |

Exemple depuis Termux :
```bash
curl -H "Authorization: Bearer $TOKEN" -d '{"action":"lock"}' http://100.x.y.z:8765/api/action
```

HTTPS (facultatif) : dans la console Tailscale, active *HTTPS Certificates*, puis lance `tailscale serve --bg 8765` sur le PC. L'agent devient accessible à l'adresse `https://<pc>.<tailnet>.ts.net`, avec une PWA complète (fonctionnement hors ligne).

## 5. Dépannage

| Symptôme | Vérification |
|---|---|
| La PWA ne charge pas | Tailscale actif sur le téléphone ? Teste `http://100.x.y.z:8765/api/ping` |
| « Adresse source non autorisée » | tu n'es pas passé par Tailscale (IP locale du Wi-Fi utilisée) |
| L'agent ne répond pas | `Get-ScheduledTask "RemotePC Agent"`, puis consulte `C:\RemotePC\logs\agent.log` |
| Batterie neuve qui ne charge pas | `powershell -ExecutionPolicy Bypass -File .\windows\diag-batterie.ps1` (administrateur, chargeur branché) : verdict logiciel/matériel, rapports dans `Bureau\DiagBatterie`. Option `-ResetBatteryDevices` |
| PC injoignable la nuit | relance avec `-KeepAwake`. Pour réveiller un PC éteint : Wake-on-LAN (BIOS) et un autre appareil allumé du même LAN dans le tailnet |
| Verrouiller ou capturer échoue | l'agent tourne dans ta session : il faut être connecté une fois après le démarrage. Pour un démarrage sans ouverture de session, active la connexion automatique (`netplwiz`) |

Désinstallation : `windows\uninstall.ps1` retire l'agent uniquement. Avec `-All`, il retire aussi Tailscale, RustDesk et OpenSSH.

## 6. Développement et tests

```bash
cd remote-pc
pip install -r agent/requirements.txt
python -m unittest tests/test_app.py -v                         # 20 tests (backend simulé)
python agent/app.py --config agent/config.example.json --dry-run # serveur local sans effet réel
```

Arborescence :
```
remote-pc/
├── README.md
├── agent/
│   ├── app.py                 # serveur HTTP + backends Windows (ctypes) / dry-run
│   ├── config.example.json
│   ├── requirements.txt       # pillow (captures), qrcode (QR d'appairage)
│   └── static/                # PWA : index.html, manifest.json, sw.js, icon.svg
├── tests/test_app.py
└── windows/
    ├── install.bat            # double-clic
    ├── install.ps1            # installation complète
    └── uninstall.ps1
```
