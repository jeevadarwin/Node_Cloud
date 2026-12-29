import hashlib
import io
from datetime import datetime, timedelta
from pathlib import Path

from PIL import Image, ImageDraw

import backend.core.database as db_mod


def _make_gradient_png(w: int = 128, h: int = 128, shift: int = 0) -> bytes:
    img = Image.new("RGB", (w, h))
    draw = ImageDraw.Draw(img)
    for x in range(w):
        for y in range(h):
            r = (x * 2 + shift) % 256
            g = (y * 2) % 256
            b = ((x + y) // 2) % 256
            img.putpixel((x, y), (r, g, b))
    draw.rectangle((16, 16, w - 16, h - 16), outline=(255, 255, 255), width=3)
    buf = io.BytesIO()
    img.save(buf, format="PNG")
    return buf.getvalue()


def _make_distinct_png(w: int = 128, h: int = 128) -> bytes:
    img = Image.new("RGB", (w, h), (20, 20, 20))
    draw = ImageDraw.Draw(img)
    # Inverse vertical bars pattern so dHash differs strongly
    for x in range(0, w, 16):
        draw.rectangle((x, 0, x + 8, h), fill=(240, 200, 40))
    buf = io.BytesIO()
    img.save(buf, format="PNG")
    return buf.getvalue()


def test_favorites_archives_albums_and_trash_restore(isolated_env):
    remote = isolated_env["remote_client"]
    headers = isolated_env["headers"]
    drv = isolated_env["drive"]

    img_bytes = _make_gradient_png(64, 64)
    up = remote.post(
        "/api/photos/upload",
        headers=headers,
        data={"drive": drv},
        files=[("files", ("fav_test.png", img_bytes, "image/png"))],
    )
    assert up.status_code == 200, up.text
    pid = up.json()["id"]

    # Favorite toggle
    fav = remote.post(f"/api/photos/{pid}/favorite", headers=headers, json={"value": True})
    assert fav.status_code == 200 and fav.json()["is_favorite"] is True

    fav_list = remote.get(f"/api/photos?drive={drv}&favorite=true", headers=headers)
    assert fav_list.status_code == 200
    assert any(x["id"] == pid for x in fav_list.json()["items"])

    # Album CRUD + membership
    alb = remote.post("/api/photos/albums", headers=headers, json={"name": "Trip", "media_ids": [pid]})
    assert alb.status_code == 200
    alb_id = alb.json()["id"]

    alb_photos = remote.get(f"/api/photos?drive={drv}&album_id={alb_id}", headers=headers)
    assert alb_photos.status_code == 200
    assert [x["id"] for x in alb_photos.json()["items"]] == [pid]

    # Soft-delete -> Recycle Bin -> Restore preserves favorite & album membership
    del_res = remote.delete(f"/api/photos/{pid}", headers=headers)
    assert del_res.status_code == 200
    trash_id = del_res.json()["trash_id"]

    res_restore = remote.post(f"/api/trash/{trash_id}/restore", headers=headers)
    assert res_restore.status_code == 200

    restored_favs = remote.get(f"/api/photos?drive={drv}&favorite=true", headers=headers)
    assert len(restored_favs.json()["items"]) == 1
    restored_alb = remote.get(f"/api/photos?drive={drv}&album_id={alb_id}", headers=headers)
    assert len(restored_alb.json()["items"]) == 1

    # Archive hides from default GET /api/photos, shows on ?archived=true
    arch = remote.post(f"/api/photos/{pid}/archive", headers=headers, json={"value": True})
    assert arch.status_code == 200 and arch.json()["is_archived"] is True

    default_list = remote.get(f"/api/photos?drive={drv}", headers=headers)
    assert default_list.json()["total"] == 0
    arch_list = remote.get(f"/api/photos?drive={drv}&archived=true", headers=headers)
    assert arch_list.json()["total"] == 1

    # Delete album cleanly
    del_alb = remote.delete(f"/api/photos/albums/{alb_id}", headers=headers)
    assert del_alb.status_code == 200


def test_photo_details_returns_resolution_size_and_exif(isolated_env):
    remote = isolated_env["remote_client"]
    headers = isolated_env["headers"]
    drv = isolated_env["drive"]

    img_bytes = _make_gradient_png(96, 72)
    up = remote.post(
        "/api/photos/upload",
        headers=headers,
        data={"drive": drv},
        files=[("files", ("detail_shot.png", img_bytes, "image/png"))],
    )
    assert up.status_code == 200
    pid = up.json()["id"]

    det = remote.get(f"/api/photos/{pid}/details", headers=headers)
    assert det.status_code == 200, det.text
    d = det.json()
    assert d["width"] == 96
    assert d["height"] == 72
    assert d["size_bytes"] == len(img_bytes)
    assert "exif" in d


def test_photo_memories_and_map(isolated_env):
    remote = isolated_env["remote_client"]
    headers = isolated_env["headers"]
    drv = isolated_env["drive"]
    drv_root: Path = isolated_env["drv_root"]

    today = datetime.now()
    last_year = (today.replace(year=today.year - 1) - timedelta(days=1)).strftime("%Y-%m-%d 12:00:00")
    cur_year = today.strftime("%Y-%m-%d 12:00:00")

    for fn in ["mem_1yr.jpg", "mem_arch.jpg", "cur_yr.jpg", "gps_only.jpg"]:
        (drv_root / fn).write_bytes(b"imgdata")

    with db_mod.get_db() as conn:
        conn.execute(
            """
            INSERT INTO media (drive, rel_path, filename, media_type, taken_at, file_size, hash, latitude, longitude, is_archived)
            VALUES (?, 'mem_1yr.jpg', 'mem_1yr.jpg', 'image', ?, 7, 'h_mem1', 12.9716, 77.5946, 0)
            """,
            (drv, last_year),
        )
        conn.execute(
            """
            INSERT INTO media (drive, rel_path, filename, media_type, taken_at, file_size, hash, latitude, longitude, is_archived)
            VALUES (?, 'mem_arch.jpg', 'mem_arch.jpg', 'image', ?, 7, 'h_mem_arch', 13.0, 77.0, 1)
            """,
            (drv, last_year),
        )
        conn.execute(
            """
            INSERT INTO media (drive, rel_path, filename, media_type, taken_at, file_size, hash, is_archived)
            VALUES (?, 'cur_yr.jpg', 'cur_yr.jpg', 'image', ?, 7, 'h_cur', 0)
            """,
            (drv, cur_year),
        )
        conn.commit()

    mem = remote.get("/api/photos/memories", headers=headers)
    assert mem.status_code == 200
    mems = mem.json()["memories"]
    assert len(mems) == 1
    assert mems[0]["years_ago"] == 1
    assert [x["filename"] for x in mems[0]["items"]] == ["mem_1yr.jpg"]

    mp = remote.get("/api/photos/map", headers=headers)
    assert mp.status_code == 200
    map_items = mp.json()["items"]
    assert len(map_items) == 1
    assert map_items[0]["filename"] == "mem_1yr.jpg"
    assert abs(map_items[0]["lat"] - 12.9716) < 0.001


def test_similar_photos_groups_dhash_variants_and_separates_distinct(isolated_env):
    remote = isolated_env["remote_client"]
    headers = isolated_env["headers"]
    drv = isolated_env["drive"]

    b1 = _make_gradient_png(128, 128, shift=0)
    # Create a true resized + JPEG-recompressed variant of b1 (different bytes/SHA-256, same scene)
    im = Image.open(io.BytesIO(b1)).resize((96, 96), Image.Resampling.BILINEAR)
    buf2 = io.BytesIO()
    im.save(buf2, format="JPEG", quality=85)
    b2 = buf2.getvalue()
    b3 = _make_distinct_png(128, 128)         # distinct pattern

    assert hashlib.sha256(b1).hexdigest() != hashlib.sha256(b2).hexdigest()

    ids = {}
    for name, payload in [("sim_a.png", b1), ("sim_b.png", b2), ("distinct.png", b3)]:
        up = remote.post(
            "/api/photos/upload",
            headers=headers,
            data={"drive": drv},
            files=[("files", (name, payload, "image/png"))],
        )
        assert up.status_code == 200, up.text
        ids[name] = up.json()["id"]

    sim = remote.get("/api/photos/similar?max_distance=6", headers=headers)
    assert sim.status_code == 200, sim.text
    groups = sim.json()["groups"]
    assert len(groups) == 1
    grp_ids = {it["id"] for it in groups[0]["items"]}
    assert ids["sim_a.png"] in grp_ids
    assert ids["sim_b.png"] in grp_ids
    assert ids["distinct.png"] not in grp_ids
