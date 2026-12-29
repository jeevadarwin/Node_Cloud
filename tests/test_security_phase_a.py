import json
from datetime import datetime, timedelta, timezone
from pathlib import Path

import backend.core.config as cfg_mod
import backend.core.database as db_mod
import backend.routers.admin as admin_router_mod


def test_server_identity_on_ping_and_qr(isolated_env):
    local = isolated_env["local_client"]
    remote = isolated_env["remote_client"]

    p1 = remote.get("/api/ping")
    p2 = remote.get("/api/ping")
    assert p1.status_code == 200
    assert p2.status_code == 200
    d1 = p1.json()
    d2 = p2.json()
    assert d1["ok"] is True
    assert d1["auth_required"] is True
    assert isinstance(d1["server_id"], str) and len(d1["server_id"]) >= 16
    assert d1["server_id"] == d2["server_id"]
    assert d1["server_name"]

    pair = local.post(
        "/api/admin/devices/pair",
        json={
            "device_name": "Pixel9",
            "host_ip": "192.168.1.50",
            "role": "admin",
            "expires_days": 90,
        },
    )
    assert pair.status_code == 200, pair.text
    pj = pair.json()
    qr = json.loads(pj["qr_payload"])
    assert qr["server_id"] == d1["server_id"]
    assert qr["role"] == "admin"
    assert qr["token"] == pj["token"]


def test_read_only_role_enforcement(isolated_env):
    local = isolated_env["local_client"]
    remote = isolated_env["remote_client"]
    drv = isolated_env["drive"]

    pair = local.post(
        "/api/admin/devices/pair",
        json={"device_name": "FamilyTV", "role": "read_only", "expires_days": 30},
    )
    assert pair.status_code == 200
    ro_headers = {"X-API-Key": pair.json()["token"]}

    me = remote.get("/api/auth/me", headers=ro_headers)
    assert me.status_code == 200
    assert me.json()["role"] == "read_only"

    # Allowed reads & signing
    assert remote.get("/api/storage", headers=ro_headers).status_code == 200
    assert remote.get(f"/api/photos?drive={drv}", headers=ro_headers).status_code == 200
    assert remote.get("/api/music/library", headers=ro_headers).status_code == 200
    assert (
        remote.post("/api/auth/sign", headers=ro_headers, json={"path": "/api/storage"}).status_code
        == 200
    )

    # Blocked writes / deletes / admin-device ops
    for method, url, kwargs in [
        ("POST", "/api/mkdir", {"json": {"drive": drv, "path": "", "name": "Blocked"}}),
        ("POST", "/api/trash/empty", {}),
        ("POST", "/api/downloader/start", {"json": {"url": "https://example.com"}}),
        ("GET", "/api/devices", {}),
        ("GET", "/api/audit", {}),
    ]:
        resp = remote.request(method, url, headers=ro_headers, **kwargs)
        assert resp.status_code == 403, f"{method} {url} -> {resp.status_code}: {resp.text}"
        assert resp.json().get("error") == "insufficient_role"


def test_upload_only_role_enforcement(isolated_env):
    local = isolated_env["local_client"]
    remote = isolated_env["remote_client"]
    drv = isolated_env["drive"]

    pair = local.post(
        "/api/admin/devices/pair",
        json={"device_name": "BackupDrop", "role": "upload_only", "expires_days": 30},
    )
    assert pair.status_code == 200
    uo_headers = {"X-API-Key": pair.json()["token"]}

    me = remote.get("/api/auth/me", headers=uo_headers)
    assert me.status_code == 200
    assert me.json()["role"] == "upload_only"

    assert remote.get("/api/storage", headers=uo_headers).status_code == 200

    init_res = remote.post(
        "/api/uploads/init",
        headers=uo_headers,
        json={
            "drive": drv,
            "rel_dir": "",
            "filename": "drop_note.txt",
            "total_bytes": 5,
            "conflict_mode": "rename",
        },
    )
    assert init_res.status_code == 200, init_res.text

    for url in [f"/api/photos?drive={drv}", f"/api/files?drive={drv}", "/api/music/library", "/api/devices"]:
        resp = remote.get(url, headers=uo_headers)
        assert resp.status_code == 403, f"GET {url} -> {resp.status_code}"
        assert resp.json().get("error") == "insufficient_role"


def test_token_expiration_and_renewal_with_grace_window(isolated_env):
    local = isolated_env["local_client"]
    remote = isolated_env["remote_client"]

    # Token expiring in 5 days (< 14 days) triggers renewal recommendation
    pair = local.post(
        "/api/admin/devices/pair",
        json={"device_name": "ExpiringSoon", "role": "admin", "expires_days": 5},
    )
    assert pair.status_code == 200
    dev_id = pair.json()["device"]["id"]
    old_tok = pair.json()["token"]

    res = remote.get("/api/storage", headers={"X-API-Key": old_tok})
    assert res.status_code == 200
    assert res.headers.get("X-Token-Renew-Recommended") == "1"

    renew = remote.post("/api/auth/renew", headers={"X-API-Key": old_tok})
    assert renew.status_code == 200, renew.text
    new_tok = renew.json()["token"]
    assert new_tok != old_tok

    # Both new token and old token (inside 60s overlap window) are valid
    assert remote.get("/api/storage", headers={"X-API-Key": new_tok}).status_code == 200
    assert remote.get("/api/storage", headers={"X-API-Key": old_tok}).status_code == 200

    # Expire previous_token_expires_at -> old token must immediately fail with 401
    past = (datetime.now(timezone.utc) - timedelta(seconds=10)).isoformat()
    with db_mod.get_db() as conn:
        conn.execute(
            "UPDATE authorized_devices SET previous_token_expires_at = ? WHERE id = ?",
            (past, dev_id),
        )
        conn.commit()
    assert remote.get("/api/storage", headers={"X-API-Key": old_tok}).status_code == 401
    assert remote.get("/api/storage", headers={"X-API-Key": new_tok}).status_code == 200

    # Expire primary token -> 401 expired_token
    with db_mod.get_db() as conn:
        conn.execute(
            "UPDATE authorized_devices SET expires_at = ? WHERE id = ?",
            (past, dev_id),
        )
        conn.commit()
    expired_res = remote.get("/api/storage", headers={"X-API-Key": new_tok})
    assert expired_res.status_code == 401
    assert expired_res.json().get("error") == "expired_token"


def test_private_cache_headers_and_nosniff(isolated_env):
    remote = isolated_env["remote_client"]
    headers = isolated_env["headers"]
    drv = isolated_env["drive"]
    drv_root: Path = isolated_env["drv_root"]

    sample = drv_root / "sample_cache.txt"
    sample.write_text("hello node cloud", encoding="utf-8")

    st_res = remote.get("/api/storage", headers=headers)
    assert st_res.status_code == 200
    assert st_res.headers.get("X-Content-Type-Options") == "nosniff"
    assert st_res.headers.get("Cache-Control") == "private, no-store"

    stream_res = remote.get(
        f"/api/stream?drive={drv}&path=sample_cache.txt",
        headers=headers,
    )
    assert stream_res.status_code == 200
    assert stream_res.headers.get("X-Content-Type-Options") == "nosniff"
    cc = stream_res.headers.get("Cache-Control", "")
    assert "private" in cc and "public" not in cc
    assert "X-API-Key" in stream_res.headers.get("Vary", "")


def test_device_management_and_audit_log_redaction(isolated_env):
    local = isolated_env["local_client"]
    remote = isolated_env["remote_client"]
    headers = isolated_env["headers"]
    drv = isolated_env["drive"]

    pair = local.post(
        "/api/admin/devices/pair",
        json={"device_name": "AuditTarget", "role": "read_only", "expires_days": 30},
    ).json()
    dev_id = pair["device"]["id"]
    raw_tok = pair["token"]

    mk = remote.post(
        "/api/mkdir",
        headers=headers,
        json={"drive": drv, "path": "", "name": "AuditFolder"},
    )
    assert mk.status_code == 200, mk.text

    devs = remote.get("/api/devices", headers=headers)
    assert devs.status_code == 200
    ids = {d["id"]: d for d in devs.json()["devices"]}
    assert dev_id in ids
    assert ids[dev_id]["role"] == "read_only"

    audit = remote.get("/api/audit?limit=50", headers=headers)
    assert audit.status_code == 200
    logs_text = json.dumps(audit.json()["items"])
    assert raw_tok not in logs_text
    assert "device_paired" in logs_text

    rev = remote.post(f"/api/devices/{dev_id}/revoke", headers=headers)
    assert rev.status_code == 200
    assert remote.get("/api/storage", headers={"X-API-Key": raw_tok}).status_code == 401


def test_network_mode_toggle(isolated_env):
    local = isolated_env["local_client"]
    orig_host = cfg_mod.SERVER_HOST
    orig_mode = cfg_mod.NETWORK_MODE
    try:
        r1 = local.post("/api/admin/network-mode", json={"network_mode": "localhost_only"})
        assert r1.status_code == 200, r1.text
        assert r1.json()["network_mode"] == "localhost_only"
        assert r1.json()["host"] == "127.0.0.1"

        cfg_data = json.loads(Path(admin_router_mod.CONFIG_PATH).read_text(encoding="utf-8"))
        assert cfg_data["network_mode"] == "localhost_only"
        assert cfg_data["host"] == "127.0.0.1"

        r2 = local.post("/api/admin/network-mode", json={"network_mode": "trusted_lan"})
        assert r2.status_code == 200
        assert r2.json()["network_mode"] == "trusted_lan"
        assert r2.json()["host"] == "0.0.0.0"
    finally:
        cfg_mod.SERVER_HOST = orig_host
        cfg_mod.NETWORK_MODE = orig_mode
