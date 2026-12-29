import hashlib
import os
import shutil
import time
import uuid
from datetime import datetime, timedelta
from pathlib import Path
from typing import Optional

from fastapi import HTTPException, UploadFile

from backend.core.auth import resolve_safe_path
import backend.core.config as cfg_mod
from backend.core.config import (
    BOOK_COVER_DIR,
    CHUNK_SIZE,
    DRIVES,
    SKIP_SCAN_DIRS,
    UPLOAD_MIN_FREE_BYTES,
    get_volume_id,
)
from backend.core.database import _db_lock, get_db
from backend.services.scanner import (
    classify_file,
    compute_sha256,
    index_audio_file,
    index_media_file,
    index_single_video,
    is_in_music_folder,
)
from backend.services.trash import move_to_trash
from books import BOOK_EXTS, index_book_file

UPLOAD_TMP_PREFIX = ".nodecloud_upload_"
UPLOAD_TMP_SUFFIX = ".tmp"
RESUMABLE_DIR_NAME = ".nodecloud_uploads"
RESUMABLE_CHUNK_SIZE = 2 * 1024 * 1024  # 2 MB


class UploadConflictError(Exception):
    def __init__(self, rel_path: str, existing_size: int, filename: str):
        self.rel_path = rel_path
        self.existing_size = existing_size
        self.filename = filename
        super().__init__(f"File already exists: {filename}")


class InsufficientStorageError(Exception):
    def __init__(self, drive: str, required_bytes: int, available_bytes: int):
        self.drive = drive
        self.required_bytes = required_bytes
        self.available_bytes = available_bytes
        super().__init__(
            f"Insufficient storage on {drive}: need {required_bytes} bytes, {available_bytes} bytes available"
        )


class HashMismatchError(Exception):
    def __init__(self, expected: str, actual: str):
        self.expected = expected
        self.actual = actual
        super().__init__(f"SHA-256 mismatch: expected {expected}, got {actual}")


def check_available_upload_space(
    drive: str,
    drive_root: Path,
    required_bytes: int,
    exclude_upload_id: Optional[str] = None,
) -> int:
    """Verify physical volume free space minus other in-flight upload reservations."""
    try:
        disk_free = int(shutil.disk_usage(drive_root).free)
    except OSError:
        disk_free = 0

    target_vol = get_volume_id(drive_root)
    reserved = 0
    with _db_lock:
        conn = get_db()
        try:
            rows = conn.execute(
                "SELECT upload_id, drive, total_bytes, received_bytes FROM upload_sessions WHERE status = 'active'"
            ).fetchall()
        finally:
            conn.close()

    for r in rows:
        if exclude_upload_id and r["upload_id"] == exclude_upload_id:
            continue
        r_raw = DRIVES.get(r["drive"])
        if not r_raw:
            continue
        if get_volume_id(r_raw) == target_vol:
            rem = max(0, int(r["total_bytes"] or 0) - int(r["received_bytes"] or 0))
            reserved += rem

    effective_free = max(0, disk_free - reserved)
    min_buf = int(UPLOAD_MIN_FREE_BYTES)
    if effective_free < max(0, int(required_bytes)) + min_buf:
        raise InsufficientStorageError(drive, int(required_bytes), effective_free)
    return effective_free


def is_upload_temp_file(name: str) -> bool:
    low = name.lower()
    return low.startswith(UPLOAD_TMP_PREFIX) or low.endswith(UPLOAD_TMP_SUFFIX)


def unique_rename_path(dest: Path) -> Path:
    stem = dest.stem
    suffix = dest.suffix
    idx = 1
    while True:
        cand = dest.parent / f"{stem} ({idx}){suffix}"
        if not cand.exists():
            return cand
        idx += 1


def find_existing_media_by_hash(sha256: str) -> Optional[dict]:
    """Return an indexed image/video with identical bytes, if its file is present."""
    digest = (sha256 or "").strip().lower()
    if len(digest) != 64:
        return None
    with _db_lock:
        conn = get_db()
        try:
            rows = conn.execute(
                "SELECT id, drive, rel_path, hash FROM media WHERE lower(hash) = ?",
                (digest,),
            ).fetchall()
        finally:
            conn.close()
    for row in rows:
        raw_root = DRIVES.get(row["drive"])
        if not raw_root:
            continue
        root = Path(raw_root).resolve()
        try:
            candidate = (root / str(row["rel_path"])).resolve()
            if candidate.is_relative_to(root) and candidate.is_file():
                return {
                    "id": row["id"],
                    "drive": row["drive"],
                    "rel_path": candidate.relative_to(root).as_posix(),
                }
        except (OSError, ValueError):
            continue
    return None


async def stream_to_staging_tmp(
    upload: UploadFile,
    staging_dir: Path,
    *,
    compute_sha256: bool = False,
    chunk_size: int = CHUNK_SIZE,
) -> tuple[Path, int, str]:
    """Stream an UploadFile into a same-filesystem .tmp staging file with flush/fsync."""
    staging_dir.mkdir(parents=True, exist_ok=True)
    tmp_path = (staging_dir / f"{UPLOAD_TMP_PREFIX}{uuid.uuid4().hex}{UPLOAD_TMP_SUFFIX}").resolve()
    hasher = hashlib.sha256() if compute_sha256 else None
    bytes_written = 0
    try:
        with open(tmp_path, "wb") as out_file:
            while True:
                chunk = await upload.read(chunk_size)
                if not chunk:
                    break
                out_file.write(chunk)
                if hasher is not None:
                    hasher.update(chunk)
                bytes_written += len(chunk)
            out_file.flush()
            os.fsync(out_file.fileno())
    except Exception:
        tmp_path.unlink(missing_ok=True)
        raise
    finally:
        await upload.close()
    return tmp_path, bytes_written, (hasher.hexdigest() if hasher is not None else "")


def commit_staged_file(
    tmp_path: Path,
    final_path: Path,
    root: Path,
    drive: str,
    *,
    conflict_mode: str = "fail",
    overwrite: bool = False,
) -> Path:
    """
    Resolve conflicts and atomically commit tmp_path -> final_path via os.replace.
    When overwrite=True and final_path exists, moves the existing file to Recycle Bin first.
    """
    eff_overwrite = overwrite or conflict_mode == "overwrite"
    try:
        if final_path.exists():
            if eff_overwrite:
                move_to_trash(drive, final_path, root)
            elif conflict_mode == "rename":
                final_path = unique_rename_path(final_path)
            else:
                try:
                    existing_size = final_path.stat().st_size
                except OSError:
                    existing_size = 0
                rel = final_path.relative_to(root).as_posix()
                raise UploadConflictError(rel, existing_size, final_path.name)

        final_path.parent.mkdir(parents=True, exist_ok=True)
        os.replace(tmp_path, final_path)
        return final_path
    finally:
        if tmp_path.exists():
            tmp_path.unlink(missing_ok=True)


async def save_upload_atomically(
    upload: UploadFile,
    dest_dir: Path,
    root: Path,
    drive: str,
    *,
    safe_name: str,
    conflict_mode: str = "fail",
    overwrite: bool = False,
    compute_sha256: bool = False,
    expected_sha256: str = "",
) -> dict:
    """Check conflict policy, stream into .tmp in dest_dir, fsync, and os.replace."""
    final_path = (dest_dir / safe_name).resolve()
    if not final_path.is_relative_to(root.resolve()):
        await upload.close()
        raise PermissionError("Invalid destination path")

    exp = (expected_sha256 or "").strip().lower()
    if exp and classify_file(final_path) in ("image", "video"):
        duplicate = find_existing_media_by_hash(exp)
        if duplicate:
            await upload.close()
            return {
                "path": Path(DRIVES[duplicate["drive"]]) / duplicate["rel_path"],
                "size": 0,
                "sha256": exp,
                "verified": True,
                "skipped": True,
                "existing": duplicate,
            }

    eff_overwrite = overwrite or conflict_mode == "overwrite"
    if final_path.exists() and not eff_overwrite and conflict_mode != "rename":
        try:
            existing_size = final_path.stat().st_size
        except OSError:
            existing_size = 0
        rel = final_path.relative_to(root.resolve()).as_posix()
        await upload.close()
        raise UploadConflictError(rel, existing_size, safe_name)

    tmp_path, size_bytes, sha = await stream_to_staging_tmp(
        upload,
        dest_dir,
        compute_sha256=(compute_sha256 or bool(exp)),
    )
    if exp and sha.lower() != exp:
        tmp_path.unlink(missing_ok=True)
        raise HashMismatchError(exp, sha)

    if classify_file(Path(safe_name)) in ("image", "video"):
        duplicate = find_existing_media_by_hash(sha)
        if duplicate:
            tmp_path.unlink(missing_ok=True)
            return {
                "path": Path(DRIVES[duplicate["drive"]]) / duplicate["rel_path"],
                "size": size_bytes,
                "sha256": sha,
                "verified": True,
                "skipped": True,
                "existing": duplicate,
            }

    committed = commit_staged_file(
        tmp_path,
        final_path,
        root,
        drive,
        conflict_mode=conflict_mode,
        overwrite=eff_overwrite,
    )
    return {"path": committed, "size": size_bytes, "sha256": sha, "verified": bool(exp)}


def purge_stale_upload_temps(max_age_hours: int = 24) -> int:
    """Remove orphaned .nodecloud_upload_*.tmp files older than max_age_hours."""
    cutoff = time.time() - (max_age_hours * 3600)
    removed = 0
    skip = SKIP_SCAN_DIRS | {".nodecloud_trash", ".nodecloud_backup"}
    for _, raw_path in DRIVES.items():
        root = Path(raw_path)
        if not root.exists():
            continue
        for dp, dns, fns in os.walk(root, followlinks=False):
            dns[:] = [d for d in dns if d.lower() not in skip]
            for fn in fns:
                if fn.startswith(UPLOAD_TMP_PREFIX) and fn.endswith(UPLOAD_TMP_SUFFIX):
                    fp = Path(dp) / fn
                    try:
                        if max_age_hours <= 0 or fp.stat().st_mtime < cutoff:
                            fp.unlink(missing_ok=True)
                            removed += 1
                    except OSError:
                        pass
    return removed


def _resolve_part_path(root: Path, temp_path_str: str) -> Path:
    tp = Path(temp_path_str)
    if tp.is_absolute():
        return tp.resolve()
    return (root / tp).resolve()


def init_upload_session(
    drive: str,
    rel_dir: str,
    filename: str,
    total_bytes: int,
    sha256_expected: str = "",
    conflict_mode: str = "fail",
    source_mtime_ms: Optional[int] = None,
) -> dict:
    root, target_dir = resolve_safe_path(drive, rel_dir)
    if not target_dir.exists() or not target_dir.is_dir():
        raise HTTPException(status_code=404, detail="Target directory not found")

    safe_name = Path(filename).name
    if not safe_name or safe_name in {".", ".."} or "/" in safe_name or "\\" in safe_name:
        raise HTTPException(status_code=400, detail="Invalid filename")

    clean_rel_dir = "" if target_dir == root else target_dir.relative_to(root).as_posix()
    mode = (conflict_mode or "fail").strip().lower()
    if mode not in {"fail", "rename", "overwrite"}:
        mode = "fail"

    sha_exp = (sha256_expected or "").strip().lower()
    ftype = classify_file(Path(safe_name))
    if sha_exp and ftype in ("image", "video"):
        duplicate = find_existing_media_by_hash(sha_exp)
        if duplicate:
            return {
                "already_exists": True,
                "existing_id": duplicate["id"],
                "existing_drive": duplicate["drive"],
                "existing_path": duplicate["rel_path"],
                "filename": safe_name,
            }

    final_path = (target_dir / safe_name).resolve()
    if final_path.exists() and mode == "fail":
        try:
            existing_size = final_path.stat().st_size
        except OSError:
            existing_size = 0
        raise UploadConflictError(final_path.relative_to(root).as_posix(), existing_size, safe_name)

    now_str = datetime.now().strftime("%Y-%m-%d %H:%M:%S")

    existing_id: Optional[str] = None
    existing_part: Optional[Path] = None
    existing_rec_bytes = 0
    with _db_lock:
        conn = get_db()
        try:
            existing = conn.execute(
                """
                SELECT * FROM upload_sessions
                WHERE drive = ? AND rel_dir = ? AND filename = ? AND total_bytes = ?
                  AND sha256_expected = ? AND status = 'active'
                ORDER BY updated_at DESC LIMIT 1
                """,
                (drive, clean_rel_dir, safe_name, total_bytes, sha_exp),
            ).fetchone()
            if existing:
                cand_part = _resolve_part_path(root, existing["temp_path"])
                if cand_part.exists():
                    existing_id = existing["upload_id"]
                    existing_part = cand_part
                    existing_rec_bytes = int(existing["received_bytes"] or 0)
        finally:
            conn.close()

    if existing_id and existing_part is not None:
        actual = existing_part.stat().st_size
        remaining = max(0, int(total_bytes) - actual)
        check_available_upload_space(drive, root, remaining, exclude_upload_id=existing_id)
        if actual != existing_rec_bytes:
            with _db_lock:
                conn = get_db()
                try:
                    conn.execute(
                        "UPDATE upload_sessions SET received_bytes = ?, updated_at = ? WHERE upload_id = ?",
                        (actual, now_str, existing_id),
                    )
                    conn.commit()
                finally:
                    conn.close()
        return {
            "upload_id": existing_id,
            "chunk_size": RESUMABLE_CHUNK_SIZE,
            "received_bytes": actual,
            "source_mtime_ms": source_mtime_ms,
        }

    check_available_upload_space(drive, root, int(total_bytes))

    with _db_lock:
        conn = get_db()
        try:
            upload_id = uuid.uuid4().hex
            uploads_dir = (root / RESUMABLE_DIR_NAME).resolve()
            uploads_dir.mkdir(parents=True, exist_ok=True)
            part_rel = f"{RESUMABLE_DIR_NAME}/{upload_id}.part"
            part_file = (root / part_rel).resolve()
            part_file.write_bytes(b"")

            conn.execute(
                """
                INSERT INTO upload_sessions
                    (upload_id, drive, rel_dir, filename, total_bytes, received_bytes, sha256_expected, conflict_mode, temp_path, status, source_mtime_ms, created_at, updated_at)
                VALUES (?, ?, ?, ?, ?, 0, ?, ?, ?, 'active', ?, ?, ?)
                """,
                (upload_id, drive, clean_rel_dir, safe_name, int(total_bytes), sha_exp, mode, part_rel, source_mtime_ms, now_str, now_str),
            )
            conn.commit()
            return {
                "upload_id": upload_id,
                "chunk_size": RESUMABLE_CHUNK_SIZE,
                "received_bytes": 0,
                "source_mtime_ms": source_mtime_ms,
            }
        finally:
            conn.close()


def get_upload_session(upload_id: str) -> dict:
    with _db_lock:
        conn = get_db()
        try:
            row = conn.execute("SELECT * FROM upload_sessions WHERE upload_id = ?", (upload_id,)).fetchone()
            if not row:
                raise HTTPException(status_code=404, detail="Upload session not found")
            d = dict(row)
        finally:
            conn.close()

    if d["status"] == "active":
        root, _ = resolve_safe_path(d["drive"], "")
        part_file = _resolve_part_path(root, d["temp_path"])
        actual = part_file.stat().st_size if part_file.exists() else 0
        if actual != d["received_bytes"]:
            d["received_bytes"] = actual
            with _db_lock:
                conn = get_db()
                try:
                    conn.execute(
                        "UPDATE upload_sessions SET received_bytes = ? WHERE upload_id = ?",
                        (actual, upload_id),
                    )
                    conn.commit()
                finally:
                    conn.close()
    return d


def append_upload_chunk(upload_id: str, offset: int, chunk_bytes: bytes) -> dict:
    with _db_lock:
        conn = get_db()
        try:
            row = conn.execute("SELECT * FROM upload_sessions WHERE upload_id = ?", (upload_id,)).fetchone()
            if not row:
                raise HTTPException(status_code=404, detail="Upload session not found")
            session = dict(row)
        finally:
            conn.close()

    if session["status"] != "active":
        raise HTTPException(status_code=409, detail=f"Upload session is {session['status']}")

    root, _ = resolve_safe_path(session["drive"], "")
    part_file = _resolve_part_path(root, session["temp_path"])
    if not part_file.exists():
        raise HTTPException(status_code=404, detail="Upload staging file missing")

    current_bytes = part_file.stat().st_size
    if offset != current_bytes:
        raise HTTPException(
            status_code=409,
            detail={"error": "offset_mismatch", "expected_offset": current_bytes, "got_offset": offset},
        )
    if current_bytes + len(chunk_bytes) > int(session["total_bytes"]):
        raise HTTPException(status_code=400, detail="Chunk exceeds declared total_bytes")

    with open(part_file, "r+b") as f:
        f.seek(offset)
        f.truncate(offset)
        f.write(chunk_bytes)
        f.flush()
        os.fsync(f.fileno())

    new_received = offset + len(chunk_bytes)
    now_str = datetime.now().strftime("%Y-%m-%d %H:%M:%S")
    with _db_lock:
        conn = get_db()
        try:
            conn.execute(
                "UPDATE upload_sessions SET received_bytes = ?, updated_at = ? WHERE upload_id = ?",
                (new_received, now_str, upload_id),
            )
            conn.commit()
        finally:
            conn.close()

    return {
        "upload_id": upload_id,
        "received_bytes": new_received,
        "total_bytes": int(session["total_bytes"]),
    }


def complete_upload_session(upload_id: str, sha256_expected: str = "") -> dict:
    with _db_lock:
        conn = get_db()
        try:
            row = conn.execute("SELECT * FROM upload_sessions WHERE upload_id = ?", (upload_id,)).fetchone()
            if not row:
                raise HTTPException(status_code=404, detail="Upload session not found")
            session = dict(row)
        finally:
            conn.close()

    if session["status"] != "active":
        raise HTTPException(status_code=409, detail=f"Upload session is {session['status']}")

    drive = session["drive"]
    root, target_dir = resolve_safe_path(drive, session["rel_dir"])
    part_file = _resolve_part_path(root, session["temp_path"])
    if not part_file.exists():
        raise HTTPException(status_code=404, detail="Staging file missing")

    actual_size = part_file.stat().st_size
    if actual_size != int(session["total_bytes"]):
        raise HTTPException(
            status_code=400,
            detail=f"Incomplete upload: received {actual_size} of {session['total_bytes']} bytes",
        )

    sha_exp = (sha256_expected or session.get("sha256_expected") or "").strip().lower()
    actual_sha = compute_sha256(part_file)
    if sha_exp and actual_sha.lower() != sha_exp:
        now_str = datetime.now().strftime("%Y-%m-%d %H:%M:%S")
        part_file.unlink(missing_ok=True)
        with _db_lock:
            conn = get_db()
            try:
                conn.execute(
                    "UPDATE upload_sessions SET status = 'failed', updated_at = ? WHERE upload_id = ?",
                    (now_str, upload_id),
                )
                conn.commit()
            finally:
                conn.close()
        raise HashMismatchError(sha_exp, actual_sha)

    if classify_file(Path(session["filename"])) in ("image", "video"):
        duplicate = find_existing_media_by_hash(actual_sha)
        if duplicate:
            part_file.unlink(missing_ok=True)
            now_str = datetime.now().strftime("%Y-%m-%d %H:%M:%S")
            with _db_lock:
                conn = get_db()
                try:
                    conn.execute(
                        "UPDATE upload_sessions SET status = 'completed', received_bytes = ?, updated_at = ? WHERE upload_id = ?",
                        (actual_size, now_str, upload_id),
                    )
                    conn.commit()
                finally:
                    conn.close()
            return {
                "status": "skipped",
                "upload_id": upload_id,
                "drive": duplicate["drive"],
                "rel_path": duplicate["rel_path"],
                "name": Path(duplicate["rel_path"]).name,
                "size": actual_size,
                "sha256": actual_sha,
                "verified": True,
                "already_exists": True,
                "existing_id": duplicate["id"],
            }

    final_path = (target_dir / session["filename"]).resolve()
    if not final_path.is_relative_to(root):
        raise HTTPException(status_code=403, detail="Invalid destination path")

    committed = commit_staged_file(
        part_file,
        final_path,
        root,
        drive,
        conflict_mode=session["conflict_mode"],
        overwrite=(session["conflict_mode"] == "overwrite"),
    )

    now_str = datetime.now().strftime("%Y-%m-%d %H:%M:%S")
    with _db_lock:
        conn = get_db()
        try:
            conn.execute(
                "UPDATE upload_sessions SET status = 'completed', received_bytes = ?, updated_at = ? WHERE upload_id = ?",
                (actual_size, now_str, upload_id),
            )
            conn.commit()
        finally:
            conn.close()

    rel_final = committed.relative_to(root).as_posix()
    ftype = classify_file(committed)
    ext = committed.suffix.lower()
    if ext in BOOK_EXTS and rel_final.lower().startswith("books/"):
        bdir = BOOK_COVER_DIR if BOOK_COVER_DIR != cfg_mod.BOOK_COVER_DIR else cfg_mod.get_cache_books_dir()
        index_book_file(drive, root, committed, bdir, get_db, _db_lock)
    elif ftype == "audio" or (is_in_music_folder(committed, root) and ext in {".mp4", ".m4v", ".webm"}):
        index_audio_file(drive, root, committed)
    elif ftype in ("image", "video"):
        index_media_file(drive, root, committed)
        if ftype == "video" and rel_final.lower().startswith("media/"):
            index_single_video(drive, root, committed)

    return {
        "status": "completed",
        "upload_id": upload_id,
        "drive": drive,
        "rel_path": rel_final,
        "name": committed.name,
        "size": actual_size,
        "sha256": actual_sha,
        "verified": bool(sha_exp),
    }


def cancel_upload_session(upload_id: str) -> dict:
    with _db_lock:
        conn = get_db()
        try:
            row = conn.execute("SELECT * FROM upload_sessions WHERE upload_id = ?", (upload_id,)).fetchone()
            if not row:
                raise HTTPException(status_code=404, detail="Upload session not found")
            session = dict(row)
            conn.execute("DELETE FROM upload_sessions WHERE upload_id = ?", (upload_id,))
            conn.commit()
        finally:
            conn.close()

    raw_root = DRIVES.get(session["drive"])
    if raw_root:
        root = Path(raw_root).resolve()
        if root.exists():
            part_file = _resolve_part_path(root, session["temp_path"])
            part_file.unlink(missing_ok=True)
    return {"status": "cancelled", "upload_id": upload_id}


def purge_expired_upload_sessions(max_age_hours: int = 48) -> int:
    cutoff = (datetime.now() - timedelta(hours=max_age_hours)).strftime("%Y-%m-%d %H:%M:%S")
    with _db_lock:
        conn = get_db()
        try:
            rows = conn.execute(
                "SELECT * FROM upload_sessions WHERE status = 'active' AND updated_at <= ?",
                (cutoff,),
            ).fetchall()
            if rows:
                conn.execute(
                    "DELETE FROM upload_sessions WHERE status = 'active' AND updated_at <= ?",
                    (cutoff,),
                )
                conn.commit()
        finally:
            conn.close()

    purged = 0
    for r in rows:
        raw_root = DRIVES.get(r["drive"])
        if raw_root:
            root = Path(raw_root).resolve()
            if root.exists():
                _resolve_part_path(root, r["temp_path"]).unlink(missing_ok=True)
        purged += 1
    return purged

