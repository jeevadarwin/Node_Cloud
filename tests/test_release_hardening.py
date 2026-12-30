import json
import os
import sys

from fastapi.testclient import TestClient

import backend.core.auth as auth_mod
from backend.app import app


def test_admin_csrf_origin_and_host_validation(isolated_env):
    # GET /admin from localhost succeeds and injects the CSRF meta tag
    raw_local = TestClient(app, client=("127.0.0.1", 51234))
    page = raw_local.get("/admin")
    assert page.status_code == 200
    assert 'meta name="admin-csrf-token"' in page.text
    assert auth_mod.get_admin_csrf_token() in page.text

    # State-changing admin request without X-Admin-CSRF is rejected with 403
    no_csrf = raw_local.post(
        "/api/admin/devices/pair",
        json={"device_name": "EvilTab", "role": "admin", "expires_days": 1},
    )
    assert no_csrf.status_code == 403
    assert no_csrf.json().get("error") == "admin_csrf_failed"

    # Cross-site Origin is rejected even if CSRF header were guessed/present
    bad_origin = raw_local.post(
        "/api/admin/devices/pair",
        headers={
            "Origin": "https://evil.example",
            "X-Admin-CSRF": auth_mod.get_admin_csrf_token(),
        },
        json={"device_name": "EvilOrigin", "role": "admin", "expires_days": 1},
    )
    assert bad_origin.status_code == 403
    assert bad_origin.json().get("error") == "invalid_origin"

    # Non-localhost Host header is rejected
    bad_host = raw_local.get("/api/admin/overview", headers={"Host": "evil.example:8000"})
    assert bad_host.status_code == 403


def test_cors_blocks_wildcard_and_allows_localhost(isolated_env):
    client = isolated_env["local_client"]

    evil_preflight = client.options(
        "/api/storage",
        headers={
            "Origin": "https://evil.example",
            "Access-Control-Request-Method": "GET",
        },
    )
    assert evil_preflight.headers.get("access-control-allow-origin") != "*"
    assert evil_preflight.headers.get("access-control-allow-origin") != "https://evil.example"

    local_preflight = client.options(
        "/api/storage",
        headers={
            "Origin": "http://127.0.0.1:8000",
            "Access-Control-Request-Method": "GET",
        },
    )
    assert local_preflight.headers.get("access-control-allow-origin") == "http://127.0.0.1:8000"


def test_secret_store_protected_on_disk(isolated_env):
    secret_path = auth_mod.SECRET_PATH
    assert secret_path.exists()
    raw = json.loads(secret_path.read_text(encoding="utf-8"))
    if sys.platform == "win32" and os.environ.get("SERVER_DISABLE_DPAPI") != "1":
        assert str(raw.get("signing_secret", "")).startswith("dpapi:")
        assert str(raw.get("sync_key", "")).startswith("dpapi:")
    else:
        mode = secret_path.stat().st_mode & 0o777
        assert mode == 0o600


def test_readonly_role_blocks_controls_and_transcoding(isolated_env):
    local = isolated_env["local_client"]
    remote = isolated_env["remote_client"]

    pair = local.post(
        "/api/admin/devices/pair",
        json={"device_name": "LivingRoomTV", "role": "read_only", "expires_days": 30},
    )
    assert pair.status_code == 200
    ro_headers = {"X-API-Key": pair.json()["token"]}

    for method, path, kwargs in [
        ("POST", "/api/cast/play", {"json": {}}),
        ("POST", "/api/cast/control", {"json": {"action": "pause"}}),
        ("POST", "/api/videos/1/transcode/start", {"json": {}}),
        ("DELETE", "/api/videos/transcode/job123", {}),
        ("POST", "/api/music/tracks/1/favorite", {}),
        ("POST", "/api/photos/check_existing", {"json": {"hashes": []}}),
    ]:
        res = remote.request(method, path, headers=ro_headers, **kwargs)
        assert res.status_code == 403, f"{method} {path} -> {res.status_code}: {res.text}"
        assert res.json().get("error") == "insufficient_role"


def test_default_tls_enabled_and_mtls_self_enrollment(isolated_env, monkeypatch, tmp_path):
    import backend.core.config as cfg_mod

    # With no config file or SERVER_TLS_ENABLED override, Local HTTPS defaults on and mTLS defaults off.
    monkeypatch.delenv("SERVER_TLS_ENABLED", raising=False)
    monkeypatch.delenv("SERVER_MTLS_ENABLED", raising=False)
    monkeypatch.setattr(cfg_mod, "CONFIG_PATH", tmp_path / "missing_config.json")
    monkeypatch.setattr(cfg_mod, "DATA_DIR", tmp_path)
    monkeypatch.setattr(cfg_mod, "BASE_DIR", tmp_path)
    loaded = cfg_mod._load_server_config()
    assert loaded[3] is True   # tls_enabled
    assert loaded[6] is False  # mtls_enabled

    # Paired read_only device can self-enroll an mTLS client certificate without deadlock.
    local = isolated_env["local_client"]
    remote = isolated_env["remote_client"]
    pair = local.post(
        "/api/admin/devices/pair",
        json={"device_name": "MtlsEnrollPhone", "role": "read_only", "expires_days": 30},
    )
    assert pair.status_code == 200
    tok = pair.json()["token"]

    enrolled = remote.post("/api/auth/client-cert", headers={"X-API-Key": tok})
    assert enrolled.status_code == 200, enrolled.text
    body = enrolled.json()
    assert body["ok"] is True
    assert "BEGIN CERTIFICATE" in body["cert_pem"]
    assert "BEGIN PRIVATE KEY" in body["key_pem"]


def test_gzip_json_compression_and_http_206_audio_streaming(isolated_env, monkeypatch):
    remote = isolated_env["remote_client"]
    headers = isolated_env["headers"]
    drv = isolated_env["drive"]
    drv_root = isolated_env["drv_root"]

    # Create many files so /api/files JSON exceeds the 512-byte GZip threshold
    for i in range(25):
        (drv_root / f"note_{i:02d}.txt").write_text("hello", encoding="utf-8")

    json_res = remote.get(
        f"/api/files?drive={drv}",
        headers={**headers, "Accept-Encoding": "gzip"},
    )
    assert json_res.status_code == 200
    assert json_res.headers.get("content-encoding") == "gzip"

    # Audio stream must serve clean HTTP 206 Partial Content without gzip compression
    audio_bytes = b"ID3" + bytes(range(256)) * 64
    (drv_root / "sample.flac").write_bytes(audio_bytes)

    range_res = remote.get(
        f"/api/stream?drive={drv}&path=sample.flac",
        headers={**headers, "Range": "bytes=100-355", "Accept-Encoding": "gzip"},
    )
    assert range_res.status_code == 206
    assert range_res.headers.get("accept-ranges") == "bytes"
    assert range_res.headers.get("content-range") == f"bytes 100-355/{len(audio_bytes)}"
    assert range_res.headers.get("content-length") == "256"
    assert range_res.headers.get("content-encoding") != "gzip"
    assert range_res.content == audio_bytes[100:356]

    # Bandwidth-saver mode falls back cleanly to original file when FFmpeg is absent
    monkeypatch.setattr("backend.services.streaming.find_ffmpeg", lambda: None)
    saver_fallback = remote.get(
        f"/api/stream?drive={drv}&path=sample.flac&quality=saver",
        headers=headers,
    )
    assert saver_fallback.status_code == 200
    assert saver_fallback.content == audio_bytes

