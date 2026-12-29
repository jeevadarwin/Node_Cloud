import hashlib
import importlib.util
import os
import shutil
import uuid
from datetime import datetime
from pathlib import Path
from typing import List, Optional

from fastapi import APIRouter, File, Form, HTTPException, Query, Request, UploadFile
from fastapi.responses import FileResponse, JSONResponse, Response
from pydantic import BaseModel

from backend.core.auth import resolve_doc_path, resolve_safe_path
from backend.core.config import CHUNK_SIZE
from backend.services.audit import record_audit
from backend.services.search_index import (
    remove_path_from_index,
    rename_path_in_index,
    upsert_document_index,
    upsert_folder_index,
)
from backend.services.trash import move_to_trash
from backend.services.uploads import save_upload_atomically

router = APIRouter()


def _atomic_write_text(target: Path, content: str) -> None:
    """Write text to a same-directory hidden temp file, fsync, and commit via os.replace."""
    target.parent.mkdir(parents=True, exist_ok=True)
    tmp_path = target.parent / f".nodecloud_doc_{uuid.uuid4().hex}.tmp"
    try:
        with open(tmp_path, "w", encoding="utf-8") as fh:
            fh.write(content)
            fh.flush()
            os.fsync(fh.fileno())
        os.replace(str(tmp_path), str(target))
    except OSError as exc:
        raise HTTPException(status_code=500, detail=f"Failed to write document: {exc}")
    finally:
        tmp_path.unlink(missing_ok=True)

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
    expected_revision: Optional[str] = None
    force: bool = False


class DocRestoreRevisionRequest(BaseModel):
    drive: str
    path: str
    revision_id: str


def _compute_revision(target: Path) -> str:
    h = hashlib.sha256()
    with open(target, "rb") as fh:
        while True:
            chunk = fh.read(65536)
            if not chunk:
                break
            h.update(chunk)
    return h.hexdigest()[:24]


def _revision_dir(drive_root: Path, doc_rel: str) -> Path:
    rel_hash = hashlib.sha256(doc_rel.replace("\\", "/").strip("/").encode("utf-8")).hexdigest()[:32]
    return (drive_root / ".nodecloud_revisions" / rel_hash).resolve()


def _snapshot_revision(drive_root: Path, target: Path) -> None:
    if not target.exists() or not target.is_file():
        return
    try:
        doc_rel = target.relative_to(drive_root).as_posix()
        rev_dir = _revision_dir(drive_root, doc_rel)
        rev_dir.mkdir(parents=True, exist_ok=True)
        ts = datetime.now().strftime("%Y%m%d_%H%M%S_%f")
        rev_file = rev_dir / f"{ts}.rev"
        _atomic_write_text(rev_file, target.read_text(encoding="utf-8", errors="replace"))
        revs = sorted(rev_dir.glob("*.rev"), key=lambda p: p.name, reverse=True)
        for old in revs[15:]:
            old.unlink(missing_ok=True)
    except Exception:
        pass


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
    drive_root, _ = resolve_safe_path(payload.drive, "")
    upsert_folder_index(payload.drive, target.relative_to(drive_root).as_posix())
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
    _atomic_write_text(target, payload.content or "")
    drive_root, _ = resolve_safe_path(payload.drive, "")
    upsert_document_index(payload.drive, drive_root, target)
    return {"status": "ok", "path": target.relative_to(docs_root).as_posix(), "name": safe_name}


@router.post("/api/docs/upload")
async def docs_upload(
    drive: str = Form(...),
    path: str = Form(""),
    files: List[UploadFile] = File(...),
):
    drive_root, _ = resolve_safe_path(drive, "")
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
        res = await save_upload_atomically(
            upload,
            dest_dir,
            drive_root,
            drive,
            safe_name=safe_name,
            conflict_mode="overwrite",
            overwrite=True,
        )
        uploaded.append(res["path"].relative_to(docs_root).as_posix())
    return {"status": "ok", "uploaded": uploaded}


@router.get("/api/docs/read")
@router.get("/api/docs/content")
async def docs_content(drive: str = Query(...), path: str = Query(...)):
    _, target = resolve_doc_path(drive, path)
    if not target.exists() or not target.is_file():
        raise HTTPException(status_code=404, detail="Document not found")
    ext = target.suffix.lower()
    fmt = ext.lstrip(".")
    if ext in DOC_TEXT_EXTS:
        text = target.read_text(encoding="utf-8", errors="replace")
        rev = _compute_revision(target)
        return {
            "kind": "text",
            "ext": fmt,
            "name": target.name,
            "path": path,
            "content": text,
            "revision": rev,
            "editable": True,
        }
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
    return {
        "kind": "binary",
        "ext": fmt,
        "name": target.name,
        "content": f"{target.name} ({fmt.upper()}) — binary document. Download or open directly to view.",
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
    drive_root, _ = resolve_safe_path(payload.drive, "")
    _, target = resolve_doc_path(payload.drive, payload.path)
    if target.suffix.lower() not in DOC_TEXT_EXTS:
        raise HTTPException(status_code=400, detail="Only text/markdown/code files can be edited")
    if target.exists() and target.is_file() and payload.expected_revision and not payload.force:
        cur_rev = _compute_revision(target)
        if cur_rev != payload.expected_revision:
            cur_content = target.read_text(encoding="utf-8", errors="replace")
            return JSONResponse(
                status_code=409,
                content={
                    "error": "revision_conflict",
                    "current_revision": cur_rev,
                    "current_content": cur_content,
                },
            )
    _snapshot_revision(drive_root, target)
    _atomic_write_text(target, payload.content)
    upsert_document_index(payload.drive, drive_root, target)
    return {"status": "saved", "revision": _compute_revision(target)}


@router.get("/api/docs/history")
async def docs_history(drive: str = Query(...), path: str = Query(...)):
    drive_root, _ = resolve_safe_path(drive, "")
    _, target = resolve_doc_path(drive, path)
    doc_rel = target.relative_to(drive_root).as_posix()
    rev_dir = _revision_dir(drive_root, doc_rel)
    if not rev_dir.exists():
        return {"revisions": []}
    items = []
    for f in sorted(rev_dir.glob("*.rev"), key=lambda p: p.name, reverse=True)[:15]:
        try:
            st = f.stat()
            items.append({
                "revision_id": f.stem,
                "filename": f.name,
                "size_bytes": st.st_size,
                "created_at": datetime.fromtimestamp(st.st_mtime).strftime("%Y-%m-%d %H:%M:%S"),
            })
        except OSError:
            continue
    return {"revisions": items}


@router.post("/api/docs/restore-revision")
async def docs_restore_revision(payload: DocRestoreRevisionRequest):
    rev_id = (payload.revision_id or "").strip()
    if not rev_id or "/" in rev_id or "\\" in rev_id or ".." in rev_id:
        raise HTTPException(status_code=400, detail="Invalid revision_id")
    drive_root, _ = resolve_safe_path(payload.drive, "")
    _, target = resolve_doc_path(payload.drive, payload.path)
    doc_rel = target.relative_to(drive_root).as_posix()
    rev_file = (_revision_dir(drive_root, doc_rel) / f"{rev_id}.rev").resolve()
    if not rev_file.exists() or not rev_file.is_file():
        raise HTTPException(status_code=404, detail="Revision not found")
    _snapshot_revision(drive_root, target)
    content = rev_file.read_text(encoding="utf-8", errors="replace")
    _atomic_write_text(target, content)
    upsert_document_index(payload.drive, drive_root, target)
    return {"status": "restored", "revision": _compute_revision(target), "content": content}


@router.post("/api/docs/rename")
async def docs_rename(payload: DocRenameRequest):
    docs_root, target = resolve_doc_path(payload.drive, payload.path)
    if target == docs_root or not target.exists():
        raise HTTPException(status_code=404, detail="Item not found")
    safe_name = Path(payload.new_name.strip()).name
    if not safe_name or safe_name in {".", ".."}:
        raise HTTPException(status_code=400, detail="Invalid name")
    drive_root, _ = resolve_safe_path(payload.drive, "")
    old_rel = target.relative_to(drive_root).as_posix()
    is_dir = target.is_dir()
    dst = target.parent / safe_name
    target.rename(dst)
    rename_path_in_index(payload.drive, old_rel, dst.relative_to(drive_root).as_posix(), is_dir=is_dir)
    return {"status": "renamed", "path": dst.relative_to(docs_root).as_posix()}


@router.post("/api/docs/move")
async def docs_move(payload: DocMoveRequest):
    docs_root, src = resolve_doc_path(payload.drive, payload.src_path)
    _, dst_dir = resolve_doc_path(payload.drive, payload.dst_folder)
    if src == docs_root or not src.exists():
        raise HTTPException(status_code=404, detail="Source not found")
    drive_root, _ = resolve_safe_path(payload.drive, "")
    old_rel = src.relative_to(drive_root).as_posix()
    is_dir = src.is_dir()
    dst_dir.mkdir(parents=True, exist_ok=True)
    dst = dst_dir / src.name
    shutil.move(str(src), str(dst))
    rename_path_in_index(payload.drive, old_rel, dst.relative_to(drive_root).as_posix(), is_dir=is_dir)
    return {"status": "moved", "path": dst.relative_to(docs_root).as_posix()}


@router.delete("/api/docs/item")
async def docs_delete(
    request: Request,
    drive: str = Query(...),
    path: str = Query(...),
    permanent: bool = Query(False),
):
    drive_root, _ = resolve_safe_path(drive, "")
    docs_root, target = resolve_doc_path(drive, path)
    if target == docs_root or not target.exists():
        raise HTTPException(status_code=404, detail="Item not found")
    is_dir = target.is_dir()
    rel = target.relative_to(drive_root).as_posix()
    if not permanent:
        itype = "folder" if is_dir else "document"
        rec = move_to_trash(drive, target, drive_root, item_type=itype)
        remove_path_from_index(drive, rel, is_dir=is_dir)
        record_audit("item_trashed", target=f"{drive}/Documents/{path}", details=f"trash_id={rec['id']}", request=request)
        return {"status": "trashed", "path": path, "trash_id": rec["id"], "trash": rec}
    try:
        if is_dir:
            shutil.rmtree(target)
        else:
            target.unlink()
        remove_path_from_index(drive, rel, is_dir=is_dir)
    except OSError as exc:
        raise HTTPException(status_code=500, detail=f"Delete failed: {exc}")
    return {"status": "deleted", "path": path}
