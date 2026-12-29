from pathlib import Path
from unittest.mock import patch

import backend.core.database as db_mod
import backend.services.search_index as search_mod
import backend.services.ytdlp_worker as ytdlp_mod
from backend.services.uploads import InsufficientStorageError


def test_document_optimistic_concurrency_and_revisions(isolated_env):
    remote = isolated_env["remote_client"]
    headers = isolated_env["headers"]
    drv = isolated_env["drive"]

    res_create = remote.post(
        "/api/docs/create",
        headers=headers,
        json={"drive": drv, "path": "Notes", "filename": "plan.md", "content": "v1"},
    )
    assert res_create.status_code == 200, res_create.text

    r1 = remote.get("/api/docs/read", headers=headers, params={"drive": drv, "path": "Notes/plan.md"})
    assert r1.status_code == 200, r1.text
    rev1 = r1.json()["revision"]
    assert r1.json()["content"] == "v1"

    # Save v2 with matching revision
    s2 = remote.post(
        "/api/docs/save",
        headers=headers,
        json={"drive": drv, "path": "Notes/plan.md", "content": "v2", "expected_revision": rev1},
    )
    assert s2.status_code == 200, s2.text
    rev2 = s2.json()["revision"]
    assert rev2 != rev1

    # Stale revision without force -> 409 Conflict
    conflict = remote.post(
        "/api/docs/save",
        headers=headers,
        json={"drive": drv, "path": "Notes/plan.md", "content": "stale", "expected_revision": rev1},
    )
    assert conflict.status_code == 409, conflict.text
    cbody = conflict.json()
    assert cbody["error"] == "revision_conflict"
    assert cbody["current_revision"] == rev2
    assert cbody["current_content"] == "v2"

    # Force save v3
    s3 = remote.post(
        "/api/docs/save",
        headers=headers,
        json={"drive": drv, "path": "Notes/plan.md", "content": "v3", "expected_revision": rev1, "force": True},
    )
    assert s3.status_code == 200, s3.text

    # History contains snapshots and restore brings back v1
    hist = remote.get("/api/docs/history", headers=headers, params={"drive": drv, "path": "Notes/plan.md"})
    assert hist.status_code == 200, hist.text
    revs = hist.json()["revisions"]
    assert len(revs) >= 2

    oldest_rev = revs[-1]["revision_id"]
    rest = remote.post(
        "/api/docs/restore-revision",
        headers=headers,
        json={"drive": drv, "path": "Notes/plan.md", "revision_id": oldest_rev},
    )
    assert rest.status_code == 200, rest.text

    r_after = remote.get("/api/docs/read", headers=headers, params={"drive": drv, "path": "Notes/plan.md"})
    assert r_after.status_code == 200
    assert r_after.json()["content"] == "v1"


def test_downloader_sqlite_persistence_disk_check_and_cleanup_preview(isolated_env):
    remote = isolated_env["remote_client"]
    headers = isolated_env["headers"]
    drv = isolated_env["drive"]
    drv_root: Path = isolated_env["drv_root"]

    # Simulate a stale 'running' job persisted in SQLite before restart
    with db_mod.get_db() as conn:
        conn.execute(
            """
            INSERT INTO download_jobs (job_id, url, drive, mode, status, progress_percent, current_item, created_at, updated_at)
            VALUES ('stale_job_1', 'https://youtube.com/watch?v=abc', ?, 'audio_only', 'running', 42.0, 'Track 1', '2026-12-27T00:00:00Z', '2026-12-27T00:00:00Z')
            """,
            (drv,),
        )
        conn.commit()

    mgr = ytdlp_mod.DownloadManager()
    jobs = mgr.list_jobs()
    stale = [j for j in jobs if j["job_id"] == "stale_job_1"]
    assert len(stale) == 1
    assert stale[0]["status"] == "interrupted"

    # Disk space pre-check -> 507 insufficient_storage
    with patch.object(ytdlp_mod, "_find_yt_dlp", return_value="yt-dlp"), \
         patch.object(ytdlp_mod, "_find_ffmpeg", return_value="ffmpeg"), \
         patch.object(
             ytdlp_mod,
             "check_available_upload_space",
             side_effect=InsufficientStorageError(drv, 50 * 1024 * 1024, 1024),
         ):
        res_507 = remote.post(
            "/api/downloader/start",
            headers=headers,
            json={"url": "https://www.youtube.com/watch?v=dQw4w9WgXcQ", "drive": drv, "mode": "audio_only"},
        )
        assert res_507.status_code == 507, res_507.text
        assert res_507.json()["error"] == "insufficient_storage"

    # Dry-run cleanup preview returns candidates + total_reclaimable_bytes
    broken = drv_root / "Music" / "partial_song.f616.webm"
    broken.parent.mkdir(parents=True, exist_ok=True)
    broken.write_bytes(b"1234567890")

    clean_res = remote.post("/api/downloader/cleanup", headers=headers, params={"dry_run": "true"})
    assert clean_res.status_code == 200, clean_res.text
    cjson = clean_res.json()
    assert cjson["dry_run"] is True
    assert cjson["total_reclaimable_bytes"] >= 10
    assert any(c["filename"] == "partial_song.f616.webm" for c in cjson["candidates"])
    assert broken.exists()


def test_files_pagination_preserves_default_and_pages(isolated_env):
    remote = isolated_env["remote_client"]
    headers = isolated_env["headers"]
    drv = isolated_env["drive"]
    drv_root: Path = isolated_env["drv_root"]

    big_dir = drv_root / "BulkDir"
    big_dir.mkdir(parents=True, exist_ok=True)
    for i in range(15):
        (big_dir / f"file_{i:02d}.txt").write_text(f"item {i}", encoding="utf-8")

    # Omitting page returns full list
    full = remote.get("/api/files", headers=headers, params={"drive": drv, "path": "BulkDir"})
    assert full.status_code == 200, full.text
    fjson = full.json()
    assert fjson["total_count"] == 15
    assert len(fjson["items"]) == 15
    assert fjson["has_more"] is False

    # Paginated request page 1 & page 2
    p1 = remote.get("/api/files", headers=headers, params={"drive": drv, "path": "BulkDir", "page": 1, "limit": 10})
    assert p1.status_code == 200
    assert len(p1.json()["items"]) == 10
    assert p1.json()["has_more"] is True
    assert p1.json()["total_count"] == 15

    p2 = remote.get("/api/files", headers=headers, params={"drive": drv, "path": "BulkDir", "page": 2, "limit": 10})
    assert p2.status_code == 200
    assert len(p2.json()["items"]) == 5
    assert p2.json()["has_more"] is False


def test_search_pagination_beyond_600_items_and_status(isolated_env):
    remote = isolated_env["remote_client"]
    headers = isolated_env["headers"]
    drv = isolated_env["drive"]
    drv_root: Path = isolated_env["drv_root"]

    notes_dir = drv_root / "ManyNotes"
    notes_dir.mkdir(parents=True, exist_ok=True)
    for i in range(650):
        (notes_dir / f"s2note_{i:04d}.txt").write_text("alpha", encoding="utf-8")

    with db_mod.get_db() as conn:
        for i in range(650):
            rel = f"ManyNotes/s2note_{i:04d}.txt"
            conn.execute(
                """
                INSERT INTO indexed_documents (drive, rel_path, filename, ext, size_bytes, modified_at, content_excerpt, updated_at)
                VALUES (?, ?, ?, '.txt', 5, '2026-12-27 10:00:00', 'alpha', '2026-12-27 10:00:00')
                """,
                (drv, rel, f"s2note_{i:04d}.txt"),
            )
        search_mod._sync_fts_conn(conn)
        conn.commit()

    st = remote.get("/api/search/status", headers=headers)
    assert st.status_code == 200, st.text
    assert st.json()["indexed_count"] >= 650

    res = remote.get(
        "/api/search",
        headers=headers,
        params={"q": "s2note", "type": "document", "page": 7, "limit": 100},
    )
    assert res.status_code == 200, res.text
    sjson = res.json()
    assert sjson["totals"]["documents"] == 650
    assert len(sjson["documents"]) == 50
    assert sjson["has_more"]["documents"] is False
