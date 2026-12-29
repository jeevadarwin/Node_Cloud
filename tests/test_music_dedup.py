from pathlib import Path

import backend.core.config as cfg_mod
import backend.core.database as db_mod
import backend.services.scanner as scanner_mod


def _make_audio_bytes(tag: bytes = b"A") -> bytes:
    # > 1024 bytes so index_audio_file accepts it
    return b"ID3\x03\x00\x00\x00\x00\x00\x00" + (tag * 2048)


def test_canonical_path_normalization_and_casing_no_duplicate_rows(isolated_env):
    drv = isolated_env["drive"]
    drv_root: Path = isolated_env["drv_root"]

    song = drv_root / "Music" / "ArtistA" / "TestSong.mp3"
    song.parent.mkdir(parents=True, exist_ok=True)
    song.write_bytes(_make_audio_bytes(b"X"))

    assert scanner_mod.normalize_rel_path(r".\Music\\ArtistA\TestSong.mp3") == "Music/ArtistA/TestSong.mp3"

    # Index the same file
    scanner_mod.index_audio_file(drv, drv_root, song)
    # Simulate an older row inserted with backslashes or different casing on Windows
    with db_mod.get_db() as conn:
        cnt = conn.execute("SELECT COUNT(*) AS c FROM tracks").fetchone()["c"]
        assert cnt == 1

        # Re-index via uppercase path variant (same physical file on Windows)
        upper_song = drv_root / "MUSIC" / "ARTISTA" / "TESTSONG.MP3"
        if upper_song.exists():
            scanner_mod.index_audio_file(drv, drv_root, upper_song)

        cnt_after = conn.execute("SELECT COUNT(*) AS c FROM tracks").fetchone()["c"]
        assert cnt_after == 1


def test_overlapping_drives_merge_db_rows_without_deleting_file(isolated_env, monkeypatch):
    remote = isolated_env["remote_client"]
    headers = isolated_env["headers"]
    drv = isolated_env["drive"]
    drv_root: Path = isolated_env["drv_root"]

    sub_music = drv_root / "Music"
    sub_music.mkdir(parents=True, exist_ok=True)
    song = sub_music / "OverlapTrack.mp3"
    song.write_bytes(_make_audio_bytes(b"O"))

    # Configure an overlapping second drive pointing directly at drv_root/Music
    monkeypatch.setitem(cfg_mod.DRIVES, "OVERLAP_DRV", str(sub_music))
    monkeypatch.setitem(scanner_mod.DRIVES, "OVERLAP_DRV", str(sub_music))

    # Insert two rows pointing to the same physical file via different drive roots
    with db_mod.get_db() as conn:
        conn.execute(
            """
            INSERT INTO tracks (drive, rel_path, filename, title, artist, album, duration, file_size, added_at, file_hash, track_uid)
            VALUES (?, 'Music/OverlapTrack.mp3', 'OverlapTrack.mp3', 'Overlap Track', 'Artist', 'Album', 180.0, 2058, '2026-12-27 10:00:00', 'hash_ov', 'uid1')
            """,
            (drv,),
        )
        t1 = conn.execute("SELECT last_insert_rowid() AS id").fetchone()["id"]
        conn.execute(
            """
            INSERT INTO tracks (drive, rel_path, filename, title, artist, album, duration, file_size, added_at, file_hash, track_uid)
            VALUES ('OVERLAP_DRV', 'OverlapTrack.mp3', 'OverlapTrack.mp3', 'Overlap Track', 'Artist', 'Album', 180.0, 2058, '2026-12-27 10:00:00', 'hash_ov', 'uid2')
            """
        )
        t2 = conn.execute("SELECT last_insert_rowid() AS id").fetchone()["id"]
        # Attach a play log and playlist item to t2 so we verify reassignment to survivor t1
        conn.execute(
            "INSERT INTO playlists (name, created_at, profile_id) VALUES ('MyList', '2026-12-27 10:00:00', 1)"
        )
        pl_id = conn.execute("SELECT last_insert_rowid() AS id").fetchone()["id"]
        conn.execute(
            "INSERT INTO playlist_tracks (playlist_id, track_id, position) VALUES (?, ?, 0)",
            (pl_id, t2),
        )
        conn.execute(
            "INSERT INTO play_logs (track_id, played_at, seconds_listened, completed, profile_id) VALUES (?, '2026-12-27 10:00:00', 120, 1, 1)",
            (t2,),
        )
        conn.commit()

    merged = scanner_mod.deduplicate_same_file_track_rows()
    assert merged == 1
    assert song.exists()

    lib = remote.get("/api/music/library", headers=headers)
    assert lib.status_code == 200
    tracks = lib.json()["tracks"]
    assert len(tracks) == 1
    assert tracks[0]["plays"] == 1


def test_identical_hash_copies_on_separate_drives_collapse_in_library_and_show_in_duplicates(isolated_env, tmp_path, monkeypatch):
    remote = isolated_env["remote_client"]
    headers = isolated_env["headers"]
    drv1 = isolated_env["drive"]
    drv1_root: Path = isolated_env["drv_root"]

    drv2_root = tmp_path / "drive2"
    (drv2_root / "Music").mkdir(parents=True, exist_ok=True)
    monkeypatch.setitem(cfg_mod.DRIVES, "DRV_2", str(drv2_root))
    monkeypatch.setitem(scanner_mod.DRIVES, "DRV_2", str(drv2_root))

    payload = _make_audio_bytes(b"Z")
    f1 = drv1_root / "Music" / "BackupCopy.mp3"
    f1.parent.mkdir(parents=True, exist_ok=True)
    f1.write_bytes(payload)

    f2 = drv2_root / "Music" / "BackupCopy.mp3"
    f2.write_bytes(payload)

    scanner_mod.scan_all_music()

    # Default library collapses identical-hash copies and reports duplicate_copies_count == 2
    lib_default = remote.get("/api/music/library", headers=headers)
    assert lib_default.status_code == 200, lib_default.text
    t_default = lib_default.json()["tracks"]
    assert len(t_default) == 1
    assert t_default[0]["duplicate_copies_count"] == 2

    # include_duplicates=true shows both
    lib_all = remote.get("/api/music/library", headers=headers, params={"include_duplicates": "true"})
    assert lib_all.status_code == 200
    assert len(lib_all.json()["tracks"]) == 2

    # Both physical files still exist and appear in GET /api/duplicates for manual cleanup
    assert f1.exists() and f2.exists()
    dups = remote.get("/api/duplicates", headers=headers)
    assert dups.status_code == 200, dups.text
    groups = dups.json()["groups"]
    assert any(len(g["files"]) == 2 for g in groups)


def test_ytdlp_deterministic_template_persistent_archive_and_preflight_skip(isolated_env, tmp_path, monkeypatch):
    import json
    from unittest.mock import MagicMock, patch
    import backend.services.ytdlp_worker as ytdlp_mod

    drv = isolated_env["drive"]
    drv_root: Path = isolated_env["drv_root"]
    music_dir = drv_root / "Music" / "Playlist"
    music_dir.mkdir(parents=True, exist_ok=True)
    # Pre-existing song downloaded before archive existed
    (music_dir / "231 - 2 Much.mp4").write_bytes(_make_audio_bytes(b"P"))

    data_dir = tmp_path / "yt_data"
    data_dir.mkdir(parents=True, exist_ok=True)
    monkeypatch.setattr(ytdlp_mod, "DATA_DIR", data_dir)

    archive_path = ytdlp_mod.get_persistent_archive_path()
    assert archive_path == data_dir / "ytdlp_archive.txt"

    flat_json = json.dumps({
        "entries": [
            {"id": "vidExisting1", "title": "2 Much"},
            {"id": "vidBrandNew2", "title": "Brand New Song"},
        ]
    })

    # Verify preflight skips "2 Much" and writes youtube vidExisting1 into persistent archive
    with patch("subprocess.run", return_value=MagicMock(returncode=0, stdout=flat_json)):
        skipped = ytdlp_mod.preflight_skip_existing_entries("yt-dlp", "https://youtube.com/playlist?list=PL1", drv_root / "Music", archive_path)
    assert skipped == 1
    arc_text = archive_path.read_text(encoding="utf-8")
    assert "youtube vidExisting1" in arc_text
    assert "youtube vidBrandNew2" not in arc_text

    # Verify start_job builds deterministic -o without %(playlist_index)s and uses persistent archive
    captured_cmds = []

    def fake_run_job(self, job_id, cmd, failed_log, yt_dlp_bin, base_folder, archive_file=None, ignore_archive=False):
        captured_cmds.append((cmd, archive_file))

    mgr = ytdlp_mod.DownloadManager()
    with patch.object(ytdlp_mod, "_find_yt_dlp", return_value="yt-dlp"), \
         patch.object(ytdlp_mod, "_find_ffmpeg", return_value="ffmpeg"), \
         patch.object(ytdlp_mod, "check_available_upload_space", return_value=10**9), \
         patch.object(ytdlp_mod.DownloadManager, "_run_job", new=fake_run_job):
        mgr.start_job("https://www.youtube.com/playlist?list=PL1", drv, drv_root, mode="audio_only")

    assert len(captured_cmds) == 1
    cmd, arch = captured_cmds[0]
    assert arch == archive_path
    out_idx = cmd.index("-o") + 1
    assert "%(playlist_index)s" not in cmd[out_idx]
    assert "%(title)s.%(ext)s" in cmd[out_idx]
    assert "--no-overwrites" in cmd
    assert str(archive_path) in cmd


def test_similar_music_duplicates_excludes_live_and_resolves_cleanly(isolated_env):
    remote = isolated_env["remote_client"]
    headers = isolated_env["headers"]
    drv = isolated_env["drive"]
    drv_root: Path = isolated_env["drv_root"]

    mdir = drv_root / "Music" / "Darwinn"
    mdir.mkdir(parents=True, exist_ok=True)
    f_keep = mdir / "231 - 2 Much.mp4"
    f_extra = mdir / "2 Much.mp4"
    f_live = mdir / "21 - Justin Bieber - 2 Much (Live from Paris).mp4"

    f_keep.write_bytes(_make_audio_bytes(b"K"))
    f_extra.write_bytes(_make_audio_bytes(b"E") + b"extra")
    f_live.write_bytes(_make_audio_bytes(b"L") + b"live123")

    with db_mod.get_db() as conn:
        conn.execute(
            """
            INSERT INTO tracks (drive, rel_path, filename, title, artist, album, duration, file_size, added_at, file_hash, track_uid)
            VALUES (?, 'Music/Darwinn/231 - 2 Much.mp4', '231 - 2 Much.mp4', '2 Much', 'Justin Bieber', 'Justice', 153.0, ?, '2026-12-27 10:00:00', 'h1', 'u1')
            """,
            (drv, f_keep.stat().st_size),
        )
        tid_keep = conn.execute("SELECT last_insert_rowid() AS id").fetchone()["id"]
        conn.execute(
            """
            INSERT INTO tracks (drive, rel_path, filename, title, artist, album, duration, file_size, added_at, file_hash, track_uid)
            VALUES (?, 'Music/Darwinn/2 Much.mp4', '2 Much.mp4', '2 Much', 'Justin Bieber', 'Justice', 154.5, ?, '2026-12-27 10:01:00', 'h2', 'u2')
            """,
            (drv, f_extra.stat().st_size),
        )
        tid_extra = conn.execute("SELECT last_insert_rowid() AS id").fetchone()["id"]
        conn.execute(
            """
            INSERT INTO tracks (drive, rel_path, filename, title, artist, album, duration, file_size, added_at, file_hash, track_uid)
            VALUES (?, 'Music/Darwinn/21 - Justin Bieber - 2 Much (Live from Paris).mp4', '21 - Justin Bieber - 2 Much (Live from Paris).mp4', '2 Much (Live from Paris)', 'Justin Bieber', 'Unknown Album', 153.0, ?, '2026-12-27 10:02:00', 'h3', 'u3')
            """,
            (drv, f_live.stat().st_size),
        )
        conn.execute(
            "INSERT INTO playlists (name, created_at, profile_id) VALUES ('Pop', '2026-12-27 10:00:00', 1)"
        )
        pl_id = conn.execute("SELECT last_insert_rowid() AS id").fetchone()["id"]
        conn.execute("INSERT INTO playlist_tracks (playlist_id, track_id, position) VALUES (?, ?, 0)", (pl_id, tid_extra))
        conn.execute(
            "INSERT INTO play_logs (track_id, played_at, seconds_listened, completed, profile_id) VALUES (?, '2026-12-27 10:05:00', 100, 1, 1)",
            (tid_extra,),
        )
        conn.commit()

    res = remote.get("/api/duplicates/music-similar", headers=headers)
    assert res.status_code == 200, res.text
    groups = res.json()["groups"]
    assert len(groups) == 1
    grouped_ids = {t["id"] for t in groups[0]["tracks"]}
    assert grouped_ids == {tid_keep, tid_extra}

    # Resolve: keep tid_keep, move tid_extra to Recycle Bin, merge play_logs & playlist_tracks
    r_res = remote.post(
        "/api/duplicates/music-similar/resolve",
        headers=headers,
        json={"keep_track_id": tid_keep, "trash_track_ids": [tid_extra]},
    )
    assert r_res.status_code == 200, r_res.text
    assert r_res.json()["trashed_count"] == 1

    assert f_keep.exists()
    assert not f_extra.exists()
    assert f_live.exists()

    with db_mod.get_db() as conn:
        plays = conn.execute("SELECT COALESCE(SUM(completed), 0) AS c FROM play_logs WHERE track_id = ?", (tid_keep,)).fetchone()["c"]
        assert plays == 1
        in_pl = conn.execute("SELECT COUNT(*) AS c FROM playlist_tracks WHERE playlist_id = ? AND track_id = ?", (pl_id, tid_keep)).fetchone()["c"]
        assert in_pl == 1
