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
