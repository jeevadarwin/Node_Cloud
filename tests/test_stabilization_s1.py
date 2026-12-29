import logging
from pathlib import Path

import backend.core.auth as auth_mod
import backend.core.database as db_mod
import backend.services.health as health_mod


def test_video_thumbnail_id_mismatch_and_dedup_recent_items(isolated_env):
    remote = isolated_env["remote_client"]
    headers = isolated_env["headers"]
    drv = isolated_env["drive"]
    drv_root: Path = isolated_env["drv_root"]

    vid1 = drv_root / "Media" / "clip_matched.mp4"
    vid1.parent.mkdir(parents=True, exist_ok=True)
    vid1.write_bytes(b"\x00\x00\x00\x18ftypmp42" + b"\x00" * 512)

    vid2 = drv_root / "Photos" / "gallery_only.mp4"
    vid2.parent.mkdir(parents=True, exist_ok=True)
    vid2.write_bytes(b"\x00\x00\x00\x18ftypmp42" + b"\x00" * 512)

    with db_mod.get_db() as conn:
        conn.execute(
            """
            INSERT INTO media (id, drive, rel_path, filename, media_type, taken_at, file_size, hash, indexed_at)
            VALUES (12870, ?, 'Media/clip_matched.mp4', 'clip_matched.mp4', 'video', '2026-12-27 10:00:00', 536, 'hv1', '2026-12-27 10:00:00')
            """,
            (drv,),
        )
        conn.execute(
            """
            INSERT INTO videos (id, drive, rel_path, title, file_path, folder_category, size_bytes, added_at)
            VALUES (67, ?, 'Media/clip_matched.mp4', 'clip_matched', ?, 'Media', 536, '2026-12-27 10:01:00')
            """,
            (drv, str(vid1)),
        )
        conn.execute(
            """
            INSERT INTO media (id, drive, rel_path, filename, media_type, taken_at, file_size, hash, indexed_at)
            VALUES (12871, ?, 'Photos/gallery_only.mp4', 'gallery_only.mp4', 'video', '2026-12-27 09:00:00', 536, 'hv2', '2026-12-27 09:00:00')
            """,
            (drv,),
        )
        conn.commit()

    dash = remote.get("/api/dashboard", headers=headers)
    assert dash.status_code == 200, dash.text
    recent = dash.json()["recently_added"]

    matched_items = [x for x in recent if x.get("rel_path") == "Media/clip_matched.mp4"]
    assert len(matched_items) == 1
    assert matched_items[0]["video_id"] == 67
    assert matched_items[0]["thumbnail_url"] == "/api/videos/67/thumbnail"

    gallery_only = [x for x in recent if x.get("rel_path") == "Photos/gallery_only.mp4"]
    assert len(gallery_only) == 1
    assert gallery_only[0]["video_id"] is None
    assert gallery_only[0]["thumbnail_url"] == "/api/photos/12871/thumb"


def test_storage_health_unknown_when_smart_missing_and_offline(isolated_env, monkeypatch):
    import shutil
    from types import SimpleNamespace

    remote = isolated_env["remote_client"]
    headers = isolated_env["headers"]

    monkeypatch.setattr(health_mod, "_query_windows_disk_health", lambda: {})
    monkeypatch.setattr(shutil, "disk_usage", lambda _p: SimpleNamespace(total=1000, used=500, free=500))
    res = remote.get("/api/storage/health?refresh=true", headers=headers)
    assert res.status_code == 200, res.text
    drv_info = res.json()["drives"][0]
    assert drv_info["available"] is True
    assert drv_info["health_status"] == "Unknown"

    # Disconnected drive -> Offline
    health_mod.DRIVES["OFFLINE_DRV"] = str(isolated_env["tmp_path"] / "DoesNotExist")
    res2 = remote.get("/api/storage/health?refresh=true", headers=headers)
    assert res2.status_code == 200
    off_drv = next(d for d in res2.json()["drives"] if d["drive"] == "OFFLINE_DRV")
    assert off_drv["available"] is False
    assert off_drv["health_status"] == "Offline"


def test_real_backup_timestamps_and_db_failure_persistence(isolated_env):
    remote = isolated_env["remote_client"]
    headers = isolated_env["headers"]
    drv = isolated_env["drive"]
    drv_root: Path = isolated_env["drv_root"]

    old_photo = drv_root / "Photos" / "old_2022.jpg"
    old_photo.parent.mkdir(parents=True, exist_ok=True)
    old_photo.write_bytes(b"img")

    with db_mod.get_db() as conn:
        conn.execute(
            """
            INSERT INTO media (drive, rel_path, filename, media_type, taken_at, file_size, hash)
            VALUES (?, 'Photos/old_2022.jpg', 'old_2022.jpg', 'image', '2022-01-01 00:00:00', 3, 'h2022')
            """,
            (drv,),
        )
        conn.commit()

    sync_res = remote.post(
        "/api/backups/sync-runs",
        json={
            "started_at": "2026-12-27 12:00:00",
            "completed_at": "2026-12-27 12:01:00",
            "files_scanned": 5,
            "files_uploaded": 2,
            "files_skipped": 3,
            "files_failed": 0,
            "verified_bytes": 2048,
            "status": "success",
        },
        headers=headers,
    )
    assert sync_res.status_code == 200, sync_res.text

    health_mod.record_backup_run(
        "db_backup",
        "failed",
        started_at="2026-12-27 12:05:00",
        completed_at="2026-12-27 12:05:01",
        error_message="Disk full during backup",
    )

    h = remote.get("/api/storage/health?refresh=true", headers=headers)
    assert h.status_code == 200
    bs = h.json()["backup_status"]
    assert bs["phone_media_backup"]["last_successful_at"] == "2026-12-27 12:01:00"
    assert bs["last_phone_backup_at"] == "2026-12-27 12:01:00"
    assert bs["database_backup"]["last_status"] == "failed"
    assert "Disk full" in (bs["database_backup"]["last_error"] or "")

    hist = remote.get("/api/backups/history?limit=10", headers=headers)
    assert hist.status_code == 200
    assert len(hist.json()["items"]) >= 2


def test_sanitized_401_reasons_never_log_raw_secrets(isolated_env, caplog):
    remote = isolated_env["remote_client"]

    # Missing credentials
    r_miss = remote.get("/api/storage")
    assert r_miss.status_code == 401
    assert r_miss.json()["reason"] == "missing_credentials"

    # Invalid token
    bad_tok = "super_secret_invalid_token_987654321"
    with caplog.at_level(logging.WARNING):
        r_inv = remote.get("/api/storage", headers={"X-API-Key": bad_tok})
    assert r_inv.status_code == 401
    assert r_inv.json()["reason"] == "invalid_token"
    assert bad_tok not in caplog.text

    # Revoked device
    dev, rev_tok = auth_mod.mint_device_token("RevokedPhone")
    auth_mod.revoke_device_token(dev["id"])
    r_rev = remote.get("/api/storage", headers={"X-API-Key": rev_tok})
    assert r_rev.status_code == 401
    assert r_rev.json()["reason"] == "device_revoked"


def test_sql_wildcard_folder_safety_move_rename_trash(isolated_env):
    remote = isolated_env["remote_client"]
    headers = isolated_env["headers"]
    drv = isolated_env["drive"]
    drv_root: Path = isolated_env["drv_root"]

    folders = ["proj_1", "projX1", "100% done", "1000 done", "தமிழ்_notes"]
    for fn in folders:
        d = drv_root / fn
        d.mkdir(parents=True, exist_ok=True)
        img = d / "pic.jpg"
        img.write_bytes(b"img")
        with db_mod.get_db() as conn:
            conn.execute(
                """
                INSERT INTO media (drive, rel_path, filename, media_type, taken_at, file_size, hash)
                VALUES (?, ?, 'pic.jpg', 'image', '2026-12-27 10:00:00', 3, ?)
                """,
                (drv, f"{fn}/pic.jpg", f"hash_{fn}"),
            )
            conn.commit()

    # Rename proj_1 -> proj_renamed
    r_ren = remote.post(
        "/api/rename",
        json={"drive": drv, "path": "proj_1", "new_name": "proj_renamed"},
        headers=headers,
    )
    assert r_ren.status_code == 200, r_ren.text

    # Trash 100% done
    r_del = remote.delete(f"/api/files?drive={drv}&path=100%25%20done", headers=headers)
    assert r_del.status_code == 200, r_del.text

    with db_mod.get_db() as conn:
        rels = {r["rel_path"] for r in conn.execute("SELECT rel_path FROM media").fetchall()}

    assert "proj_renamed/pic.jpg" in rels
    assert "proj_1/pic.jpg" not in rels
    assert "100% done/pic.jpg" not in rels
    # Sibling wildcard-colliding folders must be 100% untouched!
    assert "projX1/pic.jpg" in rels
    assert "1000 done/pic.jpg" in rels
    assert "தமிழ்_notes/pic.jpg" in rels
    assert (drv_root / "projX1" / "pic.jpg").exists()
    assert (drv_root / "1000 done" / "pic.jpg").exists()
    assert (drv_root / "தமிழ்_notes" / "pic.jpg").exists()
