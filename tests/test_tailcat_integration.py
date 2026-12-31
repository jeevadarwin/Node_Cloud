import base64
import io
import json
import queue
import time
from pathlib import Path

from backend.core import auth as auth_mod
from backend.routers.admin import encode_pairing_token
from backend.services import tunnel as tunnel_mod


def test_nc1_pairing_contains_tailcat_without_legacy_json_exposure(isolated_env, monkeypatch):
    address = "tc" + "A" * 44
    from backend.services import tunnel as tunnel_mod

    monkeypatch.setattr(tunnel_mod.tunnel_manager, "pairing_tailcat_address", lambda: address)
    response = isolated_env["local_client"].post(
        "/api/admin/devices/pair",
        json={"device_name": "TailcatPhone", "host_ip": "127.0.0.1"},
    )
    assert response.status_code == 200
    data = response.json()
    assert address not in data["qr_payload"]
    encoded = data["pairing_token"][4:]
    decoded = json.loads(base64.urlsafe_b64decode(encoded + "=" * (-len(encoded) % 4)))
    assert decoded["tc"] == address
    assert decoded["di"] == data["device"]["id"]
    assert address not in json.dumps(data["device"])


def test_pairing_encoder_keeps_old_tokens_and_tailcat_is_redacted():
    base = {"server_id": "sid", "token": "secret", "local_url": "http://127.0.0.1:8000"}
    legacy = encode_pairing_token(base)
    old_body = legacy[4:]
    old_data = json.loads(base64.urlsafe_b64decode(old_body + "=" * (-len(old_body) % 4)))
    assert old_data["v"] == 1
    assert "tc" not in old_data
    assert "di" not in old_data

    address = "tc" + "b" * 48
    newer = encode_pairing_token({**base, "tc": address})
    body = newer[4:]
    data = json.loads(base64.urlsafe_b64decode(body + "=" * (-len(body) % 4)))
    assert data["tc"] == address
    assert address not in auth_mod.redact_secret_text(f"tailcat ready {address}")


def test_tailcat_identity_uses_protected_secret_store(isolated_env):
    address = "tc" + "C" * 44
    auth_mod.set_tailcat_identity("nodekey:private-test", "privkey:psk-test", address)
    private_key, psk, stored_address = auth_mod.get_tailcat_identity()
    assert (private_key, psk, stored_address) == (
        "nodekey:private-test", "privkey:psk-test", address
    )
    disk = json.loads(auth_mod.SECRET_PATH.read_text(encoding="utf-8"))
    if auth_mod.sys.platform == "win32" and auth_mod.os.environ.get("SERVER_DISABLE_DPAPI") != "1":
        assert str(disk["tailcat_private_key"]).startswith("dpapi:")
        assert str(disk["tailcat_preshared_key"]).startswith("dpapi:")
        assert str(disk["tailcat_address"]).startswith("dpapi:")
    else:
        assert auth_mod.SECRET_PATH.stat().st_mode & 0o777 == 0o600
    auth_mod.set_tailcat_identity("", "", "")
    assert auth_mod.get_tailcat_identity() == ("", "", "")
    assert auth_mod.get_tailcat_region_id() == 0


def test_tailcat_region_id_pinned_persisted_cleared_and_redacted(isolated_env, monkeypatch, caplog):
    import backend.core.config as cfg_mod

    address = "tc" + "D" * 44
    auth_mod.set_tailcat_identity("nodekey:pin-priv", "privkey:pin-psk", "", region_id=0)
    assert auth_mod.get_tailcat_region_id() == 0

    class _StdinCapture(io.StringIO):
        def __init__(self, sink):
            super().__init__()
            self._sink = sink

        def close(self):
            val = self.getvalue()
            if val:
                self._sink.append(json.loads(val))
            super().close()

    class _StdoutStream:
        def __init__(self):
            self._q = queue.Queue()

        def push(self, obj):
            if obj is None:
                self._q.put("")
            else:
                self._q.put(json.dumps(obj) + "\n")

        def readline(self):
            return self._q.get()

        def close(self):
            self._q.put("")

    class _FakeSidecar:
        _next_pid = 2000

        def __init__(self, stdin_sink):
            type(self)._next_pid += 1
            self.pid = type(self)._next_pid
            self.stdin = _StdinCapture(stdin_sink)
            self.stdout = _StdoutStream()
            self._rc = None

        def poll(self):
            return self._rc

        def terminate(self):
            if self._rc is None:
                self._rc = 0
                self.stdout.push(None)

        def kill(self):
            if self._rc is None:
                self._rc = -9
                self.stdout.push(None)

        def wait(self, timeout=None):
            if self._rc is None:
                self._rc = 0
            return self._rc

    stdin_calls = []
    procs = []

    def fake_popen(cmd, **kwargs):
        p = _FakeSidecar(stdin_calls)
        procs.append(p)
        p.stdout.push({"type": "ready", "address": address, "region_id": 9})
        return p

    monkeypatch.setattr(cfg_mod, "get_tunnel_config", lambda: {
        "provider": "tailcat", "binary_path": "", "auto_start": False, "rathole_config_path": ""
    })
    monkeypatch.setattr(tunnel_mod, "resolve_tunnel_binary", lambda name, configured="": (Path("tailcat-sidecar.exe"), "mock"))

    mgr = tunnel_mod.TunnelManager(popen_factory=fake_popen)
    mgr._tailcat_unhealthy_grace_sec = 0.05
    mgr._tailcat_restart_delay_base = 0.01

    try:
        # First startup: no region_id sent yet; sidecar selects Region 9 and manager persists it
        st1 = mgr.start()
        assert st1["running"] is True
        assert auth_mod.get_tailcat_region_id() == 9
        assert "region_id" not in stdin_calls[0]
        assert mgr.pairing_tailcat_address() == address

        # Restart after stop: persisted region_id=9 is passed back over stdin
        mgr.stop()
        st2 = mgr.start()
        assert st2["running"] is True
        assert stdin_calls[1]["region_id"] == 9
        assert stdin_calls[1]["private_key"] == "nodekey:pin-priv"
        assert stdin_calls[1]["preshared_key"] == "privkey:pin-psk"

        # Simulate laptop sleep/wake event on running sidecar -> auto-restart with same pinned identity + region_id
        procs[1].stdout.push({"type": "status", "path": "offline", "healthy": False, "sleep_resume": True})
        deadline = time.monotonic() + 3.0
        while len(procs) < 3 and time.monotonic() < deadline:
            time.sleep(0.02)
        assert len(procs) >= 3
        assert stdin_calls[2]["private_key"] == "nodekey:pin-priv"
        assert stdin_calls[2]["preshared_key"] == "privkey:pin-psk"
        assert stdin_calls[2]["region_id"] == 9

        # Rotation clears pinned tailcat_region_id and old keys before re-selecting
        mgr.stop()
        set_before = auth_mod.get_tailcat_region_id()
        assert set_before == 9
        mgr.rotate_tailcat_identity()
        assert auth_mod.get_tailcat_identity() == ("", "", "")
        assert auth_mod.get_tailcat_region_id() == 0

        # Raw tc... address must never appear in persisted secret disk plaintext or log redaction
        disk = json.loads(auth_mod.SECRET_PATH.read_text(encoding="utf-8"))
        assert "tailcat_region_id" not in disk
        for record_text in [caplog.text, auth_mod.redact_secret_text(f"err {address}")]:
            assert address not in record_text
    finally:
        mgr.stop()

