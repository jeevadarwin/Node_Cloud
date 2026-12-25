import importlib.util
import os
import shutil
import uuid
from pathlib import Path
from typing import List

from fastapi import APIRouter, File, Form, HTTPException, Query, UploadFile
from fastapi.responses import FileResponse, Response
from pydantic import BaseModel

from backend.core.auth import resolve_doc_path
from backend.core.config import BOOK_COVER_DIR, CHUNK_SIZE
from books import _extract_document_chapters

router = APIRouter()

DOC_VAULT_EXTS = {
    ".pdf", ".md", ".txt", ".py", ".docx", ".doc", ".pptx", ".ppt",
    ".epub", ".json", ".csv", ".log", ".yaml", ".yml",
}
DOC_TEXT_EXTS = {".md", ".txt", ".py", ".json", ".csv", ".log", ".yaml", ".yml"}


class DocMkdirRequest(BaseModel):
    drive: str
    path: str = ""
    name: str


class DocCreateRequest(BaseModel):
    drive: str
    path: str = ""
    filename: str
    content: str = ""


class DocSaveRequest(BaseModel):
    drive: str
    path: str
    content: str


class DocRenameRequest(BaseModel):
    drive: str
    path: str
    new_name: str


class DocMoveRequest(BaseModel):
    drive: str
    src_path: str
    dst_folder: str = ""


@router.get("/api/docs/tree")
async def docs_tree(drive: str = Query(...)):
    docs_root, _ = resolve_doc_path(drive, "")
    items = []
    for dp, dns, fns in os.walk(docs_root, followlinks=False):
        dns[:] = sorted([d for d in dns if not d.startswith(".")], key=str.lower)
        cur = Path(dp)
        for d in dns:
            dpath = cur / d
            rel = dpath.relative_to(docs_root).as_posix()
            items.append({
                "name": d,
                "path": rel,
                "parent": cur.relative_to(docs_root).as_posix() if cur != docs_root else "",
                "is_dir": True,
                "ext": "",
                "size_bytes": 0,
            })
        for fn in sorted(fns, key=str.lower):
            if fn.startswith("."):
                continue
            fpath = cur / fn
            ext = fpath.suffix.lower()
            if ext not in DOC_VAULT_EXTS:
                continue
            rel = fpath.relative_to(docs_root).as_posix()
            try:
                sz = fpath.stat().st_size
            except OSError:
                sz = 0
            items.append({
                "name": fn,
                "path": rel,
                "parent": cur.relative_to(docs_root).as_posix() if cur != docs_root else "",
                "is_dir": False,
                "ext": ext.lstrip("."),
                "size_bytes": sz,
            })
    return {"drive": drive, "root": str(docs_root), "items": items}


@router.post("/api/docs/mkdir")
async def docs_mkdir(payload: DocMkdirRequest):
    _, parent = resolve_doc_path(payload.drive, payload.path)
    safe_name = Path(payload.name.strip()).name
    if not safe_name or safe_name in {".", ".."}:
        raise HTTPException(status_code=400, detail="Invalid folder name")
    target = parent / safe_name
    target.mkdir(parents=True, exist_ok=True)
    return {"status": "ok", "name": safe_name}


@router.post("/api/docs/create")
async def docs_create(payload: DocCreateRequest):
    docs_root, parent = resolve_doc_path(payload.drive, payload.path)
    safe_name = Path(payload.filename.strip()).name
    if not safe_name or safe_name in {".", ".."}:
        raise HTTPException(status_code=400, detail="Invalid filename")
    if "." not in safe_name:
        safe_name += ".md"
    target = parent / safe_name
    target.write_text(payload.content or "", encoding="utf-8")
    return {"status": "ok", "path": target.relative_to(docs_root).as_posix(), "name": safe_name}


@router.post("/api/docs/upload")
async def docs_upload(
    drive: str = Form(...),
    path: str = Form(""),
    files: List[UploadFile] = File(...),
):
    docs_root, dest_dir = resolve_doc_path(drive, path)
    dest_dir.mkdir(parents=True, exist_ok=True)
    uploaded = []
    for upload in files:
        if not upload.filename:
            continue
        safe_name = Path(upload.filename).name
        if not safe_name or safe_name in {".", ".."}:
            await upload.close()
            continue
        dest = dest_dir / safe_name
        try:
            with open(dest, "wb") as out:
                while True:
                    chunk = await upload.read(CHUNK_SIZE)
                    if not chunk:
                        break
                    out.write(chunk)
        finally:
            await upload.close()
        uploaded.append(dest.relative_to(docs_root).as_posix())
    return {"status": "ok", "uploaded": uploaded}


@router.get("/api/docs/content")
async def docs_content(drive: str = Query(...), path: str = Query(...)):
    _, target = resolve_doc_path(drive, path)
    if not target.exists() or not target.is_file():
        raise HTTPException(status_code=404, detail="Document not found")
    ext = target.suffix.lower()
    fmt = ext.lstrip(".")
    if ext in DOC_TEXT_EXTS:
        text = target.read_text(encoding="utf-8", errors="replace")
        return {"kind": "text", "ext": fmt, "name": target.name, "content": text, "editable": True}
    if ext == ".pdf":
        page_count = 0
        if importlib.util.find_spec("fitz") is not None:
            try:
                import fitz
                doc = fitz.open(str(target))
                page_count = len(doc)
                doc.close()
            except Exception:
                pass
        return {"kind": "pdf", "ext": "pdf", "name": target.name, "page_count": page_count, "editable": False}
    tmp_cov = BOOK_COVER_DIR / f"doc_tmp_{uuid.uuid4().hex[:6]}.webp"
    try:
        t, a, chapters, _ = _extract_document_chapters(fmt, target, target.stem, tmp_cov)
    finally:
        tmp_cov.unlink(missing_ok=True)
    formatted = "\n\n".join(
        f"## {ch_t}\n{ch_b}" if ch_t and ch_b else (ch_b or ch_t)
        for ch_t, ch_b in chapters
    )
    return {
        "kind": "extracted",
        "ext": fmt,
        "name": target.name,
        "title": t,
        "author": a,
        "content": formatted,
        "editable": False,
    }


@router.get("/api/docs/pdf_page")
async def docs_pdf_page(drive: str = Query(...), path: str = Query(...), page: int = Query(0, ge=0)):
    _, target = resolve_doc_path(drive, path)
    if not target.exists() or target.suffix.lower() != ".pdf":
        raise HTTPException(status_code=404, detail="PDF not found")
    if importlib.util.find_spec("fitz") is None:
        raise HTTPException(status_code=501, detail="PyMuPDF (fitz) not installed")
    import fitz
    doc = fitz.open(str(target))
    try:
        if page >= len(doc):
            raise HTTPException(status_code=404, detail="Page out of range")
        pix = doc[page].get_pixmap(matrix=fitz.Matrix(1.6, 1.6))
        png_bytes = pix.tobytes("png")
    finally:
        doc.close()
    return Response(content=png_bytes, media_type="image/png", headers={"Cache-Control": "public, max-age=3600"})


@router.get("/api/docs/raw")
async def docs_raw(drive: str = Query(...), path: str = Query(...)):
    _, target = resolve_doc_path(drive, path)
    if not target.exists() or not target.is_file():
        raise HTTPException(status_code=404, detail="File not found")
    media_type = "application/pdf" if target.suffix.lower() == ".pdf" else "application/octet-stream"
    return FileResponse(
        path=target,
        media_type=media_type,
        headers={"Content-Disposition": f'inline; filename="{target.name}"'},
    )


@router.post("/api/docs/save")
async def docs_save(payload: DocSaveRequest):
    _, target = resolve_doc_path(payload.drive, payload.path)
    if target.suffix.lower() not in DOC_TEXT_EXTS:
        raise HTTPException(status_code=400, detail="Only text/markdown/code files can be edited")
    target.write_text(payload.content, encoding="utf-8")
    return {"status": "saved"}


@router.post("/api/docs/rename")
async def docs_rename(payload: DocRenameRequest):
    docs_root, target = resolve_doc_path(payload.drive, payload.path)
    if target == docs_root or not target.exists():
        raise HTTPException(status_code=404, detail="Item not found")
    safe_name = Path(payload.new_name.strip()).name
    if not safe_name or safe_name in {".", ".."}:
        raise HTTPException(status_code=400, detail="Invalid name")
    dst = target.parent / safe_name
    target.rename(dst)
    return {"status": "renamed", "path": dst.relative_to(docs_root).as_posix()}


@router.post("/api/docs/move")
async def docs_move(payload: DocMoveRequest):
    docs_root, src = resolve_doc_path(payload.drive, payload.src_path)
    _, dst_dir = resolve_doc_path(payload.drive, payload.dst_folder)
    if src == docs_root or not src.exists():
        raise HTTPException(status_code=404, detail="Source not found")
    dst_dir.mkdir(parents=True, exist_ok=True)
    dst = dst_dir / src.name
    shutil.move(str(src), str(dst))
    return {"status": "moved", "path": dst.relative_to(docs_root).as_posix()}


@router.delete("/api/docs/item")
async def docs_delete(drive: str = Query(...), path: str = Query(...)):
    docs_root, target = resolve_doc_path(drive, path)
    if target == docs_root or not target.exists():
        raise HTTPException(status_code=404, detail="Item not found")
    if target.is_dir():
        shutil.rmtree(target)
    else:
        target.unlink()
    return {"status": "deleted"}
