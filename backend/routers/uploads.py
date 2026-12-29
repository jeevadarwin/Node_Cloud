from typing import Optional

from fastapi import APIRouter, Body, Header, HTTPException, Request
from fastapi.responses import JSONResponse
from pydantic import BaseModel

from backend.services.audit import record_audit
from backend.services.uploads import (
    HashMismatchError,
    InsufficientStorageError,
    UploadConflictError,
    append_upload_chunk,
    cancel_upload_session,
    complete_upload_session,
    get_upload_session,
    init_upload_session,
)

router = APIRouter()


class UploadInitRequest(BaseModel):
    drive: str
    rel_dir: str = ""
    filename: str
    total_bytes: int
    sha256_expected: str = ""
    conflict_mode: str = "fail"
    source_mtime_ms: Optional[int] = None


class UploadCompleteRequest(BaseModel):
    sha256_expected: str = ""


@router.post("/api/uploads/init")
async def api_uploads_init(payload: UploadInitRequest):
    try:
        return init_upload_session(
            drive=payload.drive,
            rel_dir=payload.rel_dir,
            filename=payload.filename,
            total_bytes=payload.total_bytes,
            sha256_expected=payload.sha256_expected,
            conflict_mode=payload.conflict_mode,
            source_mtime_ms=payload.source_mtime_ms,
        )
    except InsufficientStorageError as ise:
        return JSONResponse(
            status_code=507,
            content={
                "error": "insufficient_storage",
                "drive": ise.drive,
                "required_bytes": ise.required_bytes,
                "available_bytes": ise.available_bytes,
                "detail": str(ise),
            },
        )
    except UploadConflictError as ce:
        return JSONResponse(
            status_code=409,
            content={
                "error": "file_exists",
                "reason": "file_exists",
                "path": ce.rel_path,
                "existing_size": ce.existing_size,
                "detail": f"File already exists: {ce.filename}",
            },
        )


@router.get("/api/uploads/{upload_id}")
async def api_uploads_status(upload_id: str):
    return get_upload_session(upload_id)


@router.patch("/api/uploads/{upload_id}")
async def api_uploads_patch(
    upload_id: str,
    request: Request,
    x_chunk_offset: int = Header(..., alias="X-Chunk-Offset"),
):
    body = await request.body()
    if not body:
        raise HTTPException(status_code=400, detail="Empty chunk body")
    try:
        return append_upload_chunk(upload_id, x_chunk_offset, body)
    except HTTPException as exc:
        if exc.status_code != 409:
            raise
        detail = exc.detail
        reason = (
            str(detail.get("reason") or detail.get("error") or "session_conflict")
            if isinstance(detail, dict)
            else "session_conflict"
        )
        payload = {"error": reason, "reason": reason, "detail": detail}
        if isinstance(detail, dict):
            payload.update(
                {key: value for key, value in detail.items() if key in {"expected_offset", "got_offset"}}
            )
        return JSONResponse(status_code=409, content=payload)


@router.post("/api/uploads/{upload_id}/complete")
async def api_uploads_complete(
    upload_id: str,
    request: Request,
    payload: Optional[UploadCompleteRequest] = Body(None),
):
    try:
        res = complete_upload_session(
            upload_id,
            sha256_expected=payload.sha256_expected if payload else "",
        )
        record_audit(
            "file_uploaded",
            target=f"{res.get('drive', '')}/{res.get('rel_path', '')}",
            details=f"size={res.get('size', 0)}",
            request=request,
        )
        return res
    except HashMismatchError as hme:
        return JSONResponse(
            status_code=422,
            content={
                "error": "hash_mismatch",
                "expected": hme.expected,
                "actual": hme.actual,
                "detail": str(hme),
            },
        )
    except UploadConflictError as ce:
        return JSONResponse(
            status_code=409,
            content={
                "error": "file_exists",
                "reason": "file_exists",
                "path": ce.rel_path,
                "existing_size": ce.existing_size,
                "detail": f"File already exists: {ce.filename}",
            },
        )
    except HTTPException as exc:
        if exc.status_code != 409:
            raise
        return JSONResponse(
            status_code=409,
            content={
                "error": "session_conflict",
                "reason": "session_conflict",
                "detail": exc.detail,
            },
        )


@router.delete("/api/uploads/{upload_id}")
async def api_uploads_delete(upload_id: str):
    return cancel_upload_session(upload_id)
