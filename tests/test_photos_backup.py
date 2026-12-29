import hashlib
import io
from pathlib import Path

from PIL import Image

import backend.core.database as db_mod
import backend.routers.photos as photos_router


def _make_png_bytes(color=(10, 140, 220)) -> bytes:
    buf = io.BytesIO()
    Image.new("RGB", (32, 32), color).save(buf, format="PNG")
    return buf.getvalue()


def test_check_existing_matches_sha256_even_when_renamed(isolated_env):
    remote = isolated_env["remote_client"]
    headers = isolated_env["headers"]
    drv = isolated_env["drive"]

    img_bytes = _make_png_bytes((20, 160, 90))
    sha = hashlib.sha256(img_bytes).hexdigest()

    up = remote.post(
        "/api/photos/upload",
        headers={**headers, "X-File-SHA256": sha},
        data={"drive": drv},
        files=[("files", ("original_cam.png", img_bytes, "image/png"))],
    )
    assert up.status_code == 200, up.text
    uj = up.json()
    assert uj["verified"] is True
    assert uj["sha256"] == sha

    chk = remote.post(
        "/api/photos/check_existing",
        headers=headers,
        json={
            "items": [
                {
                    "client_id": "asset-renamed",
                    "filename": "totally_different_name.png",
                    "size_bytes": len(img_bytes),
                    "sha256": sha,
                },
                {
                    "client_id": "asset-new",
                    "filename": "brand_new.png",
                    "size_bytes": 123,
                    "sha256": "0" * 64,
                },
            ]
        },
    )
    assert chk.status_code == 200, chk.text
    cj = chk.json()
    assert sha in cj["existing_hashes"]
    assert "asset-renamed" not in cj["missing_client_ids"]
    assert "asset-new" in cj["missing_client_ids"]


def test_photo_upload_hash_mismatch_returns_422_and_cleans_tmp(isolated_env):
    remote = isolated_env["remote_client"]
    headers = isolated_env["headers"]
    drv = isolated_env["drive"]
    drv_root: Path = isolated_env["drv_root"]

    img_bytes = _make_png_bytes((220, 60, 60))
    actual_sha = hashlib.sha256(img_bytes).hexdigest()
    wrong_sha = "f" * 64

    res = remote.post(
        "/api/photos/upload",
        headers={**headers, "X-File-SHA256": wrong_sha},
        data={"drive": drv},
        files=[("files", ("bad_hash.png", img_bytes, "image/png"))],
    )
    assert res.status_code == 422, res.text
    rj = res.json()
    assert rj["error"] == "hash_mismatch"
    assert rj["expected"] == wrong_sha
    assert rj["actual"] == actual_sha

    photos_dir = drv_root / "Photos"
    if photos_dir.exists():
        assert list(photos_dir.rglob("*.tmp")) == []

    with db_mod.get_db() as conn:
        cnt = conn.execute("SELECT COUNT(*) FROM media WHERE hash = ?", (actual_sha,)).fetchone()[0]
    assert cnt == 0


def test_timeline_index_returns_month_year_buckets(isolated_env):
    remote = isolated_env["remote_client"]
    headers = isolated_env["headers"]
    drv = isolated_env["drive"]
    drv_root: Path = isolated_env["drv_root"]

    for fname, taken in [
        ("a.jpg", "2026-12-20 10:00:00"),
        ("b.jpg", "2026-12-05 11:00:00"),
        ("c.jpg", "2026-11-15 09:00:00"),
    ]:
        (drv_root / fname).write_bytes(b"img")
        with db_mod.get_db() as conn:
            conn.execute(
                """
                INSERT INTO media (drive, rel_path, filename, media_type, taken_at, file_size, hash)
                VALUES (?, ?, ?, 'image', ?, 3, ?)
                """,
                (drv, fname, fname, taken, f"hash_{fname}"),
            )
            conn.commit()

    res = remote.get(f"/api/photos/timeline-index?drive={drv}", headers=headers)
    assert res.status_code == 200, res.text
    body = res.json()
    assert body["total"] == 3
    assert body["buckets"] == [
        {"year": 2026, "month": 12, "count": 2, "start_offset": 0},
        {"year": 2026, "month": 11, "count": 1, "start_offset": 2},
    ]


def test_batch_photo_delete_preserves_db_on_trash_failure(isolated_env, monkeypatch):
    remote = isolated_env["remote_client"]
    headers = isolated_env["headers"]
    drv = isolated_env["drive"]
    drv_root: Path = isolated_env["drv_root"]

    (drv_root / "keep_me.jpg").write_bytes(b"keep")
    with db_mod.get_db() as conn:
        cur = conn.execute(
            """
            INSERT INTO media (drive, rel_path, filename, media_type, taken_at, file_size, hash)
            VALUES (?, 'keep_me.jpg', 'keep_me.jpg', 'image', '2026-12-25 12:00:00', 4, 'hash_keep')
            """,
            (drv,),
        )
        pid = cur.lastrowid
        conn.commit()

    def _boom(*args, **kwargs):
        raise OSError("Simulated disk I/O error")

    monkeypatch.setattr(photos_router, "move_to_trash", _boom)

    res = remote.post("/api/photos/delete", headers=headers, json={"ids": [pid]})
    assert res.status_code == 200, res.text
    rj = res.json()
    assert rj["deleted_count"] == 0
    assert len(rj["errors"]) == 1
    assert rj["errors"][0]["id"] == pid

    with db_mod.get_db() as conn:
        row = conn.execute("SELECT id FROM media WHERE id = ?", (pid,)).fetchone()
    assert row is not None
