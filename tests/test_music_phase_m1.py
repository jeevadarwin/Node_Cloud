import shutil
from pathlib import Path

import backend.core.auth as auth_mod
import backend.core.config as cfg_mod
import backend.core.database as db_mod
import backend.services.scanner as scan_mod
import backend.services.trash as trash_mod


def _make_fake_audio(path: Path, payload: bytes = b"ID3" + b"\x01\x02\x03\x04" * 4096) -> Path:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(payload)
    return path


def test_track_move_relinks_by_file_hash_and_preserves_playlist(isolated_env):
    drv = isolated_env["drive"]
    root = isolated_env["drv_root"]
    client = isolated_env["remote_client"]
    headers = isolated_env["headers"]

    src = _make_fake_audio(root / "Music" / "alpha_song.mp3", b"ID3" + b"A" * 80000)
    track_id = scan_mod.index_audio_file(drv, root, src)
    assert track_id is not None

    with db_mod.get_db() as conn:
        row = conn.execute("SELECT id, track_uid, file_hash FROM tracks WHERE id = ?", (track_id,)).fetchone()
        assert row is not None
        orig_uid = row["track_uid"]
        orig_hash = row["file_hash"]
        assert orig_uid
        assert orig_hash

    res_pl = client.post("/api/playlists", json={"name": "Favorites", "track_ids": [track_id]}, headers=headers)
    assert res_pl.status_code == 200
    pl_id = res_pl.json()["id"]

    # Simulate external rename/move on disk
    dst = root / "Music" / "Renamed" / "alpha_renamed.mp3"
    dst.parent.mkdir(parents=True, exist_ok=True)
    shutil.move(str(src), str(dst))

    relinked_id = scan_mod.index_audio_file(drv, root, dst)
    assert relinked_id == track_id

    with db_mod.get_db() as conn:
        row2 = conn.execute("SELECT id, rel_path, track_uid, file_hash FROM tracks WHERE id = ?", (track_id,)).fetchone()
        assert row2["rel_path"] == "Music/Renamed/alpha_renamed.mp3"
        assert row2["track_uid"] == orig_uid
        assert row2["file_hash"] == orig_hash

    pls = client.get("/api/playlists", headers=headers).json()["playlists"]
    fav = next(p for p in pls if p["id"] == pl_id)
    assert len(fav["tracks"]) == 1
    assert fav["tracks"][0]["id"] == track_id
    assert fav["tracks"][0]["available"] is True


def test_restore_from_trash_relinks_playlist_on_collision_rename(isolated_env):
    drv = isolated_env["drive"]
    root = isolated_env["drv_root"]
    client = isolated_env["remote_client"]
    headers = isolated_env["headers"]

    src = _make_fake_audio(root / "Music" / "beta_song.mp3", b"ID3" + b"B" * 80000)
    track_id = scan_mod.index_audio_file(drv, root, src)
    assert track_id is not None

    res_pl = client.post("/api/playlists", json={"name": "Workout", "track_ids": [track_id]}, headers=headers)
    assert res_pl.status_code == 200
    pl_id = res_pl.json()["id"]

    # Delete via API -> moves to Recycle Bin
    del_res = client.delete("/api/files", params={"drive": drv, "path": "Music/beta_song.mp3"}, headers=headers)
    assert del_res.status_code == 200

    # Create a colliding file at the original path so restore must rename
    _make_fake_audio(root / "Music" / "beta_song.mp3", b"ID3" + b"C" * 50000)

    trash_list = client.get("/api/trash", headers=headers).json()["items"]
    assert len(trash_list) == 1
    trash_id = trash_list[0]["id"]

    restore_res = client.post(f"/api/trash/{trash_id}/restore", headers=headers)
    assert restore_res.status_code == 200
    restored_rel = restore_res.json()["restored_path"]
    assert restored_rel != "Music/beta_song.mp3"

    pls = client.get("/api/playlists", headers=headers).json()["playlists"]
    wk = next(p for p in pls if p["id"] == pl_id)
    assert len(wk["tracks"]) == 1
    assert wk["tracks"][0]["rel_path"] == restored_rel
    assert wk["tracks"][0]["available"] is True


def test_offline_drive_playlist_marks_unavailable_instead_of_dropping(isolated_env):
    drv = isolated_env["drive"]
    root = isolated_env["drv_root"]
    client = isolated_env["remote_client"]
    headers = isolated_env["headers"]

    src = _make_fake_audio(root / "Music" / "gamma_song.mp3", b"ID3" + b"G" * 80000)
    track_id = scan_mod.index_audio_file(drv, root, src)
    assert track_id is not None

    res_pl = client.post("/api/playlists", json={"name": "Roadtrip", "track_ids": [track_id]}, headers=headers)
    assert res_pl.status_code == 200
    pl_id = res_pl.json()["id"]

    # Simulate drive offline by pointing DRIVES[drv] to a non-existent folder
    orig_root = cfg_mod.DRIVES[drv]
    offline_path = str(isolated_env["tmp_path"] / "DisconnectedDrive")
    cfg_mod.DRIVES[drv] = offline_path
    auth_mod.DRIVES[drv] = offline_path
    try:
        pls = client.get("/api/playlists", headers=headers).json()["playlists"]
        rt = next(p for p in pls if p["id"] == pl_id)
        assert len(rt["tracks"]) == 1
        assert rt["tracks"][0]["id"] == track_id
        assert rt["tracks"][0]["available"] is False
        assert rt["tracks"][0]["unavailable_reason"] == "drive_offline"
    finally:
        cfg_mod.DRIVES[drv] = orig_root
        auth_mod.DRIVES[drv] = orig_root


def test_playback_state_continuity_and_readonly_role(isolated_env):
    drv = isolated_env["drive"]
    root = isolated_env["drv_root"]
    client = isolated_env["remote_client"]
    headers = isolated_env["headers"]

    src = _make_fake_audio(root / "Music" / "delta_song.mp3", b"ID3" + b"D" * 80000)
    track_id = scan_mod.index_audio_file(drv, root, src)
    assert track_id is not None

    _, ro_token = auth_mod.mint_device_token("ReadOnlyTablet", role="read_only")
    ro_headers = {"X-API-Key": ro_token}

    # Read-only device can save playback state
    save_res = client.post(
        "/api/music/playback-state",
        json={
            "track_id": track_id,
            "queue_track_ids": [track_id],
            "current_index": 0,
            "position_ms": 42000,
            "is_playing": True,
        },
        headers=ro_headers,
    )
    assert save_res.status_code == 200

    # Admin phone queries playback state -> sees ReadOnlyTablet as is_other_device=True
    get_res = client.get("/api/music/playback-state", headers=headers)
    assert get_res.status_code == 200
    session = get_res.json()["session"]
    assert session is not None
    assert session["device_name"] == "ReadOnlyTablet"
    assert session["position_ms"] == 42000
    assert session["is_other_device"] is True
    assert session["track"]["id"] == track_id
