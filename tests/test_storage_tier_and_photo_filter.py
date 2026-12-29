from io import BytesIO
from pathlib import Path

from PIL import Image

import backend.core.config as cfg_mod
import backend.core.database as db_mod
import backend.routers.admin as admin_router_mod
import backend.services.scanner as scan_mod


def _make_img_bytes(fmt: str = "JPEG", color=(40, 130, 220)) -> bytes:
    buf = BytesIO()
    Image.new("RGB", (64, 64), color).save(buf, format=fmt)
    return buf.getvalue()


def test_scanner_excludes_music_thumbnails_and_cache_images(isolated_env, monkeypatch):
    drv_root: Path = isolated_env["drv_root"]
    drive = isolated_env["drive"]

    # Simulate server directory sitting inside the scanned parent drive
    sim_server = drv_root / "Projects" / "Server"
    sim_data_cache = sim_server / "data" / "cache" / "covers"
    sim_data_cache.mkdir(parents=True, exist_ok=True)
    monkeypatch.setattr(scan_mod, "BASE_DIR", sim_server)
    monkeypatch.setattr(scan_mod, "DATA_DIR", sim_server / "data")
    monkeypatch.setattr(scan_mod, "CACHE_DIR", sim_server / "data" / "cache")

    cache_cov = drv_root / ".nodecloud_cache" / "covers" / "1.jpg"
    cache_cov.parent.mkdir(parents=True, exist_ok=True)
    cache_cov.write_bytes(_make_img_bytes("JPEG", (200, 10, 10)))

    server_cov = sim_data_cache / "2.jpg"
    server_cov.write_bytes(_make_img_bytes("JPEG", (10, 200, 10)))

    music_dir = drv_root / "Music" / "Album"
    music_dir.mkdir(parents=True, exist_ok=True)
    (music_dir / "Song.mp4").write_bytes(b"\x00\x00\x00\x18ftypmp42" + b"\x00" * 512)
    (music_dir / "Song.webp").write_bytes(_make_img_bytes("WEBP", (90, 90, 200)))
    (music_dir / "cover.jpg").write_bytes(_make_img_bytes("JPEG", (200, 200, 10)))

    # Sibling sidecar outside Music/ folder next to an audio file should also be skipped
    dl_dir = drv_root / "Downloads"
    dl_dir.mkdir(parents=True, exist_ok=True)
    (dl_dir / "Track.m4a").write_bytes(b"\x00\x00\x00\x18ftypM4A " + b"\x00" * 256)
    (dl_dir / "Track.jpg").write_bytes(_make_img_bytes("JPEG", (150, 80, 180)))
    (dl_dir / "folder.png").write_bytes(_make_img_bytes("PNG", (80, 150, 180)))

    real_photo = drv_root / "Photos" / "IMG_001.jpg"
    real_photo.parent.mkdir(parents=True, exist_ok=True)
    real_photo.write_bytes(_make_img_bytes("JPEG", (30, 140, 240)))

    scan_mod.scan_all_drives()

    with db_mod.get_db() as conn:
        rows = conn.execute("SELECT drive, rel_path FROM media ORDER BY id").fetchall()
    assert [(r["drive"], r["rel_path"]) for r in rows] == [(drive, "Photos/IMG_001.jpg")]


def test_purge_music_thumbnails_from_media_preserves_disk_files(isolated_env):
    drv_root: Path = isolated_env["drv_root"]
    drive = isolated_env["drive"]

    cov_file = drv_root / ".covers" / "1.jpg"
    cov_file.parent.mkdir(parents=True, exist_ok=True)
    cov_file.write_bytes(_make_img_bytes("JPEG"))

    song_thumb = drv_root / "Music" / "Song.webp"
    song_thumb.parent.mkdir(parents=True, exist_ok=True)
    song_thumb.write_bytes(_make_img_bytes("WEBP"))

    real_photo = drv_root / "Photos" / "IMG_KEEP.jpg"
    real_photo.parent.mkdir(parents=True, exist_ok=True)
    real_photo.write_bytes(_make_img_bytes("JPEG"))

    with db_mod.get_db() as conn:
        conn.execute(
            """
            INSERT INTO media (id, drive, rel_path, filename, media_type, taken_at, width, height, file_size, hash)
            VALUES
              (101, ?, '.covers/1.jpg', '1.jpg', 'image', '2026-01-01 00:00:00', 64, 64, 100, 'h101'),
              (102, ?, 'Music/Song.webp', 'Song.webp', 'image', '2026-01-01 00:00:00', 64, 64, 100, 'h102'),
              (103, ?, 'Photos/IMG_KEEP.jpg', 'IMG_KEEP.jpg', 'image', '2026-01-01 00:00:00', 64, 64, 100, 'h103')
            """,
            (drive, drive, drive),
        )
        conn.execute(
            """
            INSERT INTO search_fts (entity_type, entity_id, drive, rel_path, title, subtitle, body_text, size_bytes, item_date)
            VALUES
              ('photo', '101', ?, '.covers/1.jpg', '1.jpg', '', '', 100, '2026-01-01'),
              ('photo', '102', ?, 'Music/Song.webp', 'Song.webp', '', '', 100, '2026-01-01'),
              ('photo', '103', ?, 'Photos/IMG_KEEP.jpg', 'IMG_KEEP.jpg', '', '', 100, '2026-01-01')
            """,
            (drive, drive, drive),
        )
        conn.commit()

    res = scan_mod.purge_music_thumbnails_from_media()
    assert res["removed"] == 2

    with db_mod.get_db() as conn:
        media_ids = [r["id"] for r in conn.execute("SELECT id FROM media ORDER BY id").fetchall()]
        fts_ids = [
            int(r["entity_id"])
            for r in conn.execute("SELECT entity_id FROM search_fts WHERE entity_type = 'photo'").fetchall()
        ]

    assert media_ids == [103]
    assert fts_ids == [103]
    # Files on disk must NEVER be deleted
    assert cov_file.exists()
    assert song_thumb.exists()
    assert real_photo.exists()


def test_storage_tier_tagging_and_auto_cache_routing(isolated_env):
    tmp_path: Path = isolated_env["tmp_path"]
    local = isolated_env["local_client"]
    remote = isolated_env["remote_client"]
    headers = isolated_env["headers"]

    ssd_root = tmp_path / "SSD_A"
    hdd_root = tmp_path / "HDD_1"
    ssd_root.mkdir(parents=True, exist_ok=True)
    hdd_root.mkdir(parents=True, exist_ok=True)

    save_res = local.post(
        "/api/admin/drives",
        json={
            "drives": {"SSD_A": str(ssd_root), "HDD_1": str(hdd_root)},
            "drive_tiers": {"SSD_A": "fastest", "HDD_1": "lower"},
        },
    )
    assert save_res.status_code == 200, save_res.text

    assert cfg_mod.get_active_cache_dir().resolve() == (ssd_root / ".nodecloud_cache").resolve()
    assert cfg_mod.get_cache_covers_dir().resolve() == (ssd_root / ".nodecloud_cache" / "covers").resolve()

    stor_a = remote.get("/api/storage", headers=headers).json()["drives"]
    by_name_a = {d["drive"]: d for d in stor_a}
    assert by_name_a["SSD_A"]["speed_tier"] == "fastest"
    assert by_name_a["SSD_A"]["is_cache_drive"] is True
    assert by_name_a["HDD_1"]["speed_tier"] == "lower"
    assert by_name_a["HDD_1"]["is_cache_drive"] is False

    # Switching HDD_1 to 'fastest' automatically demotes SSD_A to 'lower'
    tier_res = local.patch("/api/admin/drives/HDD_1/tier", json={"speed_tier": "fastest"})
    assert tier_res.status_code == 200, tier_res.text
    assert tier_res.json()["drive_tiers"]["SSD_A"] == "lower"
    assert tier_res.json()["drive_tiers"]["HDD_1"] == "fastest"
    assert cfg_mod.get_active_cache_dir().resolve() == (hdd_root / ".nodecloud_cache").resolve()

    adm_drives = {d["drive"]: d for d in local.get("/api/admin/drives").json()["drives"]}
    assert adm_drives["HDD_1"]["speed_tier"] == "fastest"
    assert adm_drives["HDD_1"]["is_cache_drive"] is True
    assert adm_drives["SSD_A"]["speed_tier"] == "lower"
    assert adm_drives["SSD_A"]["is_cache_drive"] is False

    # Taking the 'fastest' drive offline falls back cleanly to DATA_DIR/cache
    cfg_mod.DRIVES["HDD_1"] = str(tmp_path / "MissingOfflineHDD")
    assert cfg_mod.get_active_cache_dir().resolve() == cfg_mod.CACHE_DIR.resolve()


def test_nodecloud_cache_hidden_from_files_and_search(isolated_env):
    drv_root: Path = isolated_env["drv_root"]
    drive = isolated_env["drive"]
    remote = isolated_env["remote_client"]
    headers = isolated_env["headers"]

    cache_img = drv_root / ".nodecloud_cache" / "covers" / "hidden_secret_cover.jpg"
    cache_img.parent.mkdir(parents=True, exist_ok=True)
    cache_img.write_bytes(_make_img_bytes("JPEG"))

    vis_dir = drv_root / "Documents"
    vis_dir.mkdir(parents=True, exist_ok=True)
    (vis_dir / "notes.txt").write_text("visible file content", encoding="utf-8")

    scan_mod.scan_all_drives()

    files_res = remote.get(f"/api/files?drive={drive}&path=", headers=headers)
    assert files_res.status_code == 200
    names = [it["name"] for it in files_res.json()["items"]]
    assert ".nodecloud_cache" not in names
    assert "Documents" in names

    search_res = remote.get("/api/search?q=hidden_secret_cover", headers=headers)
    assert search_res.status_code == 200
    data = search_res.json()
    assert data["folders"] == []
    assert data["photos"] == []
    assert data["documents"] == []
