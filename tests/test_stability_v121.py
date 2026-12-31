import json
import logging
import threading
import time
from pathlib import Path

from fastapi.testclient import TestClient

from backend import app as app_mod
from backend.core import auth as auth_mod
from backend.core import config as cfg_mod
from backend.core import database as db_mod
from backend.routers.admin import encode_pairing_token
from backend.services import scanner as scanner_mod


def test_loopback_http_admin_pair_uses_https_when_live_tls_active(isolated_env, monkeypatch):
    monkeypatch.setattr(cfg_mod, "TLS_ENABLED", False)
    cfg_mod.set_live_tls_enabled(True)
    try:
        client = TestClient(
            app_mod.app,
            client=("127.0.0.1", 51234),
            base_url="http://127.0.0.1:8001",
        )
        page = client.get("/admin")
        assert page.status_code == 200
        csrf = auth_mod.get_admin_csrf_token()
        pair = client.post(
            "/api/admin/devices/pair",
            headers={
                "Origin": "http://127.0.0.1:8001",
                "X-Admin-CSRF": csrf,
            },
            json={"device_name": "HotspotPhone", "host_ip": "127.0.0.1"},
        )
        assert pair.status_code == 200, pair.text
        data = pair.json()
        assert data["qr_payload"].startswith("{")
        qr_obj = json.loads(data["qr_payload"])
        assert qr_obj["local_url"].startswith("https://")
        assert qr_obj["tls_fingerprint"]

        token = encode_pairing_token(
            {"server_id": "s1", "token": "tok", "local_url": "http://127.0.0.1:8000", "tls_fingerprint": qr_obj["tls_fingerprint"]}
        )
        import base64
        body = token[4:]
        decoded = json.loads(base64.urlsafe_b64decode(body + "=" * (-len(body) % 4)))
        assert decoded["l"].startswith("https://")
    finally:
        cfg_mod.set_live_tls_enabled(None)


def test_contradictory_tls_and_mtls_config_normalized_and_rejected(isolated_env, monkeypatch):
    cfg_path = isolated_env["cfg_path"]
    cfg_path.write_text(json.dumps({"tls_enabled": False, "mtls_enabled": True}), encoding="utf-8")
    monkeypatch.delenv("SERVER_TLS_ENABLED", raising=False)
    monkeypatch.delenv("SERVER_MTLS_ENABLED", raising=False)
    monkeypatch.setattr(cfg_mod, "CONFIG_PATH", cfg_path)

    loaded = cfg_mod._load_server_config()
    # index 3 = tls_enabled, index 6 = mtls_enabled
    assert loaded[3] is False
    assert loaded[6] is False
    persisted = json.loads(cfg_path.read_text(encoding="utf-8"))
    assert persisted["mtls_enabled"] is False

    # Admin API rejects enabling mTLS while TLS is disabled.
    monkeypatch.setattr(cfg_mod, "TLS_ENABLED", False)
    res = isolated_env["local_client"].patch(
        "/api/admin/network",
        json={"mtls_enabled": True},
    )
    assert res.status_code == 400
    assert "HTTPS" in res.json()["detail"]

    # Enabling TLS then turning it back off automatically disables mTLS too.
    cfg_mod.set_tls_enabled(True, cfg_path=cfg_path)
    cfg_mod.set_network_security_config(mtls_enabled=True, cfg_path=cfg_path)
    assert cfg_mod.MTLS_ENABLED is True
    off = cfg_mod.set_tls_enabled(False, cfg_path=cfg_path)
    assert off["tls_enabled"] is False
    assert off["mtls_enabled"] is False


def test_db_init_before_scan_unavailable_drive_skipped_and_nonblocking_health(isolated_env, monkeypatch):
    app_mod.ensure_database_ready()
    assert app_mod._DB_READY_EVENT.is_set()
    with db_mod.get_db() as conn:
        tables = {
            r["name"]
            for r in conn.execute("SELECT name FROM sqlite_master WHERE type='table'").fetchall()
        }
    assert {"profiles", "media", "trash_items", "tracks", "videos", "books"} <= tables

    # Simulated unmounted/unavailable drive path (a regular file or non-existent folder for scanner)
    blocked_mount = isolated_env["tmp_path"] / "blocked_usb_file"
    blocked_mount.write_text("not a dir", encoding="utf-8")
    unscanned_missing = isolated_env["tmp_path"] / "never_created_usb"
    monkeypatch.setattr(
        cfg_mod,
        "DRIVES",
        {"OfflineUSB": str(blocked_mount / "Media"), "MissingUSB": str(unscanned_missing), **cfg_mod.DRIVES},
    )
    monkeypatch.setattr(db_mod, "DRIVES", cfg_mod.DRIVES)
    monkeypatch.setattr(scanner_mod, "DRIVES", cfg_mod.DRIVES)

    # ensure_drive_roots() skips uncreatable/blocked drives gracefully without raising
    db_mod.ensure_drive_roots()
    # Keep MissingUSB removed to verify scanner skips nonexistent drives without creating/crashing
    if unscanned_missing.exists():
        import shutil
        shutil.rmtree(unscanned_missing)
    assert isinstance(scanner_mod.scan_all_drives(), int)
    assert isinstance(scanner_mod.scan_all_music(), int)
    assert isinstance(scanner_mod.scan_all_videos(), int)
    assert not unscanned_missing.exists()

    # /api/health must respond immediately even while _db_lock is held by a heavy scan.
    held = threading.Event()
    release = threading.Event()

    def _hold_lock():
        with db_mod._db_lock:
            held.set()
            release.wait(timeout=2.0)

    t = threading.Thread(target=_hold_lock, daemon=True)
    t.start()
    assert held.wait(timeout=1.0)
    try:
        t0 = time.monotonic()
        r = isolated_env["remote_client"].get("/api/health")
        elapsed = time.monotonic() - t0
        assert r.status_code == 200
        assert r.json()["ok"] is True
        assert elapsed < 0.5
    finally:
        release.set()
        t.join(timeout=1.0)


def test_windows_disconnect_noise_filter_drops_winerror64():
    flt = app_mod._BenignSocketNoiseFilter()
    noisy = logging.LogRecord(
        "asyncio", logging.ERROR, __file__, 1,
        "Accept failed on a socket: [WinError 64] The specified network name is no longer available",
        (), None,
    )
    normal = logging.LogRecord(
        "asyncio", logging.INFO, __file__, 1,
        "Server listener ready on port 8000",
        (), None,
    )
    assert flt.filter(noisy) is False
    assert flt.filter(normal) is True
