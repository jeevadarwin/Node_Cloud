import base64
import io
import json
import secrets
import time
from pathlib import Path

import httpx
import pytest

import backend.core.auth as auth_mod
import backend.core.config as cfg_mod
import backend.services.tunnel as tunnel_mod
from backend.services.tunnel import TunnelManager
from backend.services.url_sync import (
    configure_github_gist_sync,
    decrypt_sync_payload,
    encrypt_sync_payload,
    normalize_gist_raw_url,
)


class _FakePipe:
    def __init__(self, lines: list[str]) -> None:
        self._buf = io.StringIO("".join(lines))

    def readline(self) -> str:
        return self._buf.readline()

    def close(self) -> None:
        self._buf.close()


class _FakeProc:
    def __init__(self, stderr_lines: list[str]) -> None:
        self.pid = 51515
        self.stderr = _FakePipe(stderr_lines)
        self.stdout = _FakePipe([])
        self._rc = None
        self.terminated = False

    def poll(self):
        return self._rc

    def terminate(self) -> None:
        self.terminated = True
        self._rc = 0

    def wait(self, timeout=None) -> int:
        if self._rc is None:
            self._rc = 0
        return self._rc


def test_online_toggle_installs_and_toggles_cloudflared(isolated_env, monkeypatch):
    local = isolated_env["local_client"]
    installed_paths: list[Path] = []
    fake_proc = _FakeProc(
        stderr_lines=[
            "2026-12-28T09:00:00Z INF https://auto-cloud-1234.trycloudflare.com\n",
        ]
    )

    def _mock_download(dest_tmp: Path) -> None:
        dest_tmp.parent.mkdir(parents=True, exist_ok=True)
        dest_tmp.write_bytes(b"MZ-mock-cloudflared-binary")
        installed_paths.append(dest_tmp)

    # Isolate resolution away from any system-installed cloudflared on the host machine
    monkeypatch.setattr(tunnel_mod.shutil, "which", lambda _name: None)
    monkeypatch.setattr(tunnel_mod, "_standard_windows_candidates", lambda _prov: [])

    mgr = TunnelManager(
        popen_factory=lambda cmd, **kw: fake_proc,
        download_fn=_mock_download,
    )
    monkeypatch.setattr(tunnel_mod, "tunnel_manager", mgr)
    import backend.routers.admin as admin_mod

    monkeypatch.setattr(admin_mod, "tunnel_manager", mgr)

    try:
        res_on = local.post("/api/admin/online/toggle", json={"enabled": True})
        assert res_on.status_code == 200, res_on.text

        # Wait for background install + start + stderr parse
        deadline = time.monotonic() + 3.0
        st = res_on.json()
        while time.monotonic() < deadline and st.get("status") != "online":
            time.sleep(0.05)
            st = local.get("/api/admin/tunnel/status").json()

        assert st["provider"] == "cloudflared"
        assert st["auto_start"] is True
        assert st["running"] is True
        assert st["status"] == "online"
        assert st["active_remote_url"] == "https://auto-cloud-1234.trycloudflare.com"
        assert installed_paths and not installed_paths[0].exists()
        assert (cfg_mod.BIN_DIR / ("cloudflared.exe" if tunnel_mod.sys.platform == "win32" else "cloudflared")).is_file()

        cfg_saved = json.loads(isolated_env["cfg_path"].read_text(encoding="utf-8"))
        assert cfg_saved["tunnel"]["provider"] == "cloudflared"
        assert cfg_saved["tunnel"]["auto_start"] is True

        res_off = local.post("/api/admin/online/toggle", json={"enabled": False})
        assert res_off.status_code == 200
        off_body = res_off.json()
        assert off_body["running"] is False
        assert off_body["auto_start"] is False
        assert fake_proc.terminated is True
    finally:
        mgr.stop()


def test_aes_gcm_sync_roundtrip_tamper_and_gist_pointer(isolated_env):
    key_b64 = base64.urlsafe_b64encode(secrets.token_bytes(32)).decode("ascii")
    payload = {
        "remote_url": "https://quick-tunnel-99.trycloudflare.com",
        "server_id": "srv-uuid-99",
        "updated_at": 1798400111,
    }
    env = encrypt_sync_payload(payload, key_b64)
    assert env["v"] == 1
    assert decrypt_sync_payload(env, key_b64) == payload

    # Wrong key fails
    wrong_key = base64.urlsafe_b64encode(secrets.token_bytes(32)).decode("ascii")
    with pytest.raises(ValueError):
        decrypt_sync_payload(env, wrong_key)

    # Tampered ciphertext fails authentication tag check
    ct_bytes = bytearray(base64.urlsafe_b64decode(env["ct"] + "=="))
    ct_bytes[0] ^= 0xFF
    tampered = {"v": 1, "iv": env["iv"], "ct": base64.urlsafe_b64encode(bytes(ct_bytes)).decode("ascii")}
    with pytest.raises(ValueError):
        decrypt_sync_payload(tampered, key_b64)

    # Raw gist URL normalization removes commit SHA so mobile always gets latest
    raw_with_sha = "https://gist.githubusercontent.com/alice/abc123def456/raw/9876543210fedcba/nodecloud_route.json"
    assert (
        normalize_gist_raw_url(raw_with_sha)
        == "https://gist.githubusercontent.com/alice/abc123def456/raw/nodecloud_route.json"
    )

    # Configure Gist sync via mocked httpx.Client
    posted: dict = {}

    def _handler(req: httpx.Request) -> httpx.Response:
        posted["method"] = req.method
        posted["url"] = str(req.url)
        posted["body"] = json.loads(req.content.decode("utf-8"))
        return httpx.Response(
            201,
            json={
                "id": "gist777",
                "files": {
                    "nodecloud_route.json": {
                        "raw_url": "https://gist.githubusercontent.com/alice/gist777/raw/commitabc/nodecloud_route.json"
                    }
                },
            },
        )

    cfg_mod.REMOTE_URL = "https://quick-tunnel-99.trycloudflare.com"
    gh_pat = "ghp_secret_gist_token_123456"
    with httpx.Client(transport=httpx.MockTransport(_handler)) as mock_cli:
        sync_res = configure_github_gist_sync(gh_pat, client=mock_cli)

    assert sync_res["enabled"] is True
    assert sync_res["gist_id"] == "gist777"
    assert sync_res["sync_pointer_url"] == "https://gist.githubusercontent.com/alice/gist777/raw/nodecloud_route.json"
    assert gh_pat not in json.dumps(sync_res)

    # Verify stored envelope in the Gist decrypts cleanly with server sync_key
    stored_env = json.loads(posted["body"]["files"]["nodecloud_route.json"]["content"])
    dec = decrypt_sync_payload(stored_env, auth_mod.get_sync_key())
    assert dec["remote_url"] == "https://quick-tunnel-99.trycloudflare.com"
    assert dec["server_id"] == auth_mod.get_server_identity()["server_id"]

    # Pairing QR includes sync_pointer_url and sync_key
    local = isolated_env["local_client"]
    pair_res = local.post("/api/admin/devices/pair", json={"device_name": "AutoSyncPhone"})
    assert pair_res.status_code == 200
    qr = json.loads(pair_res.json()["qr_payload"])
    assert qr["sync_pointer_url"] == "https://gist.githubusercontent.com/alice/gist777/raw/nodecloud_route.json"
    assert qr["sync_key"] == auth_mod.get_sync_key()


def test_auth_me_returns_active_remote_url_and_delete_revoked_devices(isolated_env):
    local = isolated_env["local_client"]
    remote = isolated_env["remote_client"]

    cfg_mod.REMOTE_URL = "https://live-tunnel-xyz.trycloudflare.com"
    cfg_mod.set_url_sync_config(
        gist_id="g1",
        sync_pointer_url="https://gist.githubusercontent.com/u/g1/raw/nodecloud_route.json",
        cfg_path=isolated_env["cfg_path"],
    )

    me = remote.get("/api/auth/me", headers=isolated_env["headers"])
    assert me.status_code == 200, me.text
    me_data = me.json()
    assert me_data["active_remote_url"] == "https://live-tunnel-xyz.trycloudflare.com"
    assert me_data["sync_pointer_url"] == "https://gist.githubusercontent.com/u/g1/raw/nodecloud_route.json"
    assert me_data["sync_key"] == auth_mod.get_sync_key()

    # Create two more devices, revoke one, then clear revoked history
    p_active = local.post("/api/admin/devices/pair", json={"device_name": "ActivePhone"}).json()["device"]["id"]
    p_revoked = local.post("/api/admin/devices/pair", json={"device_name": "OldPhone"}).json()["device"]["id"]
    assert local.post(f"/api/admin/devices/{p_revoked}/revoke").status_code == 200

    clr = local.delete("/api/admin/devices/revoked")
    assert clr.status_code == 200
    assert clr.json()["deleted"] == 1

    remaining_names = [d["device_name"] for d in auth_mod.list_authorized_devices()]
    assert "ActivePhone" in remaining_names
    assert "OldPhone" not in remaining_names
    assert p_active in [d["id"] for d in auth_mod.list_authorized_devices()]
