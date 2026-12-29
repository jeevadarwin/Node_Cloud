import zipfile
from pathlib import Path

import backend.core.auth as auth_mod
import backend.core.config as cfg_mod
import backend.core.database as db_mod
import backend.services.search_index as search_mod


def _make_docx(path: Path, text: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    doc_xml = (
        '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
        '<w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">'
        f"<w:body><w:p><w:r><w:t>{text}</w:t></w:r></w:p></w:body>"
        "</w:document>"
    )
    with zipfile.ZipFile(path, "w") as zf:
        zf.writestr("word/document.xml", doc_xml)


def test_deep_folder_discovery_and_incremental_mkdir_rename(isolated_env):
    drv = isolated_env["drive"]
    root = isolated_env["drv_root"]
    client = isolated_env["remote_client"]
    headers = isolated_env["headers"]

    deep_dir = root / "Level1" / "Level2" / "Level3" / "Level4" / "HiddenTreasure"
    deep_dir.mkdir(parents=True, exist_ok=True)
    search_mod.rebuild_search_index(scan_files=True)

    res = client.get("/api/search", params={"q": "HiddenTreasure"}, headers=headers).json()
    assert len(res["folders"]) == 1
    assert res["folders"][0]["rel_path"] == "Level1/Level2/Level3/Level4/HiddenTreasure"

    # Create folder via API -> immediately searchable without full scan
    mk = client.post("/api/mkdir", json={"drive": drv, "path": "Level1/Level2", "name": "InstantFolder"}, headers=headers)
    assert mk.status_code == 200
    res2 = client.get("/api/search", params={"q": "InstantFolder"}, headers=headers).json()
    assert len(res2["folders"]) == 1

    # Rename folder via API -> new name searchable, old name gone
    ren = client.post(
        "/api/rename",
        json={"drive": drv, "path": "Level1/Level2/InstantFolder", "new_name": "RenamedFolder"},
        headers=headers,
    )
    assert ren.status_code == 200
    assert len(client.get("/api/search", params={"q": "RenamedFolder"}, headers=headers).json()["folders"]) == 1
    assert len(client.get("/api/search", params={"q": "InstantFolder"}, headers=headers).json()["folders"]) == 0


def test_fts5_relevance_ranking_and_punctuation_safety(isolated_env):
    drv = isolated_env["drive"]
    root = isolated_env["drv_root"]
    client = isolated_env["remote_client"]
    headers = isolated_env["headers"]

    with db_mod.get_db() as conn:
        for idx, title in enumerate(
            [
                "Alpha Beta Song",
                "Alpha Extended Mix",
                "Alpha",
                "my-song (2025)",
            ],
            start=1,
        ):
            rp = f"Music/track_{idx}.mp3"
            fp = root / rp
            fp.parent.mkdir(parents=True, exist_ok=True)
            fp.write_bytes(b"ID3" + b"0" * 2048)
            conn.execute(
                """
                INSERT INTO tracks (drive, rel_path, filename, title, artist, album, duration, file_size, added_at)
                VALUES (?, ?, ?, ?, 'Artist', 'Album', 180, 2051, '2026-01-01 10:00:00')
                """,
                (drv, rp, fp.name, title),
            )
        conn.commit()
    search_mod.rebuild_search_index(scan_files=False)

    res = client.get("/api/search", params={"q": "Alpha"}, headers=headers).json()
    titles = [t["title"] for t in res["tracks"]]
    assert titles[0] == "Alpha"
    assert "Alpha Extended Mix" in titles

    # Punctuation must not raise SQLite OperationalError
    p_res = client.get("/api/search", params={"q": "my-song (2025).mp3"}, headers=headers)
    assert p_res.status_code == 200
    assert len(p_res.json()["tracks"]) >= 1


def test_search_pagination_45_items(isolated_env):
    drv = isolated_env["drive"]
    root = isolated_env["drv_root"]
    client = isolated_env["remote_client"]
    headers = isolated_env["headers"]

    with db_mod.get_db() as conn:
        for i in range(45):
            rp = f"Media/Clip_{i:02d}.mp4"
            fp = root / rp
            fp.parent.mkdir(parents=True, exist_ok=True)
            fp.write_bytes(b"MP4" + b"0" * 1024)
            conn.execute(
                """
                INSERT INTO videos (drive, rel_path, title, file_path, folder_category, size_bytes, added_at)
                VALUES (?, ?, ?, ?, 'Media', 1027, '2026-05-01 10:00:00')
                """,
                (drv, rp, f"Clip {i:02d}", str(fp)),
            )
        conn.commit()
    search_mod.rebuild_search_index(scan_files=False)

    p1 = client.get("/api/search", params={"q": "Clip", "category": "videos", "limit": 15, "page": 1}, headers=headers).json()
    p2 = client.get("/api/search", params={"q": "Clip", "category": "videos", "limit": 15, "page": 2}, headers=headers).json()
    p3 = client.get("/api/search", params={"q": "Clip", "category": "videos", "limit": 15, "page": 3}, headers=headers).json()

    assert p1["totals"]["videos"] == 45
    assert p1["has_more"]["videos"] is True
    assert p2["has_more"]["videos"] is True
    assert p3["has_more"]["videos"] is False
    ids1 = {v["id"] for v in p1["videos"]}
    ids2 = {v["id"] for v in p2["videos"]}
    ids3 = {v["id"] for v in p3["videos"]}
    assert len(ids1) == 15 and len(ids2) == 15 and len(ids3) == 15
    assert ids1.isdisjoint(ids2) and ids2.isdisjoint(ids3) and ids1.isdisjoint(ids3)


def test_fuzzy_typo_handling(isolated_env):
    drv = isolated_env["drive"]
    root = isolated_env["drv_root"]
    client = isolated_env["remote_client"]
    headers = isolated_env["headers"]

    fp = root / "Media" / "Interstellar.mkv"
    fp.parent.mkdir(parents=True, exist_ok=True)
    fp.write_bytes(b"MKV" + b"0" * 2048)
    with db_mod.get_db() as conn:
        conn.execute(
            """
            INSERT INTO videos (drive, rel_path, title, file_path, folder_category, size_bytes, added_at)
            VALUES (?, 'Media/Interstellar.mkv', 'Interstellar', ?, 'Media', 2051, '2026-01-01 10:00:00')
            """,
            (drv, str(fp)),
        )
        conn.commit()
    search_mod.rebuild_search_index(scan_files=False)

    res_on = client.get("/api/search", params={"q": "interstelar", "fuzzy": "true"}, headers=headers).json()
    assert len(res_on["videos"]) == 1
    assert res_on["videos"][0]["fuzzy_match"] is True

    res_off = client.get("/api/search", params={"q": "interstelar", "fuzzy": "false"}, headers=headers).json()
    assert len(res_off["videos"]) == 0


def test_advanced_query_expressions_and_offline_exclusion(isolated_env):
    drv = isolated_env["drive"]
    root = isolated_env["drv_root"]
    client = isolated_env["remote_client"]
    headers = isolated_env["headers"]

    fp1 = root / "Media" / "Big2025.mp4"
    fp2 = root / "Media" / "Tiny2024.mp4"
    fp1.parent.mkdir(parents=True, exist_ok=True)
    fp1.write_bytes(b"0" * 4096)
    fp2.write_bytes(b"0" * 200)

    with db_mod.get_db() as conn:
        conn.execute(
            """
            INSERT INTO videos (drive, rel_path, title, file_path, folder_category, size_bytes, added_at)
            VALUES (?, 'Media/Big2025.mp4', 'Big2025', ?, 'Media', 4096, '2025-07-15 10:00:00')
            """,
            (drv, str(fp1)),
        )
        conn.execute(
            """
            INSERT INTO videos (drive, rel_path, title, file_path, folder_category, size_bytes, added_at)
            VALUES (?, 'Media/Tiny2024.mp4', 'Tiny2024', ?, 'Media', 200, '2024-07-15 10:00:00')
            """,
            (drv, str(fp2)),
        )
        conn.commit()
    search_mod.rebuild_search_index(scan_files=False)

    res = client.get("/api/search", params={"q": f"type:video year:2025 size:>1kb drive:{drv}"}, headers=headers).json()
    assert len(res["videos"]) == 1
    assert res["videos"][0]["title"] == "Big2025"

    # Offline drive returns zero results
    orig_root = cfg_mod.DRIVES[drv]
    offline_path = str(isolated_env["tmp_path"] / "OfflineSearchDrive")
    cfg_mod.DRIVES[drv] = offline_path
    auth_mod.DRIVES[drv] = offline_path
    try:
        off_res = client.get("/api/search", params={"q": "Big2025"}, headers=headers).json()
        assert off_res["total"] == 0
    finally:
        cfg_mod.DRIVES[drv] = orig_root
        auth_mod.DRIVES[drv] = orig_root


def test_document_content_search_txt_md_docx(isolated_env):
    root = isolated_env["drv_root"]
    client = isolated_env["remote_client"]
    headers = isolated_env["headers"]

    docs_dir = root / "Docs"
    docs_dir.mkdir(parents=True, exist_ok=True)
    (docs_dir / "notes.txt").write_text("Project quantum_nebula launch checklist", encoding="utf-8")
    (docs_dir / "readme.md").write_text("# Guide\nConfigure quantum_nebula endpoint", encoding="utf-8")
    _make_docx(docs_dir / "spec.docx", "Architecture for quantum_nebula protocol")

    search_mod.rebuild_search_index(scan_files=True)

    res = client.get("/api/search", params={"q": "quantum_nebula"}, headers=headers).json()
    assert len(res["documents"]) == 3
    for d in res["documents"]:
        assert d.get("snippet")
        assert "quantum_nebula" in d["snippet"].lower()
