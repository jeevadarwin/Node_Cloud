import shutil
from datetime import datetime, timedelta, timezone
from pathlib import Path

import backend.core.config as cfg_mod
import backend.core.database as db_mod
import backend.services.storage_history as sh_mod


def test_physical_volume_deduplication_same_volume(isolated_env, tmp_path: Path):
    remote = isolated_env["remote_client"]
    headers = isolated_env["headers"]

    sub_a = tmp_path / "vol_sub_a"
    sub_b = tmp_path / "vol_sub_b"
    sub_a.mkdir(parents=True, exist_ok=True)
    sub_b.mkdir(parents=True, exist_ok=True)

    orig_drives = dict(cfg_mod.DRIVES)
    try:
        cfg_mod.DRIVES.clear()
        cfg_mod.DRIVES.update({"Sub_A": str(sub_a), "Sub_B": str(sub_b)})

        expected_usage = shutil.disk_usage(sub_a)

        st = remote.get("/api/storage", headers=headers)
        assert st.status_code == 200, st.text
        st_json = st.json()
        assert st_json["online_drives_count"] == 2
        assert st_json["online_volumes_count"] == 1
        assert len(st_json["drives"]) == 2
        assert st_json["drives"][0]["volume_id"] == st_json["drives"][1]["volume_id"]
        assert st_json["total_bytes"] == expected_usage.total

        dash = remote.get("/api/dashboard", headers=headers)
        assert dash.status_code == 200, dash.text
        summary = dash.json()["storage_summary"]
        assert summary["online_drives_count"] == 2
        assert summary["online_volumes_count"] == 1
        assert summary["total_bytes"] == expected_usage.total
        assert summary["free_bytes"] == summary["drives"][0]["free_bytes"]
    finally:
        cfg_mod.DRIVES.clear()
        cfg_mod.DRIVES.update(orig_drives)


def test_storage_history_snapshots_and_delta(isolated_env):
    remote = isolated_env["remote_client"]
    headers = isolated_env["headers"]

    snap1 = sh_mod.record_storage_snapshot(force=True)
    assert snap1 is not None

    t1 = (datetime.now(timezone.utc) - timedelta(days=2)).strftime("%Y-%m-%dT%H:%M:%SZ")
    t2 = (datetime.now(timezone.utc) - timedelta(hours=1)).strftime("%Y-%m-%dT%H:%M:%SZ")
    with db_mod.get_db() as conn:
        conn.execute("DELETE FROM storage_history")
        conn.execute(
            "INSERT INTO storage_history (recorded_at, total_bytes, used_bytes, free_bytes) VALUES (?, ?, ?, ?)",
            (t1, 100000, 20000, 80000),
        )
        conn.execute(
            "INSERT INTO storage_history (recorded_at, total_bytes, used_bytes, free_bytes) VALUES (?, ?, ?, ?)",
            (t2, 100000, 24096, 75904),
        )
        conn.commit()

    r7 = remote.get("/api/storage/history?range=7d", headers=headers)
    assert r7.status_code == 200
    d7 = r7.json()
    assert d7["range"] == "7d"
    assert len(d7["points"]) == 2
    assert d7["delta_bytes"] == 4096

    r30 = remote.get("/api/storage/history?range=30d", headers=headers)
    assert r30.status_code == 200
    assert r30.json()["range"] == "30d"
    assert r30.json()["delta_bytes"] == 4096


def test_dashboard_unified_continue_and_exact_recent_photos(isolated_env):
    remote = isolated_env["remote_client"]
    headers = isolated_env["headers"]
    drv = isolated_env["drive"]
    drv_root: Path = isolated_env["drv_root"]

    (drv_root / "movie.mp4").write_bytes(b"video")
    (drv_root / "novel.pdf").write_bytes(b"pdf")
    (drv_root / "song.mp3").write_bytes(b"audio")
    (drv_root / "photo1.jpg").write_bytes(b"jpg")

    now_str = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    with db_mod.get_db() as conn:
        conn.execute(
            """
            INSERT INTO videos (drive, rel_path, title, file_path, folder_category, size_bytes, duration, added_at, last_played_at, resume_position_seconds, is_completed)
            VALUES (?, 'movie.mp4', 'Space Film', ?, 'Movies', 5, 600, ?, ?, 150, 0)
            """,
            (drv, str(drv_root / "movie.mp4"), now_str, now_str),
        )
        conn.execute(
            """
            INSERT INTO books (title, author, drive, file_path, format, chapter_count, resume_chapter_index, last_played_at, added_at)
            VALUES ('Dune', 'Frank Herbert', ?, 'novel.pdf', 'pdf', 100, 18, ?, ?)
            """,
            (drv, now_str, now_str),
        )
        cur = conn.execute(
            """
            INSERT INTO tracks (drive, rel_path, filename, title, artist, album, duration, file_size, added_at)
            VALUES (?, 'song.mp3', 'song.mp3', 'Night Drive', 'Synth', 'Outrun', 180, 5, ?)
            """,
            (drv, now_str),
        )
        tid = cur.lastrowid
        conn.execute(
            "INSERT INTO play_logs (track_id, seconds_listened, completed, played_at) VALUES (?, 60, 0, ?)",
            (tid, now_str),
        )
        pcur = conn.execute(
            """
            INSERT INTO media (drive, rel_path, filename, media_type, taken_at, file_size, hash)
            VALUES (?, 'photo1.jpg', 'photo1.jpg', 'image', ?, 3, 'abc123')
            """,
            (drv, now_str),
        )
        pid = pcur.lastrowid
        conn.commit()

    dash = remote.get("/api/dashboard", headers=headers)
    assert dash.status_code == 200, dash.text
    body = dash.json()

    types = {item["type"] for item in body["continue_items"]}
    assert {"video", "book", "music"}.issubset(types)

    recent_photos = [x for x in body["recently_added"] if x["kind"] == "image"]
    assert len(recent_photos) == 1
    assert recent_photos[0]["id"] == pid
    assert recent_photos[0]["drive"] == drv
    assert recent_photos[0]["rel_path"] == "photo1.jpg"
    assert recent_photos[0]["taken_at"] == now_str

    rec_all = remote.get("/api/dashboard/recent?limit=60", headers=headers)
    assert rec_all.status_code == 200
    assert any(x["id"] == pid for x in rec_all.json()["items"])
