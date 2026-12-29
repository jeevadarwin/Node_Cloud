import io
import json
import os
import subprocess
import sys
import time
from pathlib import Path

import backend.core.auth as auth_mod
import backend.core.config as cfg_mod
from backend.services.tunnel import TunnelManager, validate_binary_path


class _FakePipe:
    def __init__(self, lines: list[str]) -> None:
        self._buf = io.StringIO("".join(lines))

    def readline(self) -> str:
        return self._buf.readline()

    def close(self) -> None:
        self._buf.close()


class _FakeProc:
    def __init__(self, stderr_lines: list[str], stdout_lines: list[str] | None = None) -> None:
        self.pid = 42424
        self.stderr = _FakePipe(stderr_lines)
        self.stdout = _FakePipe(stdout_lines or [])
        self._rc = None
        self.terminated = False
        self.killed = False

    def poll(self):
        return self._rc

    def terminate(self) -> None:
        self.terminated = True
        self._rc = 0

    def kill(self) -> None:
        self.killed = True
        self._rc = -9

    def wait(self, timeout=None) -> int:
        if self._rc is None:
            self._rc = 0
        return self._rc


def test_validate_binary_path_rejects_shell_injection(tmp_path: Path):
    fake_exe = tmp_path / "cloudflared.exe"
    fake_exe.write_text("stub", encoding="utf-8")

    assert validate_binary_path(str(fake_exe)) == fake_exe.resolve()
    assert validate_binary_path(f"{fake_exe} && calc.exe") is None
    assert validate_binary_path(f"{fake_exe};whoami") is None
    assert validate_binary_path(f"{fake_exe} | dir") is None
    assert validate_binary_path('"' + str(fake_exe) + '"') is None
    assert validate_binary_path(str(tmp_path / "nonexistent.exe")) is None


def test_tunnel_manager_quick_tunnel_parses_url_and_cleans_up(isolated_env, tmp_path: Path):
    fake_exe = tmp_path / "cloudflared.exe"
    fake_exe.write_text("stub", encoding="utf-8")

    captured: dict = {}
    fake_proc = _FakeProc(
        stderr_lines=[
            "2026-12-28T08:00:00Z INF +------------------------------------------------------------+\n",
            "2026-12-28T08:00:00Z INF |  https://gentle-breeze-8421.trycloudflare.com              |\n",
            "2026-12-28T08:00:00Z INF +------------------------------------------------------------+\n",
        ]
    )

    def _fake_popen(cmd, **kwargs):
        captured["cmd"] = cmd
        captured["kwargs"] = kwargs
        return fake_proc

    cfg_mod.set_tunnel_config(
        provider="cloudflared",
        binary_path=str(fake_exe),
        auto_start=False,
        cfg_path=isolated_env["cfg_path"],
    )

    mgr = TunnelManager(popen_factory=_fake_popen)
    try:
        st = mgr.start()
        assert st["running"] is True
        assert captured["kwargs"]["shell"] is False
        assert str(fake_exe.resolve()) == captured["cmd"][0]
        assert f"127.0.0.1:{cfg_mod.SERVER_PORT}" in " ".join(captured["cmd"])

        # Wait briefly for background stderr reader thread to parse the quick-tunnel URL
        deadline = time.monotonic() + 2.0
        while time.monotonic() < deadline and not cfg_mod.REMOTE_URL:
            time.sleep(0.05)

        assert cfg_mod.REMOTE_URL == "https://gentle-breeze-8421.trycloudflare.com"
        status_now = mgr.get_status()
        assert status_now["active_remote_url"] == "https://gentle-breeze-8421.trycloudflare.com"

        # Pairing QR reflects the live ephemeral quick-tunnel URL
        local_client = isolated_env["local_client"]
        pair_res = local_client.post(
            "/api/admin/devices/pair",
            json={"device_name": "TunnelPhone", "host_ip": "127.0.0.1", "role": "admin"},
        )
        assert pair_res.status_code == 200
        qr_data = json.loads(pair_res.json()["qr_payload"])
        assert qr_data["remote_url"] == "https://gentle-breeze-8421.trycloudflare.com"

        stopped = mgr.stop()
        assert fake_proc.terminated is True
        assert stopped["running"] is False
        assert cfg_mod.REMOTE_URL == ""
    finally:
        mgr.stop()


def test_tunnel_token_stored_in_secret_and_never_leaked(isolated_env, tmp_path: Path):
    local_client = isolated_env["local_client"]
    remote_client = isolated_env["remote_client"]
    fake_exe = tmp_path / "cloudflared.exe"
    fake_exe.write_text("stub", encoding="utf-8")

    # Non-localhost access to tunnel endpoints is strictly forbidden
    assert remote_client.get("/api/admin/tunnel/status").status_code == 403

    super_secret = "eyJhIjoiOTk5ODg4Nzc3In0.SUPER_SECRET_CF_TOKEN_ABC123"
    res = local_client.post(
        "/api/admin/tunnel/config",
        json={
            "provider": "cloudflared",
            "binary_path": str(fake_exe),
            "auto_start": True,
            "cloudflared_token": super_secret,
        },
    )
    assert res.status_code == 200
    body = res.json()
    assert body["has_cloudflared_token"] is True
    assert super_secret not in json.dumps(body)

    # Verify secret lives in server_secret.json (DPAPI-protected on Windows) and NOT in config.json
    cfg_raw = isolated_env["cfg_path"].read_text(encoding="utf-8")
    secret_raw = isolated_env["secret_path"].read_text(encoding="utf-8")
    secret_data = json.loads(secret_raw)
    assert super_secret not in cfg_raw
    assert secret_data.get("cloudflared_token")
    if sys.platform == "win32" and os.environ.get("SERVER_DISABLE_DPAPI") != "1":
        assert secret_data["cloudflared_token"].startswith("dpapi:")
        assert super_secret not in secret_raw
    else:
        assert super_secret in secret_raw
    assert auth_mod.get_cloudflared_token() == super_secret

    # GET /api/admin/tunnel/status and /api/admin/overview must never leak the token
    st_res = local_client.get("/api/admin/tunnel/status")
    assert st_res.status_code == 200
    assert super_secret not in st_res.text
    assert st_res.json()["has_cloudflared_token"] is True

    ov_res = local_client.get("/api/admin/overview")
    assert ov_res.status_code == 200
    assert super_secret not in ov_res.text

    # Redaction scrubs any accidental log inclusion
    assert super_secret not in auth_mod.redact_secret_text(f"token={super_secret}")

    # Named tunnel passes TUNNEL_TOKEN via env rather than CLI args
    captured: dict = {}
    fake_proc = _FakeProc(stderr_lines=[])
    mgr = TunnelManager(popen_factory=lambda cmd, **kw: (captured.update({"cmd": cmd, "kw": kw}) or fake_proc))
    try:
        mgr.start()
        assert super_secret not in " ".join(captured["cmd"])
        assert captured["kw"]["env"].get("TUNNEL_TOKEN") == super_secret
    finally:
        mgr.stop()
