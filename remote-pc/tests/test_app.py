"""Tests de l'agent RemotePC (backend dry-run, exécutables sous Linux/Windows)."""
import json
import sys
import tempfile
import threading
import unittest
import urllib.error
import urllib.request
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "agent"))
import app  # noqa: E402

TOKEN = "t" * 40


def write_cfg(**over):
    cfg = {"host": "127.0.0.1", "port": 0, "token": TOKEN,
           "commands": {"hello": {"label": "Hello", "cmd": ["echo", "hi"]}}}
    cfg.update(over)
    f = tempfile.NamedTemporaryFile("w", suffix=".json", delete=False, encoding="utf-8")
    json.dump(cfg, f)
    f.close()
    return Path(f.name)


class ConfigTests(unittest.TestCase):
    def test_valid(self):
        cfg = app.load_config(write_cfg())
        self.assertEqual(cfg["token"], TOKEN)
        self.assertTrue(cfg["_networks"])

    def test_short_token(self):
        with self.assertRaises(app.ConfigError):
            app.load_config(write_cfg(token="court"))

    def test_bad_network(self):
        with self.assertRaises(app.ConfigError):
            app.load_config(write_cfg(allowed_networks=["pas-une-ip"]))

    def test_bad_command(self):
        with self.assertRaises(app.ConfigError):
            app.load_config(write_cfg(commands={"x": {"cmd": "rm -rf /"}}))

    def test_missing_file(self):
        with self.assertRaises(app.ConfigError):
            app.load_config(Path("/nonexistent/config.json"))


class ParseTests(unittest.TestCase):
    def test_tasklist(self):
        txt = ('"System Idle Process","0","Services","0","8 K"\r\n'
               '"chrome.exe","1234","Console","1","250 432 K"\r\n'
               '"python.exe","99","Console","1","12,000 K"\r\n')
        res = app.parse_tasklist_csv(txt)
        self.assertEqual(res[0], {"name": "chrome.exe", "pid": 1234, "memory_kb": 250432})
        self.assertEqual(res[1]["memory_kb"], 12000)


class ServerTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.cfg = app.load_config(write_cfg())
        cls.backend = app.DryRunBackend()
        cls.srv = app.build_server(cls.cfg, cls.backend)
        cls.base = f"http://127.0.0.1:{cls.srv.server_address[1]}"
        threading.Thread(target=cls.srv.serve_forever, daemon=True).start()

    @classmethod
    def tearDownClass(cls):
        cls.srv.shutdown()
        cls.srv.server_close()

    def req(self, path, body=None, token=TOKEN):
        r = urllib.request.Request(self.base + path)
        if token:
            r.add_header("Authorization", "Bearer " + token)
        if body is not None:
            r.data = json.dumps(body).encode()
            r.add_header("Content-Type", "application/json")
        try:
            with urllib.request.urlopen(r, timeout=5) as resp:
                return resp.status, resp.headers.get("Content-Type"), resp.read()
        except urllib.error.HTTPError as e:
            return e.code, e.headers.get("Content-Type"), e.read()

    def test_index_public(self):
        code, ctype, body = self.req("/", token=None)
        self.assertEqual(code, 200)
        self.assertIn("text/html", ctype)
        self.assertIn(b"RemotePC", body)

    def test_static_assets(self):
        for p in ("/manifest.json", "/sw.js", "/icon.svg"):
            self.assertEqual(self.req(p, token=None)[0], 200, p)

    def test_auth_required(self):
        self.assertEqual(self.req("/api/status", token=None)[0], 401)
        self.assertEqual(self.req("/api/status", token="mauvais")[0], 401)

    def test_status(self):
        code, _, body = self.req("/api/status")
        data = json.loads(body)
        self.assertEqual(code, 200)
        self.assertTrue(data["ok"])
        self.assertIn("hostname", data)

    def test_actions(self):
        for a in app.ACTIONS:
            code, _, body = self.req("/api/action", {"action": a})
            self.assertEqual(code, 200, body)
        self.assertIn(("action", "shutdown", 5), self.backend.calls)

    def test_action_invalid(self):
        self.assertEqual(self.req("/api/action", {"action": "format_c"})[0], 400)
        self.assertEqual(self.req("/api/action", {"action": "shutdown", "delay": -1})[0], 400)
        self.assertEqual(self.req("/api/action", {"action": "shutdown", "delay": "5"})[0], 400)

    def test_kill(self):
        self.assertEqual(self.req("/api/processes/kill", {"pid": 1234})[0], 200)
        self.assertEqual(self.req("/api/processes/kill", {"pid": 4})[0], 400)
        self.assertEqual(self.req("/api/processes/kill", {"pid": True})[0], 400)
        self.assertEqual(self.req("/api/processes/kill", {"pid": "1"})[0], 400)

    def test_processes(self):
        code, _, body = self.req("/api/processes")
        self.assertEqual(code, 200)
        self.assertTrue(json.loads(body)["processes"])

    def test_open_url(self):
        self.assertEqual(self.req("/api/open", {"url": "https://example.org"})[0], 200)
        self.assertEqual(self.req("/api/open", {"url": "file:///C:/Windows"})[0], 400)
        self.assertEqual(self.req("/api/open", {"url": "javascript:alert(1)"})[0], 400)

    def test_commands(self):
        code, _, body = self.req("/api/commands")
        self.assertEqual(json.loads(body)["commands"][0]["name"], "hello")
        code, _, body = self.req("/api/commands/run", {"name": "hello"})
        self.assertEqual(code, 200)
        self.assertEqual(json.loads(body)["returncode"], 0)
        self.assertEqual(self.req("/api/commands/run", {"name": "inconnu"})[0], 404)

    def test_bad_json(self):
        r = urllib.request.Request(self.base + "/api/action", data=b"{pas du json",
                                   headers={"Authorization": "Bearer " + TOKEN})
        with self.assertRaises(urllib.error.HTTPError) as cm:
            urllib.request.urlopen(r, timeout=5)
        self.assertEqual(cm.exception.code, 400)

    def test_screenshot(self):
        code, ctype, body = self.req("/api/screenshot")
        try:
            import PIL  # noqa: F401
            self.assertEqual(code, 200)
            self.assertEqual(ctype, "image/jpeg")
            self.assertTrue(body.startswith(b"\xff\xd8"))
        except ImportError:
            self.assertEqual(code, 500)


class NetworkFilterTests(unittest.TestCase):
    def test_forbidden_source(self):
        cfg = app.load_config(write_cfg(allowed_networks=["100.64.0.0/10"]))
        srv = app.build_server(cfg, app.DryRunBackend())
        threading.Thread(target=srv.serve_forever, daemon=True).start()
        try:
            url = f"http://127.0.0.1:{srv.server_address[1]}/"
            with self.assertRaises(urllib.error.HTTPError) as cm:
                urllib.request.urlopen(url, timeout=5)
            self.assertEqual(cm.exception.code, 403)
        finally:
            srv.shutdown()
            srv.server_close()


class RateLimitTests(unittest.TestCase):
    def test_lockout(self):
        lim = app.FailLimiter(max_fail=3, window=60)
        for _ in range(3):
            self.assertFalse(lim.blocked("1.2.3.4"))
            lim.fail("1.2.3.4")
        self.assertTrue(lim.blocked("1.2.3.4"))
        self.assertFalse(lim.blocked("5.6.7.8"))


if __name__ == "__main__":
    unittest.main()
