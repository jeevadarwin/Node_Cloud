import json
import time
from pathlib import Path
from unittest.mock import MagicMock, patch

import backend.core.database as db_mod
import backend.services.ytdlp_worker as ytdlp_mod


def _make_audio_bytes(tag: bytes = b"D") -> bytes:
    return b"ID3\x03\x00\x00\x00\x00\x00\x00" + (tag * 2048)


def test_playlist_diff_skips_disk_existing_downloads_missing_even_if_in_archive_and_syncs_playlist(
    isolated_env, tmp_path, monkeypatch
):
    remote = isolated_env["remote_client"]
    headers = isolated_env["headers"]
    drv = isolated_env["drive"]
    drv_root: Path = isolated_env["drv_root"]

    data_dir = tmp_path / "dl_data"
    data_dir.mkdir(parents=True, exist_ok=True)
    monkeypatch.setattr(ytdlp_mod, "DATA_DIR", data_dir)

    archive_path = ytdlp_mod.get_persistent_archive_path()

    # 1) Create Track 1 already physically on disk in Music and indexed in DB
    existing_song = drv_root / "Music" / "MyMix" / "Existing Song.m4a"
    existing_song.parent.mkdir(parents=True, exist_ok=True)
    existing_song.write_bytes(_make_audio_bytes(b"E"))

    with db_mod.get_db() as conn:
        conn.execute(
            """
            INSERT INTO tracks (drive, rel_path, filename, title, artist, album, duration, file_size, added_at, file_hash, track_uid, source_video_id)
            VALUES (?, 'Music/MyMix/Existing Song.m4a', 'Existing Song.m4a', 'Existing Song', 'Artist 1', 'MyMix', 180.0, ?, '2026-12-28 00:00:00', 'he1', 'u-ex-1', 'vidExisting')
            """,
            (drv, existing_song.stat().st_size),
        )
        t_exist_id = int(conn.execute("SELECT last_insert_rowid() AS id").fetchone()["id"])
        conn.commit()

    # 2) Put BOTH vidMissing1 (deleted from disk!) and vidExisting into ytdlp_archive.txt
    # A stale archive entry for vidMissing1 must NOT prevent downloading when file is missing on disk.
    archive_path.write_text("youtube vidExisting\nyoutube vidMissing1\n", encoding="utf-8")

    flat_json = json.dumps({
        "title": "MyMix",
        "entries": [
            {"id": "vidExisting", "title": "Existing Song", "webpage_url": "https://www.youtube.com/watch?v=vidExisting"},
            {"id": "vidMissing1", "title": "Missing Song", "webpage_url": "https://www.youtube.com/watch?v=vidMissing1"},
        ],
    })

    downloaded_urls: list[str] = []

    def fake_subprocess_run(cmd, **kwargs):
        if "--dump-single-json" in cmd:
            return MagicMock(returncode=0, stdout=flat_json, stderr="")
        return MagicMock(returncode=0, stdout="", stderr="")

    class FakeProc:
        def __init__(self, cmd):
            item_url = cmd[-1]
            downloaded_urls.append(item_url)
            out_idx = cmd.index("-o") + 1
            dest_dir = Path(cmd[out_idx]).parent
            dest_dir.mkdir(parents=True, exist_ok=True)
            target_file = dest_dir / "Missing Song.m4a"
            target_file.write_bytes(_make_audio_bytes(b"M"))
            self.stdout = iter([
                f"[ExtractAudio] Destination: {target_file}\n",
                "[download] 100% of 2.00MiB\n",
            ])

        def wait(self):
            return 0

        def poll(self):
            return 0

    fake_ffmpeg = str(tmp_path / "ffmpeg_bin" / "ffmpeg.exe")
    with patch("subprocess.run", side_effect=fake_subprocess_run), \
         patch("subprocess.Popen", side_effect=lambda cmd, **kw: FakeProc(cmd)), \
         patch.object(ytdlp_mod, "_find_yt_dlp", return_value="yt-dlp"), \
         patch.object(ytdlp_mod, "_find_ffmpeg", return_value=fake_ffmpeg), \
         patch.object(ytdlp_mod, "check_available_upload_space", return_value=10**9):
        res = remote.post(
            "/api/downloader/start",
            headers=headers,
            json={"url": "https://www.youtube.com/playlist?list=PL_MIX", "drive": drv, "mode": "audio_only"},
        )
        assert res.status_code == 200, res.text
        job_id = res.json()["job_id"]

        # Wait briefly for background thread to complete
        job = None
        for _ in range(50):
            jobs = remote.get("/api/downloader/jobs", headers=headers).json()["jobs"]
            job = next((j for j in jobs if j["job_id"] == job_id), None)
            if job and job["status"] in {"completed", "completed_with_errors", "failed"}:
                break
            time.sleep(0.05)

    assert job is not None
    assert job["status"] == "completed", job
    assert job["already_on_server"] == 1
    assert job["missing_count"] == 1
    assert job["downloaded_count"] == 1
    assert job["playlist_name"] == "MyMix"
    assert job["playlist_id"] is not None
    # Only the missing song was downloaded (Existing Song skipped cleanly)
    assert downloaded_urls == ["https://www.youtube.com/watch?v=vidMissing1"]

    # Newly downloaded audio file is immediately indexed in tracks with source_video_id
    with db_mod.get_db() as conn:
        new_row = conn.execute(
            "SELECT id, source_video_id FROM tracks WHERE source_video_id = 'vidMissing1'"
        ).fetchone()
        assert new_row is not None
        t_new_id = int(new_row["id"])

        # Both existing AND newly downloaded tracks are in the synced playlist in order
        pt_rows = conn.execute(
            "SELECT track_id FROM playlist_tracks WHERE playlist_id = ? ORDER BY position ASC",
            (job["playlist_id"],),
        ).fetchall()
        assert [int(r["track_id"]) for r in pt_rows] == [t_exist_id, t_new_id]


def test_secondary_profile_thumbnails_and_cors_preflight(isolated_env):
    local = isolated_env["local_client"]
    remote = isolated_env["remote_client"]
    drv = isolated_env["drive"]
    drv_root: Path = isolated_env["drv_root"]

    # Create a secondary non-owner read_only profile + device via pairing
    pair = local.post(
        "/api/admin/devices/pair",
        json={
            "device_name": "Guest Web",
            "role": "read_only",
            "create_profile": True,
            "new_profile_name": "Guest",
        },
    )
    assert pair.status_code == 200, pair.text
    sec_headers = {"X-API-Key": pair.json()["token"]}

    # Insert sample music, video, and book items
    with db_mod.get_db() as conn:
        conn.execute(
            """
            INSERT INTO tracks (id, drive, rel_path, filename, title, artist, album, duration, file_size, added_at, track_uid)
            VALUES (9001, ?, 'Music/t.mp3', 't.mp3', 'Track', 'Art', 'Alb', 120.0, 2000, '2026-12-28 00:00:00', 'u9001')
            """,
            (drv,),
        )
        vpath = drv_root / "Media" / "v.mp4"
        vpath.parent.mkdir(parents=True, exist_ok=True)
        vpath.write_bytes(b"\x00" * 128)
        conn.execute(
            """
            INSERT INTO videos (id, drive, rel_path, title, file_path, folder_category, size_bytes, added_at)
            VALUES (9002, ?, 'Media/v.mp4', 'Video', ?, 'Media', 128, '2026-12-28 00:00:00')
            """,
            (drv, str(vpath)),
        )
        bpath = drv_root / "Books" / "b.pdf"
        bpath.parent.mkdir(parents=True, exist_ok=True)
        bpath.write_bytes(b"%PDF-1.4\n")
        conn.execute(
            """
            INSERT INTO books (id, title, author, drive, file_path, format, added_at, book_uid)
            VALUES (9003, 'Book', 'Auth', ?, 'Books/b.pdf', 'pdf', '2026-12-28 00:00:00', 'b9003')
            """,
            (drv,),
        )
        conn.commit()

    # CORS preflight OPTIONS check with X-API-Key
    opt = remote.options(
        "/api/music/cover/9001",
        headers={
            "Origin": "http://localhost:8000",
            "Access-Control-Request-Method": "GET",
            "Access-Control-Request-Headers": "X-API-Key",
        },
    )
    assert opt.status_code in (200, 204)
    assert opt.headers.get("access-control-allow-origin") == "http://localhost:8000"

    # Secondary non-owner read_only profile can fetch music cover, video thumb, and book cover with 200
    assert remote.get("/api/music/cover/9001", headers=sec_headers).status_code == 200
    assert remote.get("/api/videos/9002/thumbnail", headers=sec_headers).status_code == 200
    assert remote.get("/api/books/9003/cover", headers=sec_headers).status_code == 200
