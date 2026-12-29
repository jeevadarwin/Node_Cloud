import json
from io import BytesIO
from pathlib import Path

from PIL import Image

from backend.services.scanner import index_audio_file, index_media_file, scan_all_videos
from books import index_book_file
import backend.core.database as db_mod


def _make_png_bytes(color=(200, 40, 40)) -> bytes:
    buf = BytesIO()
    Image.new("RGB", (120, 120), color).save(buf, format="PNG")
    return buf.getvalue()


def _pair_device(local_client, device_name: str, **kwargs) -> tuple[dict, dict]:
    res = local_client.post(
        "/api/admin/devices/pair",
        json={"device_name": device_name, **kwargs},
    )
    assert res.status_code == 200, res.text
    data = res.json()
    return data, {"X-API-Key": data["token"]}


def test_pairing_assigns_distinct_profiles_automatically(isolated_env):
    local = isolated_env["local_client"]
    remote = isolated_env["remote_client"]

    # Create profile and pair without photo_scope / allowed_drives parameters
    prof_res = local.post("/api/admin/profiles", json={"name": "Family Member"})
    assert prof_res.status_code == 200, prof_res.text
    created_prof = prof_res.json()["profile"]
    assert "photo_scope" not in created_prof
    assert "allowed_drives" not in created_prof

    pair_a, hdr_a = _pair_device(local, "Phone A")
    pair_b, hdr_b = _pair_device(
        local,
        "Phone B",
        create_profile=True,
        new_profile_name="Alex",
    )

    me_a = remote.get("/api/auth/me", headers=hdr_a).json()
    me_b = remote.get("/api/auth/me", headers=hdr_b).json()

    assert me_a["profile_id"] == 1
    assert me_a["profile_name"] == "Owner"
    assert me_a["is_owner"] is True
    assert "photo_scope" not in me_a
    assert "allowed_drives" not in me_a

    assert me_b["profile_id"] != 1
    assert me_b["profile_name"] == "Alex"
    assert me_b["is_owner"] is False
    assert "photo_scope" not in me_b
    assert "allowed_drives" not in me_b

    qr_b = json.loads(pair_b["qr_payload"])
    assert qr_b["profile_id"] == me_b["profile_id"]
    assert qr_b["profile_name"] == "Alex"


def test_complete_history_and_state_isolation_between_profiles(isolated_env):
    local = isolated_env["local_client"]
    remote = isolated_env["remote_client"]
    drv_root: Path = isolated_env["drv_root"]
    drive = isolated_env["drive"]

    _, hdr_a = _pair_device(local, "Owner Phone")
    _, hdr_b = _pair_device(
        local,
        "Alex Phone",
        create_profile=True,
        new_profile_name="Alex",
    )

    # Create sample video, audio track, book, and photo on disk
    vid_file = drv_root / "Media" / "demo_movie.mp4"
    vid_file.parent.mkdir(parents=True, exist_ok=True)
    vid_file.write_bytes(b"\x00\x00\x00\x18ftypmp42" + b"\x00" * 1024)
    scan_all_videos()
    vids_a = remote.get("/api/videos", headers=hdr_a).json()["items"]
    assert len(vids_a) >= 1
    vid_id = vids_a[0]["id"]

    music_file = drv_root / "Music" / "demo_song.mp3"
    music_file.parent.mkdir(parents=True, exist_ok=True)
    music_file.write_bytes(b"ID3" + b"\x00" * 4096)
    track_id = index_audio_file(drive, drv_root, music_file)
    assert track_id is not None

    book_file = drv_root / "Books" / "demo_book.txt"
    book_file.parent.mkdir(parents=True, exist_ok=True)
    book_file.write_text("Chapter 1\n\nSome content for testing isolation.\n", encoding="utf-8")
    book_rec = index_book_file(drive, drv_root, book_file, drv_root / "bcovers", db_mod.get_db, db_mod._db_lock)
    assert book_rec is not None
    book_id = book_rec["id"]

    photo_file = drv_root / "Photos" / "shared_view.png"
    photo_file.parent.mkdir(parents=True, exist_ok=True)
    photo_file.write_bytes(_make_png_bytes((10, 120, 200)))
    photo_rec = index_media_file(drive, drv_root, photo_file, owner_profile_id=1)
    assert photo_rec is not None
    photo_id = photo_rec["id"]

    # Phone A creates watch progress, music play log, playlist, favorite song, book progress/bookmark/session, and photo favorite
    assert remote.post(
        f"/api/videos/{vid_id}/progress",
        json={"position_seconds": 120.0, "duration_seconds": 600.0},
        headers=hdr_a,
    ).status_code == 200
    assert remote.post(
        "/api/music/heartbeat",
        json={"track_id": track_id, "seconds_delta": 45, "completed": True},
        headers=hdr_a,
    ).status_code == 200
    assert remote.post(
        "/api/playlists",
        json={"name": "Owner Mix", "track_ids": [track_id]},
        headers=hdr_a,
    ).status_code == 200
    assert remote.post(
        f"/api/music/tracks/{track_id}/favorite",
        json={"favorite": True},
        headers=hdr_a,
    ).status_code == 200
    assert remote.post(
        f"/api/books/{book_id}/progress",
        json={"current_page": 2, "current_chapter": 1, "progress_pct": 50.0},
        headers=hdr_a,
    ).status_code == 200
    assert remote.post(
        f"/api/books/{book_id}/bookmarks",
        json={"page_number": 1, "chapter_index": 0, "label": "Owner Bookmark"},
        headers=hdr_a,
    ).status_code == 200
    assert remote.post(
        f"/api/books/{book_id}/reading-session",
        json={"duration_sec": 300, "pages_delta": 5},
        headers=hdr_a,
    ).status_code == 200
    assert remote.post(
        f"/api/photos/{photo_id}/favorite",
        json={"value": True},
        headers=hdr_a,
    ).status_code == 200

    # Phone B must see ZERO of Phone A's personal activity/tracking state
    dash_b = remote.get("/api/dashboard", headers=hdr_b).json()
    assert dash_b["continue_watching"] == []
    assert dash_b["continue_items"] == []

    vids_b = remote.get("/api/videos", headers=hdr_b).json()
    assert vids_b["continue_watching"] == []
    assert vids_b["items"][0]["resume_position_seconds"] == 0

    mhome_b = remote.get("/api/music/home", headers=hdr_b).json()
    assert mhome_b["stats"]["all_time_plays"] == 0
    assert mhome_b["stats"]["all_time_seconds"] == 0
    assert mhome_b["on_repeat"] == []

    reports_b = remote.get("/api/music/reports?period=monthly", headers=hdr_b).json()
    assert reports_b["total_plays"] == 0
    assert reports_b["total_listen_seconds"] == 0

    pls_b = remote.get("/api/music/playlists", headers=hdr_b).json()["playlists"]
    assert pls_b == []

    favs_b = remote.get("/api/music/favorites", headers=hdr_b).json()["tracks"]
    assert favs_b == []

    mlib_b = remote.get("/api/music/library", headers=hdr_b).json()["tracks"]
    assert mlib_b[0]["is_favorite"] is False

    bstate_b = remote.get(f"/api/books/{book_id}/state", headers=hdr_b).json()
    assert bstate_b["state"] is None
    bms_b = remote.get(f"/api/books/{book_id}/bookmarks", headers=hdr_b).json()["bookmarks"]
    assert bms_b == []
    banalytics_b = remote.get("/api/books/analytics", headers=hdr_b).json()
    assert banalytics_b["total_read_seconds"] == 0

    pfav_b = remote.get("/api/photos?favorite=true", headers=hdr_b).json()["items"]
    assert pfav_b == []


def test_shared_media_library_and_shared_uploads_across_profiles(isolated_env):
    local = isolated_env["local_client"]
    remote = isolated_env["remote_client"]
    drv_root: Path = isolated_env["drv_root"]
    drive = isolated_env["drive"]

    _, hdr_a = _pair_device(local, "Owner Phone")
    _, hdr_b = _pair_device(
        local,
        "Guest Phone",
        create_profile=True,
        new_profile_name="Guest",
    )

    # Owner's photo, video, shared folder, and album
    owner_photo = drv_root / "Photos" / "owner_shared_trip.png"
    owner_photo.parent.mkdir(parents=True, exist_ok=True)
    owner_photo.write_bytes(_make_png_bytes((220, 50, 50)))
    rec_a = index_media_file(drive, drv_root, owner_photo, owner_profile_id=1)
    assert rec_a is not None
    photo_a_id = rec_a["id"]

    vid_file = drv_root / "Media" / "shared_movie.mp4"
    vid_file.parent.mkdir(parents=True, exist_ok=True)
    vid_file.write_bytes(b"\x00\x00\x00\x18ftypmp42" + b"\x00" * 1024)
    scan_all_videos()

    alb_res = remote.post(
        "/api/photos/albums",
        json={"name": "Shared Trip", "media_ids": [photo_a_id]},
        headers=hdr_a,
    )
    assert alb_res.status_code == 200
    alb_id = alb_res.json()["id"]

    # Phone B sees Owner's photos, album, videos, files, drives, search results, and dashboard recently_added
    photos_b = remote.get("/api/photos", headers=hdr_b).json()["items"]
    assert any(p["id"] == photo_a_id for p in photos_b)
    assert remote.get(f"/api/photos/{photo_a_id}/full", headers=hdr_b).status_code == 200

    albums_b = remote.get("/api/photos/albums", headers=hdr_b).json()["albums"]
    assert any(a["id"] == alb_id for a in albums_b)

    vids_b = remote.get("/api/videos", headers=hdr_b).json()["items"]
    assert any(v["title"] == "shared_movie" for v in vids_b)

    files_b = remote.get(f"/api/files?drive={drive}&path=Photos", headers=hdr_b)
    assert files_b.status_code == 200
    assert any(it["name"] == "owner_shared_trip.png" for it in files_b.json()["items"])

    dash_b = remote.get("/api/dashboard", headers=hdr_b).json()
    assert any(it.get("media_id") == photo_a_id for it in dash_b["recently_added"])

    search_b = remote.get("/api/search?q=owner_shared_trip", headers=hdr_b).json()
    assert any(p["id"] == photo_a_id for p in search_b["photos"])

    # Phone B uploads a photo -> lands in standard shared Photos/ folder and is visible to Phone A too
    up_res = remote.post(
        "/api/photos/upload",
        data={"drive": drive},
        files={"files": ("guest_selfie.png", _make_png_bytes((40, 200, 90)), "image/png")},
        headers=hdr_b,
    )
    assert up_res.status_code == 200, up_res.text
    up_item = up_res.json()["uploaded"][0]
    assert up_item["rel_path"].startswith("Photos/")
    assert not up_item["rel_path"].startswith("NodeCloud_Users/")

    photos_a = remote.get("/api/photos", headers=hdr_a).json()["items"]
    assert any(p["id"] == up_item["id"] for p in photos_a)
    assert remote.get(f"/api/photos/{up_item['id']}/full", headers=hdr_a).status_code == 200


def test_cross_device_continuity_shared_within_profile_only(isolated_env):
    local = isolated_env["local_client"]
    remote = isolated_env["remote_client"]
    drv_root: Path = isolated_env["drv_root"]
    drive = isolated_env["drive"]

    _, hdr_a1 = _pair_device(local, "Owner Phone", profile_id=1)
    _, hdr_a2 = _pair_device(local, "Owner Tablet", profile_id=1)
    _, hdr_b = _pair_device(
        local,
        "Other Phone",
        create_profile=True,
        new_profile_name="Other",
    )

    music_file = drv_root / "Music" / "continuity.mp3"
    music_file.parent.mkdir(parents=True, exist_ok=True)
    music_file.write_bytes(b"ID3" + b"\x00" * 4096)
    track_id = index_audio_file(drive, drv_root, music_file)
    assert track_id is not None

    book_file = drv_root / "Books" / "continuity.txt"
    book_file.parent.mkdir(parents=True, exist_ok=True)
    book_file.write_text("Page 1\n\nPage 2 content.\n", encoding="utf-8")
    bk = index_book_file(drive, drv_root, book_file, drv_root / "bcovers", db_mod.get_db, db_mod._db_lock)
    assert bk is not None

    # Phone A1 saves music playback-state and book progress
    assert remote.post(
        "/api/music/playback-state",
        json={"track_id": track_id, "queue_track_ids": [track_id], "current_index": 0, "position_ms": 42000, "is_playing": True},
        headers=hdr_a1,
    ).status_code == 200
    assert remote.post(
        f"/api/books/{bk['id']}/progress",
        json={"current_page": 2, "current_chapter": 1, "progress_pct": 50.0},
        headers=hdr_a1,
    ).status_code == 200

    # Owner Tablet (same profile_id=1) sees is_other_device=True on both!
    m_a2 = remote.get("/api/music/playback-state", headers=hdr_a2).json()
    assert m_a2["session"] is not None
    assert m_a2["session"]["position_ms"] == 42000
    assert m_a2["session"]["is_other_device"] is True

    b_a2 = remote.get(f"/api/books/{bk['id']}/state", headers=hdr_a2).json()
    assert b_a2["state"] is not None
    assert b_a2["state"]["current_chapter"] == 1
    assert b_a2["is_other_device"] is True

    # Other Phone (profile_id=2) sees NEITHER!
    m_b = remote.get("/api/music/playback-state", headers=hdr_b).json()
    assert m_b["session"] is None

    b_b = remote.get(f"/api/books/{bk['id']}/state", headers=hdr_b).json()
    assert b_b["state"] is None
    assert b_b["is_other_device"] is False
