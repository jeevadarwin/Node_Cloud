import time
from pathlib import Path

import backend.core.auth as auth_mod
import backend.core.config as cfg_mod
import backend.core.database as db_mod
import backend.services.scanner as scan_mod
import backend.services.transcoder as transcoder_mod
from backend.services.transcoder import TranscodeBusyError, TranscodeManager


def _make_fake_video(path: Path, payload: bytes = b"\x00\x00\x00\x1cftypisom" + b"\x00" * 4096) -> Path:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(payload)
    return path


def _insert_video_row(
    drv: str,
    root: Path,
    rel_path: str,
    *,
    container: str = "mp4",
    codec: str = "h264/aac",
    audio_codec: str = "aac",
    resolution: str = "1920x1080",
    duration: float = 120.0,
) -> int:
    fp = _make_fake_video(root / rel_path)
    s_name, s_num, e_num, e_title = scan_mod.parse_series_episode(rel_path)
    with db_mod.get_db() as conn:
        conn.execute(
            """
            INSERT INTO videos (
                drive, rel_path, title, file_path, folder_category, size_bytes,
                duration, resolution, codec, audio_codec, container, subtitle_tracks_json,
                series_name, season_number, episode_number, episode_title, added_at
            )
            VALUES (?, ?, ?, ?, 'Media', ?, ?, ?, ?, ?, ?, '[]', ?, ?, ?, ?, '2026-12-26 10:00:00')
            """,
            (
                drv, rel_path, fp.stem, str(fp), fp.stat().st_size,
                duration, resolution, codec, audio_codec, container,
                s_name, s_num, e_num, e_title,
            ),
        )
        conn.commit()
        row = conn.execute("SELECT id FROM videos WHERE drive=? AND rel_path=?", (drv, rel_path)).fetchone()
        return int(row["id"])


def test_transcode_manager_concurrency_replacement_and_reaper(isolated_env, monkeypatch):
    cache_dir = isolated_env["tmp_path"] / "transcode_cache"
    mgr = TranscodeManager(cache_dir=cache_dir, max_concurrent=1, idle_timeout_sec=15)

    class _DummyProc:
        def __init__(self):
            self.returncode = None
            self.stderr = None
            self.terminated = False

        def poll(self):
            return None if not self.terminated else 0

        def terminate(self):
            self.terminated = True

        def wait(self, timeout=None):
            return 0

        def kill(self):
            self.terminated = True

    def _fake_popen(cmd, stdout=None, stderr=None):
        # Create expected playlist so start_session returns immediately
        out_pl = Path(cmd[-1])
        out_pl.parent.mkdir(parents=True, exist_ok=True)
        out_pl.write_text("#EXTM3U\n", encoding="utf-8")
        return _DummyProc()

    monkeypatch.setattr(transcoder_mod, "find_ffmpeg", lambda: "ffmpeg")
    monkeypatch.setattr(transcoder_mod.subprocess, "Popen", _fake_popen)
    mgr._amf_supported = False

    src = _make_fake_video(isolated_env["drv_root"] / "Media" / "movie.mkv")

    s1 = mgr.start_session(1, src, 1080, "720p", 0.0, device_key="dev_1")
    assert s1.session_dir.exists()

    # Competing device is blocked with TranscodeBusyError
    try:
        mgr.start_session(1, src, 1080, "720p", 0.0, device_key="dev_2")
        assert False, "Expected TranscodeBusyError"
    except TranscodeBusyError as exc:
        assert exc.active == 1
        assert exc.limit == 1

    # Same device replaces its own session cleanly
    s2 = mgr.start_session(1, src, 1080, "480p", 12.0, device_key="dev_1")
    assert s2.session_id != s1.session_id
    assert not s1.session_dir.exists()
    assert s2.session_dir.exists()

    # Reaper cleans up expired sessions & temp directories
    reaped = mgr.reap_idle_sessions(now=time.time() + 100)
    assert reaped == 1
    assert not s2.session_dir.exists()


def test_playback_info_offline_and_codec_compatibility(isolated_env):
    drv = isolated_env["drive"]
    root = isolated_env["drv_root"]
    client = isolated_env["remote_client"]
    headers = isolated_env["headers"]

    vid = _insert_video_row(
        drv, root, "Media/sample.mkv",
        container="mkv", codec="hevc/ac3", audio_codec="ac3", resolution="1920x1080",
    )

    web_info = client.get(f"/api/videos/{vid}/playback-info?client=web", headers=headers).json()
    assert web_info["available"] is True
    assert web_info["direct_play_supported"] is False
    assert web_info["transcode_recommended"] is True
    assert "MKV" in web_info["reason"]
    assert "1080p" in web_info["available_qualities"]

    mob_info = client.get(f"/api/videos/{vid}/playback-info?client=mobile", headers=headers).json()
    assert mob_info["available"] is True
    assert mob_info["direct_play_supported"] is True
    assert mob_info["transcode_recommended"] is False

    # Simulate drive offline
    orig_root = cfg_mod.DRIVES[drv]
    offline_path = str(isolated_env["tmp_path"] / "DisconnectedVideoDrive")
    cfg_mod.DRIVES[drv] = offline_path
    auth_mod.DRIVES[drv] = offline_path
    try:
        off_info = client.get(f"/api/videos/{vid}/playback-info?client=mobile", headers=headers).json()
        assert off_info["available"] is False
        assert off_info["unavailable_reason"] == "drive_offline"
    finally:
        cfg_mod.DRIVES[drv] = orig_root
        auth_mod.DRIVES[drv] = orig_root


def test_series_grouping_from_filenames(isolated_env):
    drv = isolated_env["drive"]
    root = isolated_env["drv_root"]
    client = isolated_env["remote_client"]
    headers = isolated_env["headers"]

    _insert_video_row(drv, root, "Media/Shows/Show.S01E02.mkv")
    _insert_video_row(drv, root, "Media/Shows/Show.S01E01.mkv")
    _insert_video_row(drv, root, "Media/Shows/Show.S02E01.mkv")

    res = client.get("/api/videos/series", headers=headers)
    assert res.status_code == 200
    series = res.json()["series"]
    assert len(series) == 1
    show = series[0]
    assert show["series_name"] == "Show"
    assert show["season_count"] == 2
    assert show["episode_count"] == 3
    assert show["seasons"][0]["season_number"] == 1
    assert [e["episode_number"] for e in show["seasons"][0]["episodes"]] == [1, 2]
    assert show["seasons"][1]["season_number"] == 2
    assert [e["episode_number"] for e in show["seasons"][1]["episodes"]] == [1]


def test_video_progress_persists_for_admin_and_readonly(isolated_env):
    drv = isolated_env["drive"]
    root = isolated_env["drv_root"]
    client = isolated_env["remote_client"]
    admin_headers = isolated_env["headers"]

    vid = _insert_video_row(drv, root, "Media/feature.mp4", duration=600.0)
    _, ro_token = auth_mod.mint_device_token("ViewerTablet", role="read_only")
    ro_headers = {"X-API-Key": ro_token}

    r1 = client.post(
        f"/api/videos/{vid}/progress",
        json={"position_seconds": 125.5, "duration_seconds": 600.0},
        headers=ro_headers,
    )
    assert r1.status_code == 200

    detail = client.get(f"/api/videos/{vid}", headers=admin_headers).json()
    assert abs(detail["resume_position_seconds"] - 125.5) < 0.1

    r2 = client.post(
        f"/api/videos/{vid}/progress",
        json={"position_seconds": 310.0, "duration_seconds": 600.0},
        headers=admin_headers,
    )
    assert r2.status_code == 200

    detail2 = client.get(f"/api/videos/{vid}", headers=ro_headers).json()
    assert abs(detail2["resume_position_seconds"] - 310.0) < 0.1
