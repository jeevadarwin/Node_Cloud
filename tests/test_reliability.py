import io
import json
import logging
import os
import time
from datetime import datetime, timedelta
from pathlib import Path

from fastapi import UploadFile

import backend.core.auth as auth_mod
import backend.core.database as db_mod
import backend.services.scanner as scan_mod
import backend.services.trash as trash_mod
import backend.services.uploads as uploads_mod


def test_auth_security_and_log_redaction(isolated_env):
    local = isolated_env["local_client"]
    remote = isolated_env["remote_client"]
    headers = isolated_env["headers"]
    tok = isolated_env["token"]

    # Localhost-only /admin
    assert local.get("/admin").status_code == 200
    assert remote.get("/admin").status_code == 403
    assert remote.get("/api/admin/overview").status_code == 403

    # Raw ?token= rejected (401); X-API-Key accepted (200)
    assert remote.get(f"/api/storage?token={tok}").status_code == 401
    assert remote.get("/api/storage", headers=headers).status_code == 200

    # Signed URL scoped strictly to path and expires
    sign = remote.post("/api/auth/sign", headers=headers, json={"path": "/api/storage", "ttl_seconds": 300})
    assert sign.status_code == 200
    s = sign.json()
    assert remote.get(f"/api/storage?exp={s['exp']}&sig={s['sig']}").status_code == 200
    assert remote.get(f"/api/photos?exp={s['exp']}&sig={s['sig']}").status_code == 401
    assert remote.get(f"/api/storage?exp={int(time.time()) - 5}&sig={s['sig']}").status_code == 401

    # Revoke device token -> immediate 401
    pair = local.post("/api/admin/devices/pair", json={"device_name": "TempPhone", "host_ip": "192.168.1.9"}).json()
    dev_id = pair["device"]["id"]
    dev_tok = pair["token"]
    assert remote.get("/api/storage", headers={"X-API-Key": dev_tok}).status_code == 200
    assert local.post(f"/api/admin/devices/{dev_id}/revoke").status_code == 200
    assert remote.get("/api/storage", headers={"X-API-Key": dev_tok}).status_code == 401

    # Log redaction filter scrubs query token, sig, and headers
    buf = io.StringIO()
    h = logging.StreamHandler(buf)
    logger = logging.getLogger("uvicorn.access")
    logger.setLevel(logging.INFO)
    logger.addHandler(h)
    auth_mod.install_log_redaction()
    logger.info('%s - "GET /api/stream?token=%s&sig=deadbeef HTTP/1.1" 200', "10.0.0.2", tok)
    logger.info("X-API-Key: %s Authorization: Bearer %s", tok, tok)
    out = buf.getvalue()
    logger.removeHandler(h)
    assert tok not in out
    assert "deadbeef" not in out
    assert "[REDACTED]" in out


def test_recycle_bin_restore_collision_and_expiry(isolated_env):
    remote = isolated_env["remote_client"]
    headers = isolated_env["headers"]
    drv_root: Path = isolated_env["drv_root"]
    drv = isolated_env["drive"]

    # Create video in Media/Movies and index it
    vdir = drv_root / "Media" / "Movies"
    vdir.mkdir(parents=True, exist_ok=True)
    vfile = vdir / "Clip.mp4"
    vfile.write_bytes(b"\x00\x00\x00\x18ftypmp42" + b"\x00" * 2048)
    scan_mod.scan_all_videos()
    vids = remote.get("/api/videos", headers=headers).json()["items"]
    assert len(vids) == 1
    vid_id = vids[0]["id"]

    # Delete moves to .nodecloud_trash and removes from /api/videos
    dres = remote.delete(f"/api/videos/{vid_id}", headers=headers)
    assert dres.status_code == 200
    assert dres.json()["status"] == "trashed"
    tid = dres.json()["trash_id"]
    assert not vfile.exists()
    assert len(remote.get("/api/videos", headers=headers).json()["items"]) == 0

    # Restore brings back file & DB record; collision creates _restored
    vfile.write_bytes(b"colliding_new_file")
    rres = remote.post(f"/api/trash/{tid}/restore", headers=headers)
    assert rres.status_code == 200
    assert rres.json()["restored_path"] == "Media/Movies/Clip_restored.mp4"
    assert (drv_root / "Media" / "Movies" / "Clip_restored.mp4").exists()

    # 30-day expiration purge removes expired trash items
    old_file = drv_root / "expired.txt"
    old_file.write_text("old")
    del_old = remote.delete(f"/api/files?drive={drv}&path=expired.txt", headers=headers).json()
    exp_tid = del_old["trash_id"]
    past = (datetime.now() - timedelta(days=31)).strftime("%Y-%m-%d %H:%M:%S")
    with db_mod._db_lock:
        conn = db_mod.get_db()
        conn.execute("UPDATE trash_items SET expires_at = ? WHERE id = ?", (past, exp_tid))
        conn.commit()
        conn.close()
    purged = trash_mod.purge_expired_trash()
    assert purged == 1
    assert len(remote.get("/api/trash", headers=headers).json()["items"]) == 0


def test_atomic_move_and_rename_updates_all_tables(isolated_env):
    remote = isolated_env["remote_client"]
    headers = isolated_env["headers"]
    drv_root: Path = isolated_env["drv_root"]
    drv = isolated_env["drive"]

    mdir = drv_root / "Music" / "Rock"
    mdir.mkdir(parents=True, exist_ok=True)
    song = mdir / "Anthem.mp3"
    song.write_bytes(b"ID3_DATA_" * 300)
    with db_mod._db_lock:
        conn = db_mod.get_db()
        cur = conn.execute(
            "INSERT INTO tracks (drive, rel_path, filename, title, artist, album, duration, file_size, added_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)",
            (drv, "Music/Rock/Anthem.mp3", "Anthem.mp3", "Anthem", "Band", "LP", 120.0, song.stat().st_size, "2026-12-25 10:00:00"),
        )
        track_id = cur.lastrowid
        conn.commit()
        conn.close()

    pl = remote.post("/api/playlists", headers=headers, json={"name": "Mix", "track_ids": [track_id]}).json()

    vdir = drv_root / "Media" / "Shows"
    vdir.mkdir(parents=True, exist_ok=True)
    ep = vdir / "Ep01.mp4"
    ep.write_bytes(b"\x00\x00\x00\x18ftypmp42" + b"\x00" * 2048)
    scan_mod.scan_all_videos()

    # Rename folder Music/Rock -> Music/Indie
    r_dir = remote.post("/api/rename", headers=headers, json={"drive": drv, "path": "Music/Rock", "new_name": "Indie"})
    assert r_dir.status_code == 200
    pls = remote.get("/api/playlists", headers=headers).json()["playlists"]
    mix = [p for p in pls if p["id"] == pl["id"]][0]
    assert mix["tracks"][0]["rel_path"] == "Music/Indie/Anthem.mp3"
    assert remote.get("/api/stream", headers=headers, params={"drive": drv, "path": "Music/Indie/Anthem.mp3"}).status_code == 200

    # Rename & move video file -> playback URL remains valid
    assert remote.post("/api/rename", headers=headers, json={"drive": drv, "path": "Media/Shows/Ep01.mp4", "new_name": "Pilot.mp4"}).status_code == 200
    vids = remote.get("/api/videos", headers=headers).json()["items"]
    assert vids[0]["rel_path"] == "Media/Shows/Pilot.mp4"
    assert vids[0]["title"] == "Pilot"
    assert remote.get(f"/api/videos/{vids[0]['id']}/stream", headers=headers).status_code == 200


def test_duplicate_handling_never_auto_deletes_and_resolves_to_trash(isolated_env):
    remote = isolated_env["remote_client"]
    headers = isolated_env["headers"]
    drv_root: Path = isolated_env["drv_root"]
    drv = isolated_env["drive"]

    mdir = drv_root / "Music" / "Dupes"
    mdir.mkdir(parents=True, exist_ok=True)
    a1 = mdir / "CopyOne.mp3"
    a2 = mdir / "CopyTwo.mp3"
    a1.write_bytes(b"EXACT_AUDIO_BYTES_" * 150)
    a2.write_bytes(b"EXACT_AUDIO_BYTES_" * 150)

    with db_mod._db_lock:
        conn = db_mod.get_db()
        for fname in ("CopyOne.mp3", "CopyTwo.mp3"):
            conn.execute(
                "INSERT INTO tracks (drive, rel_path, filename, title, artist, album, duration, file_size, added_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)",
                (drv, f"Music/Dupes/{fname}", fname, "Same Track", "Same Artist", "Album", 200.0, a1.stat().st_size, "2026-12-25 10:00:00"),
            )
        conn.commit()
        conn.close()

    scan_mod.scan_all_music()
    assert a1.exists() and a2.exists()
    assert remote.get("/api/music/library", headers=headers).json()["total"] == 2

    dups = remote.get(f"/api/duplicates?drive={drv}", headers=headers).json()
    assert dups["total_groups"] == 1
    assert len(dups["groups"][0]["files"]) == 2

    res = remote.post(
        "/api/duplicates/resolve",
        headers=headers,
        json={"files": [{"drive": drv, "rel_path": "Music/Dupes/CopyTwo.mp3"}]},
    )
    assert res.status_code == 200
    assert res.json()["trashed_count"] == 1
    assert a1.exists() and not a2.exists()
    assert len(remote.get("/api/trash", headers=headers).json()["items"]) == 1


def test_atomic_upload_safety_interruption_and_offline_drive_503(isolated_env):
    remote = isolated_env["remote_client"]
    headers = isolated_env["headers"]
    drv_root: Path = isolated_env["drv_root"]
    drv = isolated_env["drive"]

    # Initial upload
    u1 = remote.post(
        "/api/upload",
        headers=headers,
        data={"drive": drv, "path": ""},
        files=[("files", ("report.txt", b"original_v1", "text/plain"))],
    )
    assert u1.status_code == 200

    # Upload over existing -> 409 by default
    u409 = remote.post(
        "/api/upload",
        headers=headers,
        data={"drive": drv, "path": ""},
        files=[("files", ("report.txt", b"new_v2", "text/plain"))],
    )
    assert u409.status_code == 409
    assert u409.json()["error"] == "file_exists"
    assert (drv_root / "report.txt").read_bytes() == b"original_v1"

    # Overwrite sends old file to Recycle Bin before os.replace
    u_over = remote.post(
        "/api/upload",
        headers=headers,
        data={"drive": drv, "path": "", "overwrite": "true"},
        files=[("files", ("report.txt", b"new_v2", "text/plain"))],
    )
    assert u_over.status_code == 200
    assert (drv_root / "report.txt").read_bytes() == b"new_v2"
    trash_items = remote.get("/api/trash", headers=headers).json()["items"]
    assert any(it["original_rel_path"] == "report.txt" for it in trash_items)

    # Simulated mid-stream write failure cleans up .tmp and leaves existing file untouched
    class BrokenUpload:
        filename = "report.txt"
        def __init__(self):
            self.calls = 0
        async def read(self, _size):
            self.calls += 1
            if self.calls == 1:
                return b"partial_corrupt_"
            raise ConnectionResetError("Simulated client disconnect")
        async def close(self):
            pass

    import asyncio
    broken_ok = False
    try:
        asyncio.run(
            uploads_mod.save_upload_atomically(
                BrokenUpload(),  # type: ignore[arg-type]
                drv_root,
                drv_root,
                drv,
                safe_name="report.txt",
                overwrite=True,
            )
        )
    except ConnectionResetError:
        broken_ok = True
    assert broken_ok
    assert (drv_root / "report.txt").read_bytes() == b"new_v2"
    leftover_tmps = [p for p in drv_root.iterdir() if p.name.startswith(".nodecloud_upload_")]
    assert leftover_tmps == []

    # Offline drive returns structured 503 JSON
    import backend.core.auth as auth_mod
    auth_mod.DRIVES["OFFLINE_DRV"] = str(isolated_env["tmp_path"] / "MissingDrive")
    r_off = remote.get("/api/files?drive=OFFLINE_DRV&path=", headers=headers)
    assert r_off.status_code == 503
    assert r_off.json()["error"] == "drive_offline"
    assert r_off.json()["drive"] == "OFFLINE_DRV"


def test_books_and_media_hide_missing_storage_items(isolated_env):
    remote = isolated_env["remote_client"]
    headers = isolated_env["headers"]
    drv = isolated_env["drive"]
    drv_root: Path = isolated_env["drv_root"]

    import backend.core.database as db_mod
    from books import index_book_file

    # 1. Index a book + video that exist on disk
    books_dir = drv_root / "Books"
    books_dir.mkdir(parents=True, exist_ok=True)
    book_file = books_dir / "guide.txt"
    book_file.write_text("Chapter 1: Hello Reader", encoding="utf-8")
    rec = index_book_file(drv, drv_root, book_file, isolated_env["tmp_path"], db_mod.get_db, db_mod._db_lock)
    assert rec is not None

    media_dir = drv_root / "Media"
    media_dir.mkdir(parents=True, exist_ok=True)
    vid_file = media_dir / "demo.mp4"
    vid_file.write_bytes(b"fake_mp4")
    with db_mod._db_lock:
        conn = db_mod.get_db()
        conn.execute(
            """
            INSERT INTO videos (drive, rel_path, file_path, title, folder_category, size_bytes, added_at)
            VALUES (?, ?, ?, ?, ?, ?, ?)
            """,
            (drv, "Media/demo.mp4", str(vid_file), "demo", "Media", 8, "2026-12-25 00:00:00"),
        )
        conn.commit()
        conn.close()

    assert remote.get("/api/books", headers=headers).json()["total"] == 1
    assert remote.get("/api/videos", headers=headers).json()["total"] == 1
    s_res = remote.get("/api/search?q=Books", headers=headers)
    assert s_res.status_code == 200
    assert any(f["name"] == "Books" for f in s_res.json()["folders"])
    r_content = remote.get(f"/api/books/{rec['id']}/content", headers=headers)
    assert r_content.status_code == 200
    assert r_content.json()["kind"] == "text"
    assert "Hello Reader" in r_content.json()["content"]

    # 2. Remove files from storage -> endpoints must NOT show them
    book_file.unlink()
    vid_file.unlink()
    assert remote.get("/api/books", headers=headers).json()["total"] == 0
    assert remote.get("/api/videos", headers=headers).json()["total"] == 0
    assert remote.get(f"/api/books/{rec['id']}", headers=headers).status_code == 404


def test_book_delete_trash_restore_and_error_preserves_db(isolated_env, monkeypatch):
    remote = isolated_env["remote_client"]
    headers = isolated_env["headers"]
    drv = isolated_env["drive"]
    drv_root: Path = isolated_env["drv_root"]

    from books import index_book_file
    import backend.routers.books as books_router

    books_dir = drv_root / "Books"
    books_dir.mkdir(parents=True, exist_ok=True)
    book_file = books_dir / "Manual.txt"
    book_file.write_text("Page 1 content", encoding="utf-8")
    rec = index_book_file(drv, drv_root, book_file, isolated_env["tmp_path"], db_mod.get_db, db_mod._db_lock)
    assert rec is not None
    book_id = rec["id"]

    # Save reading progress (page 12)
    assert remote.post(
        f"/api/books/{book_id}/progress",
        headers=headers,
        json={"resume_position_seconds": 0.0, "resume_chapter_index": 12},
    ).status_code == 200

    # Simulated move_to_trash failure -> 500 and DB row preserved
    def _boom(*_a, **_kw):
        from fastapi import HTTPException
        raise HTTPException(status_code=500, detail="Simulated trash failure")

    monkeypatch.setattr(books_router, "move_to_trash", _boom)
    fail_res = remote.delete(f"/api/books/{book_id}", headers=headers)
    assert fail_res.status_code == 500
    assert book_file.exists()
    assert remote.get(f"/api/books/{book_id}", headers=headers).status_code == 200
    monkeypatch.undo()

    # Real soft delete moves file into .nodecloud_trash and removes DB row
    del_res = remote.delete(f"/api/books/{book_id}", headers=headers)
    assert del_res.status_code == 200
    assert del_res.json()["status"] == "trashed"
    tid = del_res.json()["trash_id"]
    assert not book_file.exists()
    assert any(p.name.endswith("Manual.txt") for p in (drv_root / ".nodecloud_trash").iterdir())
    assert remote.get(f"/api/books/{book_id}", headers=headers).status_code == 404

    # Restore brings back both file and reading progress
    r_res = remote.post(f"/api/trash/{tid}/restore", headers=headers)
    assert r_res.status_code == 200
    assert book_file.exists()
    restored_book = remote.get(f"/api/books/{book_id}", headers=headers).json()
    assert restored_book["resume_chapter_index"] == 12


def test_document_trash_restore_and_atomic_save(isolated_env, monkeypatch):
    remote = isolated_env["remote_client"]
    headers = isolated_env["headers"]
    drv = isolated_env["drive"]
    drv_root: Path = isolated_env["drv_root"]

    import backend.routers.documents as docs_router

    # Create document atomically
    c_res = remote.post(
        "/api/docs/create",
        headers=headers,
        json={"drive": drv, "path": "", "filename": "notes.md", "content": "Original safe notes"},
    )
    assert c_res.status_code == 200
    doc_path = drv_root / "Documents" / "notes.md"
    assert doc_path.read_text(encoding="utf-8") == "Original safe notes"

    # Simulated write failure during save leaves original intact and cleans .tmp
    def _fail_replace(_src, _dst):
        raise OSError("Simulated disk error during replace")

    monkeypatch.setattr(docs_router.os, "replace", _fail_replace)
    s_res = remote.post(
        "/api/docs/save",
        headers=headers,
        json={"drive": drv, "path": "notes.md", "content": "CORRUPTED"},
    )
    assert s_res.status_code == 500
    assert doc_path.read_text(encoding="utf-8") == "Original safe notes"
    assert [p for p in doc_path.parent.iterdir() if p.name.startswith(".nodecloud_doc_")] == []
    monkeypatch.undo()

    # Delete document -> Recycle Bin (not permanent) -> Restore
    d_res = remote.delete(f"/api/docs/item?drive={drv}&path=notes.md", headers=headers)
    assert d_res.status_code == 200
    assert d_res.json()["status"] == "trashed"
    tid = d_res.json()["trash_id"]
    assert not doc_path.exists()

    r_res = remote.post(f"/api/trash/{tid}/restore", headers=headers)
    assert r_res.status_code == 200
    assert doc_path.exists()
    assert doc_path.read_text(encoding="utf-8") == "Original safe notes"


def test_photo_trash_failure_preserves_media_record(isolated_env, monkeypatch):
    remote = isolated_env["remote_client"]
    headers = isolated_env["headers"]
    drv = isolated_env["drive"]
    drv_root: Path = isolated_env["drv_root"]

    import backend.routers.photos as photos_router

    pdir = drv_root / "Photos"
    pdir.mkdir(parents=True, exist_ok=True)
    img_path = pdir / "pic.jpg"
    img_path.write_bytes(b"FAKE_JPEG_DATA_" * 50)
    scan_mod.index_media_file(drv, drv_root, img_path)
    items = remote.get(f"/api/photos?drive={drv}", headers=headers).json()["items"]
    assert len(items) == 1
    pid = items[0]["id"]

    def _boom(*_a, **_kw):
        from fastapi import HTTPException
        raise HTTPException(status_code=500, detail="Simulated I/O error")

    monkeypatch.setattr(photos_router, "move_to_trash", _boom)
    d_res = remote.delete(f"/api/photos/{pid}", headers=headers)
    assert d_res.status_code == 500
    assert img_path.exists()
    assert remote.get(f"/api/photos?drive={drv}", headers=headers).json()["total"] == 1


def test_physical_first_empty_trash_and_offline_pending_purge(isolated_env, monkeypatch):
    remote = isolated_env["remote_client"]
    headers = isolated_env["headers"]
    drv = isolated_env["drive"]
    drv_root: Path = isolated_env["drv_root"]

    # 1. Online physical unlink failure -> keeps trash_items row and reports in failed list
    f1 = drv_root / "locked.txt"
    f1.write_text("locked", encoding="utf-8")
    t1 = remote.delete(f"/api/files?drive={drv}&path=locked.txt", headers=headers).json()["trash_id"]

    monkeypatch.setattr(trash_mod, "_try_delete_physical_trash_file", lambda _d, _tp: ("failed", "PermissionError: locked"))
    e_fail = remote.post("/api/trash/empty", headers=headers)
    assert e_fail.status_code == 200
    ej = e_fail.json()
    assert ej["deleted_count"] == 0
    assert len(ej["failed"]) == 1
    assert ej["failed"][0]["id"] == t1
    assert len(remote.get("/api/trash", headers=headers).json()["items"]) == 1
    monkeypatch.undo()

    # 2. Offline drive during empty_trash -> marks pending_purge, hides from GET /api/trash, purges on reconnect
    f2 = drv_root / "offline_del.txt"
    f2.write_text("offline purge", encoding="utf-8")
    t2 = remote.delete(f"/api/files?drive={drv}&path=offline_del.txt", headers=headers).json()["trash_id"]

    trash_file_paths = [
        drv_root / row["trash_path"]
        for row in trash_mod.list_trash_items()
    ]
    assert all(p.exists() for p in trash_file_paths)

    orig_path = trash_mod.DRIVES[drv]
    missing_path = str(isolated_env["tmp_path"] / "UnpluggedDrive")
    trash_mod.DRIVES[drv] = missing_path
    try:
        e_off = remote.post("/api/trash/empty", headers=headers)
        assert e_off.status_code == 200
        assert e_off.json()["deferred_offline_count"] == 2
        # Hidden from active /api/trash listing
        assert remote.get("/api/trash", headers=headers).json()["total"] == 0
    finally:
        trash_mod.DRIVES[drv] = orig_path

    # Reconnect drive -> process_pending_purges deletes physical files and clears DB rows
    purged = trash_mod.process_pending_purges()
    assert purged == 2
    assert all(not p.exists() for p in trash_file_paths)
    with db_mod._db_lock:
        conn = db_mod.get_db()
        rem = conn.execute("SELECT COUNT(*) FROM trash_items").fetchone()[0]
        conn.close()
    assert rem == 0


def test_lossless_metadata_restore_video_and_track_playlist(isolated_env):
    remote = isolated_env["remote_client"]
    headers = isolated_env["headers"]
    drv = isolated_env["drive"]
    drv_root: Path = isolated_env["drv_root"]

    # 1. Video resume_position_seconds preserved across trash -> restore
    vdir = drv_root / "Media" / "Anime"
    vdir.mkdir(parents=True, exist_ok=True)
    vfile = vdir / "Episode1.mp4"
    vfile.write_bytes(b"\x00\x00\x00\x18ftypmp42" + b"\x00" * 2048)
    scan_mod.scan_all_videos()
    vid = remote.get("/api/videos", headers=headers).json()["items"][0]["id"]
    remote.post(f"/api/videos/{vid}/progress", headers=headers, json={"position_seconds": 345.5, "duration_seconds": 1200.0})

    v_trash = remote.delete(f"/api/videos/{vid}", headers=headers).json()["trash_id"]
    assert remote.post(f"/api/trash/{v_trash}/restore", headers=headers).status_code == 200
    restored_vid = remote.get("/api/videos", headers=headers).json()["items"][0]
    assert restored_vid["id"] == vid
    assert abs(restored_vid["resume_position_seconds"] - 345.5) < 0.01

    # 2. Music track id & playlist_tracks membership preserved across trash -> restore
    mdir = drv_root / "Music"
    mdir.mkdir(parents=True, exist_ok=True)
    song = mdir / "Keeper.mp3"
    song.write_bytes(b"ID3_DATA_" * 300)
    with db_mod._db_lock:
        conn = db_mod.get_db()
        cur = conn.execute(
            "INSERT INTO tracks (drive, rel_path, filename, title, artist, album, duration, file_size, added_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)",
            (drv, "Music/Keeper.mp3", "Keeper.mp3", "Keeper", "Artist", "Album", 180.0, song.stat().st_size, "2026-12-25 10:00:00"),
        )
        tid = cur.lastrowid
        conn.commit()
        conn.close()

    pl = remote.post("/api/playlists", headers=headers, json={"name": "Favorites", "track_ids": [tid]}).json()
    m_trash = remote.delete(f"/api/music/{tid}", headers=headers).json()["trash_id"]
    assert len(remote.get("/api/music/library", headers=headers).json()["tracks"]) == 0

    assert remote.post(f"/api/trash/{m_trash}/restore", headers=headers).status_code == 200
    restored_tracks = remote.get("/api/music/library", headers=headers).json()["tracks"]
    assert len(restored_tracks) == 1
    assert restored_tracks[0]["id"] == tid
    pls = remote.get("/api/playlists", headers=headers).json()["playlists"]
    fav = [p for p in pls if p["id"] == pl["id"]][0]
    assert len(fav["tracks"]) == 1
    assert fav["tracks"][0]["id"] == tid


def test_duplicate_resolve_revalidates_hash_and_keeps_survivor(isolated_env):
    remote = isolated_env["remote_client"]
    headers = isolated_env["headers"]
    drv = isolated_env["drive"]
    drv_root: Path = isolated_env["drv_root"]

    ddir = drv_root / "Photos" / "DupCheck"
    ddir.mkdir(parents=True, exist_ok=True)
    c1 = ddir / "a.bin"
    c2 = ddir / "b.bin"
    c1.write_bytes(b"IDENTICAL_PAYLOAD_" * 100)
    c2.write_bytes(b"IDENTICAL_PAYLOAD_" * 100)

    dups = remote.get(f"/api/duplicates?drive={drv}", headers=headers).json()
    grp = dups["groups"][0]
    expected_sha = grp["hash"]

    # 1. Attempting to delete ALL copies of a duplicate group is rejected (409)
    all_del = remote.post(
        "/api/duplicates/resolve",
        headers=headers,
        json={
            "hash": expected_sha,
            "files": [
                {"drive": drv, "rel_path": "Photos/DupCheck/a.bin"},
                {"drive": drv, "rel_path": "Photos/DupCheck/b.bin"},
            ],
        },
    )
    assert all_del.status_code == 409
    assert c1.exists() and c2.exists()

    # 2. Modifying file after scan causes 409 hash mismatch without trashing
    c2.write_bytes(b"MODIFIED_CONTENT__" * 100)
    mod_res = remote.post(
        "/api/duplicates/resolve",
        headers=headers,
        json={
            "hash": expected_sha,
            "files": [{"drive": drv, "rel_path": "Photos/DupCheck/b.bin"}],
        },
    )
    assert mod_res.status_code == 409
    assert c2.exists()
