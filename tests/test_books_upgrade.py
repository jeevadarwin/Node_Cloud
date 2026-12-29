import fitz
from pathlib import Path

import backend.core.database as db_mod


def _make_large_txt(path: Path) -> None:
    para = "Node Cloud offline reader test paragraph with enough characters to test chapter splitting cleanly.\n\n"
    # ~100 chars per para -> 200 paras = ~20,000 chars -> splits into 2 chapters (~15k chunk size)
    path.write_text(para * 200, encoding="utf-8")


def _make_pdf_with_toc(path: Path) -> None:
    doc = fitz.open()
    p1 = doc.new_page()
    p1.insert_text((72, 72), "Page One Title")
    p2 = doc.new_page()
    p2.insert_text((72, 72), "Page Two Content")
    doc.set_toc([[1, "Introduction", 1], [1, "Chapter Two", 2]])
    doc.save(str(path))
    doc.close()


def test_book_trash_restore_preserves_reading_state(isolated_env):
    client = isolated_env["remote_client"]
    headers = isolated_env["headers"]
    drv_root: Path = isolated_env["drv_root"]
    drive = isolated_env["drive"]

    books_dir = drv_root / "Books"
    books_dir.mkdir(parents=True, exist_ok=True)
    txt_file = books_dir / "restore_test.txt"
    _make_large_txt(txt_file)

    imp = client.post(
        "/api/books/import",
        json={"drive": drive, "path": "Books/restore_test.txt"},
        headers=headers,
    )
    assert imp.status_code == 200, imp.text
    book_id = imp.json()["book"]["id"]
    orig_uid = imp.json()["book"]["book_uid"]
    orig_hash = imp.json()["book"]["file_hash"]

    # Save progress, bookmark, and annotation
    prog = client.post(
        f"/api/books/{book_id}/progress",
        json={"current_page": 2, "current_chapter": 1, "progress_pct": 55.0},
        headers=headers,
    )
    assert prog.status_code == 200

    bm = client.post(
        f"/api/books/{book_id}/bookmarks",
        json={"page_number": 2, "chapter_index": 1, "label": "Midpoint"},
        headers=headers,
    )
    assert bm.status_code == 200

    ann = client.post(
        f"/api/books/{book_id}/annotations",
        json={"page_number": 2, "chapter_index": 1, "selected_text": "Node Cloud", "note": "Key phrase", "color": "blue"},
        headers=headers,
    )
    assert ann.status_code == 200

    # Delete to Recycle Bin
    del_res = client.delete(f"/api/books/{book_id}", headers=headers)
    assert del_res.status_code == 200, del_res.text
    trash_id = del_res.json()["trash_id"]
    assert not txt_file.exists()

    # Restore from Recycle Bin
    res_restore = client.post(f"/api/trash/{trash_id}/restore", headers=headers)
    assert res_restore.status_code == 200, res_restore.text
    assert txt_file.exists()

    # Fetch books and verify book_uid, file_hash, state, bookmarks, annotations preserved
    listed = client.get("/api/books", headers=headers).json()["items"]
    assert len(listed) == 1
    restored = listed[0]
    assert restored["book_uid"] == orig_uid
    assert restored["file_hash"] == orig_hash

    new_id = restored["id"]
    st = client.get(f"/api/books/{new_id}/state", headers=headers).json()["state"]
    assert st["current_chapter"] == 1
    assert st["progress_pct"] == 55.0

    bms = client.get(f"/api/books/{new_id}/bookmarks", headers=headers).json()["bookmarks"]
    assert len(bms) == 1 and bms[0]["label"] == "Midpoint"

    anns = client.get(f"/api/books/{new_id}/annotations", headers=headers).json()["annotations"]
    assert len(anns) == 1 and anns[0]["note"] == "Key phrase"


def test_missing_book_detection_and_relink(isolated_env):
    client = isolated_env["remote_client"]
    headers = isolated_env["headers"]
    drv_root: Path = isolated_env["drv_root"]
    drive = isolated_env["drive"]

    books_dir = drv_root / "Books"
    books_dir.mkdir(parents=True, exist_ok=True)
    orig_file = books_dir / "original_name.txt"
    _make_large_txt(orig_file)

    imp = client.post(
        "/api/books/import",
        json={"drive": drive, "path": "Books/original_name.txt"},
        headers=headers,
    )
    assert imp.status_code == 200
    book_id = imp.json()["book"]["id"]

    # Move file externally
    moved_dir = books_dir / "Moved"
    moved_dir.mkdir(parents=True, exist_ok=True)
    moved_file = moved_dir / "renamed_copy.txt"
    orig_file.rename(moved_file)

    # include_offline=true should report file_missing
    res_list = client.get("/api/books?include_offline=true", headers=headers)
    assert res_list.status_code == 200
    item = res_list.json()["items"][0]
    assert item["available"] is False
    assert item["unavailable_reason"] == "file_missing"

    # Reading content returns structured 404 book_file_missing
    res_content = client.get(f"/api/books/{book_id}/content", headers=headers)
    assert res_content.status_code == 404
    assert res_content.json()["error"] == "book_file_missing"

    # Relink candidates finds moved_file with exact_hash_match
    res_cand = client.get(f"/api/books/{book_id}/relink-candidates", headers=headers)
    assert res_cand.status_code == 200
    cands = res_cand.json()["candidates"]
    assert any(c["rel_path"] == "Books/Moved/renamed_copy.txt" and c["exact_hash_match"] is True for c in cands)

    # Relink to new path
    res_relink = client.post(
        f"/api/books/{book_id}/relink",
        json={"drive": drive, "rel_path": "Books/Moved/renamed_copy.txt"},
        headers=headers,
    )
    assert res_relink.status_code == 200, res_relink.text
    assert res_relink.json()["book"]["file_path"] == "Books/Moved/renamed_copy.txt"

    # Content now loads cleanly
    res_ok = client.get(f"/api/books/{book_id}/content?chapter=0", headers=headers)
    assert res_ok.status_code == 200


def test_incremental_chapters_and_pdf_toc_pages_thumbs(isolated_env):
    client = isolated_env["remote_client"]
    headers = isolated_env["headers"]
    drv_root: Path = isolated_env["drv_root"]
    drive = isolated_env["drive"]

    books_dir = drv_root / "Books"
    books_dir.mkdir(parents=True, exist_ok=True)

    # 1. TXT incremental chapters
    txt_file = books_dir / "long_story.txt"
    _make_large_txt(txt_file)
    imp_txt = client.post(
        "/api/books/import",
        json={"drive": drive, "path": "Books/long_story.txt"},
        headers=headers,
    )
    assert imp_txt.status_code == 200
    txt_id = imp_txt.json()["book"]["id"]

    ch_list = client.get(f"/api/books/{txt_id}/chapters", headers=headers)
    assert ch_list.status_code == 200
    chapters = ch_list.json()["chapters"]
    assert len(chapters) >= 2

    ch0 = client.get(f"/api/books/{txt_id}/chapters/0", headers=headers)
    ch1 = client.get(f"/api/books/{txt_id}/chapters/1", headers=headers)
    assert ch0.status_code == 200 and ch1.status_code == 200
    assert len(ch0.json()["content"]) > 100
    assert len(ch1.json()["content"]) > 100

    ch1_compat = client.get(f"/api/books/{txt_id}/content?chapter=1", headers=headers)
    assert ch1_compat.status_code == 200
    assert ch1_compat.json()["content"] == ch1.json()["content"]

    # 2. Multi-page PDF with TOC, pages, and thumbnails
    pdf_file = books_dir / "guide.pdf"
    _make_pdf_with_toc(pdf_file)
    imp_pdf = client.post(
        "/api/books/import",
        json={"drive": drive, "path": "Books/guide.pdf"},
        headers=headers,
    )
    assert imp_pdf.status_code == 200
    pdf_id = imp_pdf.json()["book"]["id"]

    toc_res = client.get(f"/api/books/{pdf_id}/toc", headers=headers)
    assert toc_res.status_code == 200
    toc_items = toc_res.json()["toc"]
    assert len(toc_items) == 2
    assert toc_items[0]["title"] == "Introduction" and toc_items[0]["page"] == 0

    page_res = client.get(f"/api/books/{pdf_id}/page/0?scale=1.2", headers=headers)
    assert page_res.status_code == 200
    assert page_res.headers["content-type"].startswith("image/png")
    assert len(page_res.content) > 100

    thumb_res = client.get(f"/api/books/{pdf_id}/page/0/thumb", headers=headers)
    assert thumb_res.status_code == 200
    assert thumb_res.headers["content-type"].startswith("image/webp")
    assert len(thumb_res.content) > 50


def test_study_tools_cross_device_state_and_analytics_survive_reindex(isolated_env):
    client = isolated_env["remote_client"]
    headers = isolated_env["headers"]
    drv_root: Path = isolated_env["drv_root"]
    drive = isolated_env["drive"]

    books_dir = drv_root / "Books"
    books_dir.mkdir(parents=True, exist_ok=True)
    txt_file = books_dir / "study_book.txt"
    _make_large_txt(txt_file)

    imp = client.post(
        "/api/books/import",
        json={"drive": drive, "path": "Books/study_book.txt"},
        headers=headers,
    )
    assert imp.status_code == 200
    book_id = imp.json()["book"]["id"]

    # Record progress + reading session + bookmark + annotation
    client.post(
        f"/api/books/{book_id}/progress",
        json={"current_page": 2, "current_chapter": 1, "progress_pct": 100.0, "completed": True},
        headers=headers,
    )
    sess = client.post(
        f"/api/books/{book_id}/reading-session",
        json={"duration_sec": 120, "pages_delta": 5},
        headers=headers,
    )
    assert sess.status_code == 200

    client.post(
        f"/api/books/{book_id}/bookmarks",
        json={"page_number": 1, "chapter_index": 0, "label": "Start"},
        headers=headers,
    )
    client.post(
        f"/api/books/{book_id}/annotations",
        json={"page_number": 1, "chapter_index": 0, "selected_text": "reader test", "note": "Important", "color": "green"},
        headers=headers,
    )

    st = client.get(f"/api/books/{book_id}/state", headers=headers).json()["state"]
    assert st["last_device_name"] == "PytestPhone"
    assert st["total_read_seconds"] == 120
    assert bool(st["completed"]) is True

    analytics = client.get("/api/books/analytics", headers=headers).json()
    assert analytics["total_read_seconds"] >= 120
    assert analytics["books_completed"] >= 1
    assert analytics["active_days_30d"] >= 1

    # Simulate DB row removal + re-index at a new path with identical content
    copy_file = books_dir / "study_book_reindexed.txt"
    copy_file.write_bytes(txt_file.read_bytes())
    with db_mod._db_lock:
        conn = db_mod.get_db()
        conn.execute("DELETE FROM books WHERE id = ?", (book_id,))
        conn.commit()
        conn.close()

    imp2 = client.post(
        "/api/books/import",
        json={"drive": drive, "path": "Books/study_book_reindexed.txt"},
        headers=headers,
    )
    assert imp2.status_code == 200
    new_id = imp2.json()["book"]["id"]

    st2 = client.get(f"/api/books/{new_id}/state", headers=headers).json()["state"]
    assert st2["total_read_seconds"] == 120
    assert bool(st2["completed"]) is True

    bms2 = client.get(f"/api/books/{new_id}/bookmarks", headers=headers).json()["bookmarks"]
    assert len(bms2) == 1 and bms2[0]["label"] == "Start"

    anns2 = client.get(f"/api/books/{new_id}/annotations", headers=headers).json()["annotations"]
    assert len(anns2) == 1 and anns2[0]["note"] == "Important"
