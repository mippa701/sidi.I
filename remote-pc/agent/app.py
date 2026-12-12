#!/usr/bin/env python3
"""RemotePC agent - pilotage du PC depuis le téléphone (via Tailscale).

Serveur HTTP stdlib (aucune dépendance obligatoire). Pillow est optionnel
(captures d'écran), qrcode est optionnel (QR d'appairage dans le terminal).

Usage :
    python app.py --config config.json            # lance le serveur
    python app.py --config config.json --pairing  # affiche l'URL d'appairage
"""
from __future__ import annotations

import argparse
import csv
import hmac
import io
import ipaddress
import json
import logging
import os
import platform
import shutil
import socket
import subprocess
import sys
import threading
import time
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any
from urllib.parse import urlparse

VERSION = "1.0.0"
BASE_DIR = Path(__file__).resolve().parent
STATIC_DIR = BASE_DIR / "static"
MAX_BODY = 64 * 1024
IS_WINDOWS = os.name == "nt"

DEFAULT_CONFIG: dict[str, Any] = {
    "host": "0.0.0.0",
    "port": 8765,
    "token": "",
    # 100.64.0.0/10 et fd7a:115c:a1e0::/48 = plages Tailscale
    "allowed_networks": ["127.0.0.1/32", "::1/128", "100.64.0.0/10", "fd7a:115c:a1e0::/48"],
    "shutdown_delay_seconds": 5,
    "screenshot_max_width": 1600,
    "screenshot_quality": 60,
    "command_timeout_seconds": 60,
    "commands": {},
}

ACTIONS = (
    "lock", "sleep", "hibernate", "shutdown", "restart", "logoff", "cancel_shutdown",
    "monitor_off", "vol_up", "vol_down", "mute", "play_pause", "next", "prev",
)

log = logging.getLogger("remotepc")


class ConfigError(Exception):
    pass


class ActionError(Exception):
    pass


# --------------------------------------------------------------------------- config
def load_config(path: Path) -> dict[str, Any]:
    try:
        raw = json.loads(path.read_text(encoding="utf-8-sig"))
    except FileNotFoundError as exc:
        raise ConfigError(f"Fichier de configuration introuvable : {path}") from exc
    except json.JSONDecodeError as exc:
        raise ConfigError(f"JSON invalide dans {path} : {exc}") from exc
    if not isinstance(raw, dict):
        raise ConfigError("La configuration doit être un objet JSON")
    cfg = {**DEFAULT_CONFIG, **raw}

    token = cfg["token"]
    if not isinstance(token, str) or len(token) < 24:
        raise ConfigError("'token' doit être une chaîne d'au moins 24 caractères")
    if not isinstance(cfg["port"], int) or not 0 <= cfg["port"] <= 65535:
        raise ConfigError("'port' invalide")
    try:
        cfg["_networks"] = [ipaddress.ip_network(n, strict=False) for n in cfg["allowed_networks"]]
    except (ValueError, TypeError) as exc:
        raise ConfigError(f"'allowed_networks' invalide : {exc}") from exc
    for key in ("shutdown_delay_seconds", "screenshot_max_width", "screenshot_quality",
                "command_timeout_seconds"):
        if not isinstance(cfg[key], int) or cfg[key] < 0:
            raise ConfigError(f"'{key}' doit être un entier positif")
    if not 1 <= cfg["screenshot_quality"] <= 95:
        raise ConfigError("'screenshot_quality' doit être entre 1 et 95")

    cmds = cfg["commands"]
    if not isinstance(cmds, dict):
        raise ConfigError("'commands' doit être un objet")
    for name, spec in cmds.items():
        if not isinstance(spec, dict) or not isinstance(spec.get("cmd"), list) or not spec["cmd"] \
                or not all(isinstance(a, str) for a in spec["cmd"]):
            raise ConfigError(f"Commande '{name}' : 'cmd' doit être une liste de chaînes non vide")
    return cfg


# --------------------------------------------------------------------------- backends
class Backend:
    """Interface des opérations système."""

    name = "base"

    def action(self, action: str, delay: int) -> None:
        raise NotImplementedError

    def status(self) -> dict[str, Any]:
        info: dict[str, Any] = {
            "hostname": socket.gethostname(),
            "os": f"{platform.system()} {platform.release()}",
            "agent_version": VERSION,
            "backend": self.name,
        }
        try:
            root = os.environ.get("SystemDrive", "C:") + "\\" if IS_WINDOWS else "/"
            du = shutil.disk_usage(root)
            info["disk"] = {"path": root, "total": du.total, "free": du.free}
        except OSError:
            pass
        return info

    def screenshot(self, max_width: int, quality: int) -> bytes:
        try:
            from PIL import ImageGrab  # type: ignore
        except ImportError as exc:
            raise ActionError("Pillow non installé (pip install pillow)") from exc
        img = ImageGrab.grab(all_screens=True)
        return _encode_jpeg(img, max_width, quality)

    def processes(self) -> list[dict[str, Any]]:
        raise NotImplementedError

    def kill(self, pid: int) -> None:
        raise NotImplementedError

    def open_url(self, url: str) -> None:
        raise NotImplementedError

    def run_command(self, argv: list[str], timeout: int) -> dict[str, Any]:
        try:
            proc = subprocess.run(argv, capture_output=True, timeout=timeout, shell=False,
                                  creationflags=_NO_WINDOW)
        except FileNotFoundError as exc:
            raise ActionError(f"Exécutable introuvable : {argv[0]}") from exc
        except subprocess.TimeoutExpired as exc:
            raise ActionError(f"Délai dépassé ({timeout}s)") from exc
        return {
            "returncode": proc.returncode,
            "stdout": _decode(proc.stdout)[-8000:],
            "stderr": _decode(proc.stderr)[-4000:],
        }


_NO_WINDOW = 0x08000000 if IS_WINDOWS else 0


def _decode(data: bytes) -> str:
    for enc in ("utf-8", "cp850", "cp1252"):
        try:
            return data.decode(enc)
        except UnicodeDecodeError:
            continue
    return data.decode("utf-8", "replace")


def _encode_jpeg(img: Any, max_width: int, quality: int) -> bytes:
    if max_width and img.width > max_width:
        ratio = max_width / img.width
        img = img.resize((max_width, max(1, int(img.height * ratio))))
    buf = io.BytesIO()
    img.convert("RGB").save(buf, format="JPEG", quality=quality, optimize=True)
    return buf.getvalue()


class WindowsBackend(Backend):
    name = "windows"

    VK = {"vol_up": 0xAF, "vol_down": 0xAE, "mute": 0xAD,
          "play_pause": 0xB3, "next": 0xB0, "prev": 0xB1}

    def __init__(self) -> None:
        import ctypes
        self.ctypes = ctypes
        self.user32 = ctypes.windll.user32
        self.kernel32 = ctypes.windll.kernel32

    def _shutdown(self, *args: str) -> None:
        proc = subprocess.run(["shutdown", *args], capture_output=True, creationflags=_NO_WINDOW)
        if proc.returncode != 0:
            raise ActionError(_decode(proc.stderr or proc.stdout).strip() or "shutdown a échoué")

    def action(self, action: str, delay: int) -> None:
        if action == "lock":
            if not self.user32.LockWorkStation():
                raise ActionError("LockWorkStation a échoué (agent hors session interactive ?)")
        elif action in ("sleep", "hibernate"):
            # Différé pour laisser la réponse HTTP partir.
            hib = action == "hibernate"
            threading.Timer(1.5, lambda: self.ctypes.windll.powrprof.SetSuspendState(hib, False, False)).start()
        elif action == "shutdown":
            self._shutdown("/s", "/t", str(delay))
        elif action == "restart":
            self._shutdown("/r", "/t", str(delay))
        elif action == "logoff":
            threading.Timer(1.0, lambda: self._shutdown("/l")).start()
        elif action == "cancel_shutdown":
            self._shutdown("/a")
        elif action == "monitor_off":
            # HWND_BROADCAST, WM_SYSCOMMAND, SC_MONITORPOWER, 2 = off
            self.user32.PostMessageW(0xFFFF, 0x0112, 0xF170, 2)
        elif action in self.VK:
            vk = self.VK[action]
            self.user32.keybd_event(vk, 0, 0, 0)
            self.user32.keybd_event(vk, 0, 2, 0)
        else:
            raise ActionError(f"Action inconnue : {action}")

    def status(self) -> dict[str, Any]:
        info = super().status()
        c = self.ctypes

        class MEMSTAT(c.Structure):
            _fields_ = [("dwLength", c.c_ulong), ("dwMemoryLoad", c.c_ulong),
                        ("ullTotalPhys", c.c_ulonglong), ("ullAvailPhys", c.c_ulonglong),
                        ("ullTotalPageFile", c.c_ulonglong), ("ullAvailPageFile", c.c_ulonglong),
                        ("ullTotalVirtual", c.c_ulonglong), ("ullAvailVirtual", c.c_ulonglong),
                        ("ullAvailExtendedVirtual", c.c_ulonglong)]

        class PWRSTAT(c.Structure):
            _fields_ = [("ACLineStatus", c.c_byte), ("BatteryFlag", c.c_byte),
                        ("BatteryLifePercent", c.c_byte), ("SystemStatusFlag", c.c_byte),
                        ("BatteryLifeTime", c.c_ulong), ("BatteryFullLifeTime", c.c_ulong)]

        m = MEMSTAT()
        m.dwLength = c.sizeof(MEMSTAT)
        if self.kernel32.GlobalMemoryStatusEx(c.byref(m)):
            info["memory"] = {"total": m.ullTotalPhys, "free": m.ullAvailPhys, "load": m.dwMemoryLoad}
        self.kernel32.GetTickCount64.restype = c.c_ulonglong
        info["uptime_seconds"] = int(self.kernel32.GetTickCount64() // 1000)
        p = PWRSTAT()
        if self.kernel32.GetSystemPowerStatus(c.byref(p)):
            pct = p.BatteryLifePercent & 0xFF
            if pct != 255 and (p.BatteryFlag & 0xFF) != 128:
                info["battery"] = {"percent": pct, "plugged": p.ACLineStatus == 1}
        return info

    def processes(self) -> list[dict[str, Any]]:
        proc = subprocess.run(["tasklist", "/fo", "csv", "/nh"], capture_output=True,
                              creationflags=_NO_WINDOW, timeout=20)
        return parse_tasklist_csv(_decode(proc.stdout))

    def kill(self, pid: int) -> None:
        proc = subprocess.run(["taskkill", "/pid", str(pid), "/f", "/t"], capture_output=True,
                              creationflags=_NO_WINDOW, timeout=20)
        if proc.returncode != 0:
            raise ActionError(_decode(proc.stderr or proc.stdout).strip())

    def open_url(self, url: str) -> None:
        os.startfile(url)  # type: ignore[attr-defined]


class DryRunBackend(Backend):
    """Backend de simulation (tests, développement hors Windows)."""

    name = "dry-run"

    def __init__(self) -> None:
        self.calls: list[tuple[Any, ...]] = []

    def action(self, action: str, delay: int) -> None:
        self.calls.append(("action", action, delay))

    def status(self) -> dict[str, Any]:
        info = super().status()
        info["uptime_seconds"] = 4242
        info["memory"] = {"total": 16 * 2**30, "free": 6 * 2**30, "load": 62}
        return info

    def screenshot(self, max_width: int, quality: int) -> bytes:
        try:
            from PIL import Image  # type: ignore
        except ImportError as exc:
            raise ActionError("Pillow non installé (pip install pillow)") from exc
        return _encode_jpeg(Image.new("RGB", (1920, 1080), (30, 60, 90)), max_width, quality)

    def processes(self) -> list[dict[str, Any]]:
        return [{"name": "explorer.exe", "pid": 1234, "memory_kb": 85000},
                {"name": "python.exe", "pid": 4321, "memory_kb": 30000}]

    def kill(self, pid: int) -> None:
        self.calls.append(("kill", pid))

    def open_url(self, url: str) -> None:
        self.calls.append(("open_url", url))

    def run_command(self, argv: list[str], timeout: int) -> dict[str, Any]:
        self.calls.append(("run", tuple(argv)))
        return {"returncode": 0, "stdout": "dry-run: " + " ".join(argv), "stderr": ""}


def parse_tasklist_csv(text: str) -> list[dict[str, Any]]:
    out = []
    for row in csv.reader(io.StringIO(text)):
        if len(row) < 5:
            continue
        try:
            pid = int(row[1])
        except ValueError:
            continue
        mem_digits = "".join(ch for ch in row[4] if ch.isdigit())
        out.append({"name": row[0], "pid": pid, "memory_kb": int(mem_digits or 0)})
    out.sort(key=lambda p: p["memory_kb"], reverse=True)
    return out


def make_backend(force_dry_run: bool = False) -> Backend:
    if force_dry_run or not IS_WINDOWS:
        return DryRunBackend()
    return WindowsBackend()


# --------------------------------------------------------------------------- rate limit
class FailLimiter:
    def __init__(self, max_fail: int = 10, window: float = 300.0) -> None:
        self.max_fail, self.window = max_fail, window
        self._fails: dict[str, list[float]] = {}
        self._lock = threading.Lock()

    def blocked(self, ip: str) -> bool:
        now = time.monotonic()
        with self._lock:
            lst = [t for t in self._fails.get(ip, []) if now - t < self.window]
            self._fails[ip] = lst
            return len(lst) >= self.max_fail

    def fail(self, ip: str) -> None:
        with self._lock:
            self._fails.setdefault(ip, []).append(time.monotonic())


# --------------------------------------------------------------------------- HTTP
STATIC_TYPES = {
    "/": ("index.html", "text/html; charset=utf-8"),
    "/index.html": ("index.html", "text/html; charset=utf-8"),
    "/manifest.json": ("manifest.json", "application/manifest+json"),
    "/sw.js": ("sw.js", "text/javascript; charset=utf-8"),
    "/icon.svg": ("icon.svg", "image/svg+xml"),
}


class Handler(BaseHTTPRequestHandler):
    server_version = f"RemotePC/{VERSION}"
    cfg: dict[str, Any]
    backend: Backend
    limiter: FailLimiter

    # -- helpers
    def log_message(self, fmt: str, *args: Any) -> None:
        log.info("%s %s", self.client_address[0], fmt % args)

    def _send(self, code: int, body: bytes, ctype: str, extra: dict[str, str] | None = None) -> None:
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("X-Frame-Options", "DENY")
        self.send_header("Referrer-Policy", "no-referrer")
        for k, v in (extra or {}).items():
            self.send_header(k, v)
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def _json(self, code: int, obj: Any) -> None:
        self._send(code, json.dumps(obj, ensure_ascii=False).encode("utf-8"),
                   "application/json; charset=utf-8")

    def _err(self, code: int, msg: str) -> None:
        self._json(code, {"ok": False, "error": msg})

    def _client_allowed(self) -> bool:
        try:
            ip = ipaddress.ip_address(self.client_address[0])
        except ValueError:
            return False
        if isinstance(ip, ipaddress.IPv6Address) and ip.ipv4_mapped:
            ip = ip.ipv4_mapped
        return any(ip in net for net in self.cfg["_networks"])

    def _authorized(self) -> bool:
        ip = self.client_address[0]
        if self.limiter.blocked(ip):
            self._err(HTTPStatus.TOO_MANY_REQUESTS, "Trop d'échecs d'authentification, réessaie plus tard")
            return False
        header = self.headers.get("Authorization", "")
        token = header[7:] if header.startswith("Bearer ") else ""
        if token and hmac.compare_digest(token.encode(), self.cfg["token"].encode()):
            return True
        self.limiter.fail(ip)
        log.warning("Échec d'authentification depuis %s", ip)
        self._err(HTTPStatus.UNAUTHORIZED, "Token invalide")
        return False

    def _body(self) -> dict[str, Any] | None:
        try:
            length = int(self.headers.get("Content-Length", "0"))
        except ValueError:
            length = -1
        if length < 0 or length > MAX_BODY:
            self._err(HTTPStatus.REQUEST_ENTITY_TOO_LARGE, "Corps de requête invalide")
            return None
        raw = self.rfile.read(length) if length else b"{}"
        try:
            data = json.loads(raw or b"{}")
        except json.JSONDecodeError:
            self._err(HTTPStatus.BAD_REQUEST, "JSON invalide")
            return None
        if not isinstance(data, dict):
            self._err(HTTPStatus.BAD_REQUEST, "Objet JSON attendu")
            return None
        return data

    # -- routing
    def do_HEAD(self) -> None:
        self.do_GET()

    def do_GET(self) -> None:
        if not self._client_allowed():
            return self._err(HTTPStatus.FORBIDDEN, "Adresse source non autorisée")
        path = urlparse(self.path).path
        if path in STATIC_TYPES:
            fname, ctype = STATIC_TYPES[path]
            try:
                body = (STATIC_DIR / fname).read_bytes()
            except OSError:
                return self._err(HTTPStatus.NOT_FOUND, "Fichier statique manquant")
            return self._send(HTTPStatus.OK, body, ctype)
        if path == "/api/ping":
            return self._json(HTTPStatus.OK, {"ok": True, "version": VERSION})
        if not path.startswith("/api/"):
            return self._err(HTTPStatus.NOT_FOUND, "Introuvable")
        if not self._authorized():
            return
        try:
            if path == "/api/status":
                return self._json(HTTPStatus.OK, {"ok": True, **self.backend.status()})
            if path == "/api/screenshot":
                img = self.backend.screenshot(self.cfg["screenshot_max_width"], self.cfg["screenshot_quality"])
                return self._send(HTTPStatus.OK, img, "image/jpeg")
            if path == "/api/processes":
                return self._json(HTTPStatus.OK, {"ok": True, "processes": self.backend.processes()})
            if path == "/api/commands":
                cmds = [{"name": n, "label": s.get("label", n), "confirm": bool(s.get("confirm", False))}
                        for n, s in self.cfg["commands"].items()]
                return self._json(HTTPStatus.OK, {"ok": True, "commands": cmds})
        except ActionError as exc:
            return self._err(HTTPStatus.INTERNAL_SERVER_ERROR, str(exc))
        except Exception as exc:  # noqa: BLE001
            log.exception("Erreur GET %s", path)
            return self._err(HTTPStatus.INTERNAL_SERVER_ERROR, f"Erreur interne : {exc}")
        self._err(HTTPStatus.NOT_FOUND, "Introuvable")

    def do_POST(self) -> None:
        if not self._client_allowed():
            return self._err(HTTPStatus.FORBIDDEN, "Adresse source non autorisée")
        path = urlparse(self.path).path
        if not self._authorized():
            return
        data = self._body()
        if data is None:
            return
        try:
            if path == "/api/action":
                action = data.get("action")
                if action not in ACTIONS:
                    return self._err(HTTPStatus.BAD_REQUEST, f"Action invalide. Valides : {', '.join(ACTIONS)}")
                delay = data.get("delay", self.cfg["shutdown_delay_seconds"])
                if not isinstance(delay, int) or not 0 <= delay <= 86400:
                    return self._err(HTTPStatus.BAD_REQUEST, "delay doit être un entier 0..86400")
                log.info("Action %s (delay=%s)", action, delay)
                self.backend.action(action, delay)
                return self._json(HTTPStatus.OK, {"ok": True, "action": action})
            if path == "/api/processes/kill":
                pid = data.get("pid")
                if not isinstance(pid, int) or isinstance(pid, bool) or pid <= 4:
                    return self._err(HTTPStatus.BAD_REQUEST, "pid invalide")
                log.info("Kill pid %s", pid)
                self.backend.kill(pid)
                return self._json(HTTPStatus.OK, {"ok": True})
            if path == "/api/open":
                url = data.get("url")
                if not isinstance(url, str) or len(url) > 2048 or urlparse(url).scheme not in ("http", "https") \
                        or not urlparse(url).netloc:
                    return self._err(HTTPStatus.BAD_REQUEST, "URL http(s) valide requise")
                self.backend.open_url(url)
                return self._json(HTTPStatus.OK, {"ok": True})
            if path == "/api/commands/run":
                name = data.get("name")
                spec = self.cfg["commands"].get(name) if isinstance(name, str) else None
                if spec is None:
                    return self._err(HTTPStatus.NOT_FOUND, "Commande inconnue")
                log.info("Commande %s", name)
                res = self.backend.run_command(spec["cmd"], self.cfg["command_timeout_seconds"])
                return self._json(HTTPStatus.OK, {"ok": True, **res})
        except ActionError as exc:
            return self._err(HTTPStatus.INTERNAL_SERVER_ERROR, str(exc))
        except Exception as exc:  # noqa: BLE001
            log.exception("Erreur POST %s", path)
            return self._err(HTTPStatus.INTERNAL_SERVER_ERROR, f"Erreur interne : {exc}")
        self._err(HTTPStatus.NOT_FOUND, "Introuvable")


class DualStackServer(ThreadingHTTPServer):
    daemon_threads = True

    def server_bind(self) -> None:
        if self.address_family == socket.AF_INET6:
            try:
                self.socket.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 0)
            except (OSError, AttributeError):
                pass
        super().server_bind()


def build_server(cfg: dict[str, Any], backend: Backend) -> ThreadingHTTPServer:
    handler = type("BoundHandler", (Handler,), {"cfg": cfg, "backend": backend, "limiter": FailLimiter()})
    host = cfg["host"]
    family = socket.AF_INET6 if ":" in host else socket.AF_INET
    server_cls = type("Server", (DualStackServer,), {"address_family": family})
    return server_cls((host, cfg["port"]), handler)


# --------------------------------------------------------------------------- pairing
def tailscale_ip() -> str | None:
    candidates = ["tailscale"]
    if IS_WINDOWS:
        candidates.insert(0, r"C:\Program Files\Tailscale\tailscale.exe")
    for exe in candidates:
        try:
            proc = subprocess.run([exe, "ip", "-4"], capture_output=True, timeout=10, creationflags=_NO_WINDOW)
        except (OSError, subprocess.TimeoutExpired):
            continue
        ip = _decode(proc.stdout).strip().splitlines()
        if proc.returncode == 0 and ip:
            return ip[0].strip()
    return None


def pairing(cfg: dict[str, Any], host: str | None) -> str:
    host = host or tailscale_ip() or socket.gethostname()
    url = f"http://{host}:{cfg['port']}/#token={cfg['token']}"
    print("\nURL d'appairage (à ouvrir sur le téléphone, Tailscale connecté) :\n")
    print("   " + url + "\n")
    try:
        import qrcode  # type: ignore
        qr = qrcode.QRCode(border=1)
        qr.add_data(url)
        qr.make(fit=True)
        qr.print_ascii(invert=True)
    except ImportError:
        print("(pip install qrcode pour afficher un QR code)")
    except UnicodeEncodeError:
        print("(console incompatible avec le QR : utilise l'URL ci-dessus)")
    return url


# --------------------------------------------------------------------------- main
def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description="RemotePC agent")
    ap.add_argument("--config", type=Path, default=BASE_DIR / "config.json")
    ap.add_argument("--pairing", action="store_true", help="Affiche l'URL/QR d'appairage et quitte")
    ap.add_argument("--host", help="Hôte à utiliser dans l'URL d'appairage")
    ap.add_argument("--dry-run", action="store_true", help="Simule les actions système")
    ap.add_argument("--log-file", type=Path)
    args = ap.parse_args(argv)
    for stream in (sys.stdout, sys.stderr):
        if stream is not None and hasattr(stream, "reconfigure"):
            try:
                stream.reconfigure(encoding="utf-8", errors="replace")
            except (OSError, ValueError):
                pass

    handlers: list[logging.Handler] = []
    if args.log_file:
        from logging.handlers import RotatingFileHandler
        handlers.append(RotatingFileHandler(args.log_file, maxBytes=1_000_000, backupCount=3, encoding="utf-8"))
    if sys.stderr is not None:
        handlers.append(logging.StreamHandler())
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s",
                        handlers=handlers or [logging.NullHandler()])

    try:
        cfg = load_config(args.config)
    except ConfigError as exc:
        log.error("%s", exc)
        if sys.stderr is not None:
            print(f"Erreur : {exc}", file=sys.stderr)
        return 2

    if args.pairing:
        pairing(cfg, args.host)
        return 0

    backend = make_backend(args.dry_run)
    try:
        server = build_server(cfg, backend)
    except OSError as exc:
        log.error("Impossible d'écouter sur %s:%s : %s", cfg["host"], cfg["port"], exc)
        return 3
    log.info("RemotePC %s en écoute sur %s:%s (backend=%s)", VERSION, cfg["host"], cfg["port"], backend.name)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
