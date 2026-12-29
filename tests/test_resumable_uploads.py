import hashlib
from pathlib import Path


def test_resumable_three_chunk_upload_and_resume(isolated_env):
    remote = isolated_env["remote_client"]
    headers = isolated_env["headers"]
    drv_root: Path = isolated_env["drv_root"]
    drv = isolated_env["drive"]

    chunk1 = b"CHUNK_ONE_" * 100
    chunk2 = b"CHUNK_TWO_" * 100
    chunk3 = b"CHUNK_END_" * 50
    full_payload = chunk1 + chunk2 + chunk3
    expected_sha = hashlib.sha256(full_payload).hexdigest()

    # 1. Init session
    init_res = remote.post(
        "/api/uploads/init",
        headers=headers,
        json={
            "drive": drv,
            "rel_dir": "",
            "filename": "large_video.bin",
            "total_bytes": len(full_payload),
            "sha256_expected": expected_sha,
            "conflict_mode": "fail",
        },
    )
    assert init_res.status_code == 200, init_res.text
    uid = init_res.json()["upload_id"]
    assert init_res.json()["received_bytes"] == 0

    # 2. Upload chunk 1
    p1 = remote.patch(
        f"/api/uploads/{uid}",
        headers={**headers, "X-Chunk-Offset": "0"},
        content=chunk1,
    )
    assert p1.status_code == 200
    assert p1.json()["received_bytes"] == len(chunk1)

    # 3. Simulate hotspot drop -> client queries GET /api/uploads/{uid} to resume
    st = remote.get(f"/api/uploads/{uid}", headers=headers)
    assert st.status_code == 200
    offset = st.json()["received_bytes"]
    assert offset == len(chunk1)

    # Mismatched offset returns 409
    bad = remote.patch(
        f"/api/uploads/{uid}",
        headers={**headers, "X-Chunk-Offset": "0"},
        content=chunk2,
    )
    assert bad.status_code == 409

    # 4. Resume chunks 2 and 3
    p2 = remote.patch(
        f"/api/uploads/{uid}",
        headers={**headers, "X-Chunk-Offset": str(offset)},
        content=chunk2,
    )
    assert p2.status_code == 200
    offset2 = p2.json()["received_bytes"]

    p3 = remote.patch(
        f"/api/uploads/{uid}",
        headers={**headers, "X-Chunk-Offset": str(offset2)},
        content=chunk3,
    )
    assert p3.status_code == 200
    assert p3.json()["received_bytes"] == len(full_payload)

    # 5. Complete -> atomic os.replace & byte-identical verification
    comp = remote.post(f"/api/uploads/{uid}/complete", headers=headers)
    assert comp.status_code == 200, comp.text
    final_file = drv_root / "large_video.bin"
    assert final_file.exists()
    assert final_file.read_bytes() == full_payload


def test_resumable_upload_cancel_and_storage_health(isolated_env):
    remote = isolated_env["remote_client"]
    headers = isolated_env["headers"]
    drv_root: Path = isolated_env["drv_root"]
    drv = isolated_env["drive"]

    init_res = remote.post(
        "/api/uploads/init",
        headers=headers,
        json={"drive": drv, "rel_dir": "", "filename": "abort.bin", "total_bytes": 500},
    )
    uid = init_res.json()["upload_id"]
    part_path = drv_root / ".nodecloud_uploads" / f"{uid}.part"
    assert part_path.exists()

    del_res = remote.delete(f"/api/uploads/{uid}", headers=headers)
    assert del_res.status_code == 200
    assert not part_path.exists()

    # Storage health endpoint returns drives + backup_status
    h_res = remote.get("/api/storage/health", headers=headers)
    assert h_res.status_code == 200, h_res.text
    h_json = h_res.json()
    assert "drives" in h_json and len(h_json["drives"]) >= 1
    d0 = h_json["drives"][0]
    assert d0["drive"] == drv
    assert d0["capacity_status"] in {"ok", "warning", "critical"}
    assert "smart_supported" in d0
    assert "backup_status" in h_json
    assert "trash_item_count" in h_json["backup_status"]


def test_insufficient_disk_space_returns_507_and_cleans_staging(isolated_env, monkeypatch):
    import backend.services.uploads as up_mod

    drv = isolated_env["drive"]
    root = isolated_env["drv_root"]
    client = isolated_env["remote_client"]
    headers = isolated_env["headers"]

    class _LowDisk:
        total = 1000
        used = 900
        free = 100

    monkeypatch.setattr(up_mod.shutil, "disk_usage", lambda _: _LowDisk())
    monkeypatch.setattr(up_mod, "UPLOAD_MIN_FREE_BYTES", 500)

    init_res = client.post(
        "/api/uploads/init",
        json={"drive": drv, "rel_dir": "", "filename": "big.bin", "total_bytes": 600},
        headers=headers,
    )
    assert init_res.status_code == 507
    assert init_res.json()["error"] == "insufficient_storage"
    assert not (root / ".nodecloud_uploads").exists()

    up_res = client.post(
        "/api/upload",
        data={"drive": drv, "path": "", "total_bytes": "600"},
        files={"files": ("big.bin", b"A" * 600, "application/octet-stream")},
        headers=headers,
    )
    assert up_res.status_code == 507
    assert up_res.json()["error"] == "insufficient_storage"
    assert not (root / "big.bin").exists()


def test_single_and_chunked_checksum_integrity(isolated_env):
    import hashlib

    drv = isolated_env["drive"]
    root = isolated_env["drv_root"]
    client = isolated_env["remote_client"]
    headers = isolated_env["headers"]

    payload = b"NodeCloudIntegrityCheckPayload" * 100
    good_sha = hashlib.sha256(payload).hexdigest()
    bad_sha = "0" * 64

    # Single upload mismatch -> 422 and no committed file
    bad_single = client.post(
        "/api/upload",
        data={"drive": drv, "path": ""},
        headers={**headers, "X-File-SHA256": bad_sha},
        files={"files": ("bad.bin", payload, "application/octet-stream")},
    )
    assert bad_single.status_code == 422
    assert bad_single.json()["error"] == "hash_mismatch"
    assert not (root / "bad.bin").exists()

    # Single upload valid -> 200 with verified: true
    good_single = client.post(
        "/api/upload",
        data={"drive": drv, "path": ""},
        headers={**headers, "X-File-SHA256": good_sha},
        files={"files": ("good.bin", payload, "application/octet-stream")},
    )
    assert good_single.status_code == 200
    assert good_single.json()["files"][0]["verified"] is True
    assert good_single.json()["files"][0]["sha256"] == good_sha

    # Chunked upload mismatch on complete -> 422 and .part removed
    init_r = client.post(
        "/api/uploads/init",
        json={"drive": drv, "rel_dir": "", "filename": "chunk_bad.bin", "total_bytes": len(payload), "source_mtime_ms": 123456789},
        headers=headers,
    )
    assert init_r.status_code == 200
    uid = init_r.json()["upload_id"]
    assert init_r.json()["source_mtime_ms"] == 123456789

    p_r = client.patch(f"/api/uploads/{uid}", content=payload, headers={**headers, "X-Chunk-Offset": "0"})
    assert p_r.status_code == 200

    c_r = client.post(f"/api/uploads/{uid}/complete", json={"sha256_expected": bad_sha}, headers=headers)
    assert c_r.status_code == 422
    assert c_r.json()["error"] == "hash_mismatch"
    assert not (root / ".nodecloud_uploads" / f"{uid}.part").exists()
    assert not (root / "chunk_bad.bin").exists()


def test_inflight_volume_reservation_blocks_second_init(isolated_env, monkeypatch):
    import backend.services.uploads as up_mod

    drv = isolated_env["drive"]
    client = isolated_env["remote_client"]
    headers = isolated_env["headers"]

    class _ExactDisk:
        total = 5000
        used = 3000
        free = 2000

    monkeypatch.setattr(up_mod.shutil, "disk_usage", lambda _: _ExactDisk())
    monkeypatch.setattr(up_mod, "UPLOAD_MIN_FREE_BYTES", 100)

    r1 = client.post(
        "/api/uploads/init",
        json={"drive": drv, "rel_dir": "", "filename": "first.bin", "total_bytes": 1200},
        headers=headers,
    )
    assert r1.status_code == 200

    # Remaining effective free is 2000 - 1200 = 800; second upload needs 800 + 100 buffer -> 507
    r2 = client.post(
        "/api/uploads/init",
        json={"drive": drv, "rel_dir": "", "filename": "second.bin", "total_bytes": 800},
        headers=headers,
    )
    assert r2.status_code == 507
    assert r2.json()["error"] == "insufficient_storage"
