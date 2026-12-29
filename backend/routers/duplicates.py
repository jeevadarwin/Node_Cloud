import asyncio
from pathlib import Path
from typing import Optional

from fastapi import APIRouter, HTTPException, Query, Request
from pydantic import BaseModel

from backend.core.auth import get_request_profile_id, resolve_safe_path
from backend.services.audit import record_audit
from backend.services.duplicates import (
    find_surviving_hash_copy,
    resolve_similar_music_duplicates,
    scan_exact_hash_duplicates,
    scan_similar_music_duplicates,
)
from backend.services.scanner import compute_sha256
from backend.services.trash import move_to_trash

router = APIRouter()


class DuplicateResolveItem(BaseModel):
    drive: str
    rel_path: Optional[str] = None
    path: Optional[str] = None
    hash: Optional[str] = None


class DuplicateResolveRequest(BaseModel):
    hash: Optional[str] = None
    expected_hash: Optional[str] = None
    survivor: Optional[DuplicateResolveItem] = None
    keep: Optional[DuplicateResolveItem] = None
    files: list[DuplicateResolveItem] = []
    items: list[DuplicateResolveItem] = []


@router.get("/api/duplicates")
async def get_duplicates(drive: Optional[str] = Query(None)):
    return await asyncio.to_thread(scan_exact_hash_duplicates, drive)


@router.post("/api/duplicates/resolve")
async def post_resolve_duplicates(payload: DuplicateResolveRequest, request: Request):
    targets = payload.files or payload.items
    if not targets:
        return {"status": "trashed", "trashed_count": 0, "trashed": []}

    req_expected_hash = (payload.expected_hash or payload.hash or "").strip().lower() or None

    resolved_targets: list[tuple[str, Path, Path, str, int]] = []
    seen_paths: set[Path] = set()
    by_hash: dict[str, tuple[int, set[Path]]] = {}

    for entry in targets:
        rel = (entry.rel_path if entry.rel_path is not None else entry.path) or ""
        if not rel.strip():
            continue
        root, target = resolve_safe_path(entry.drive, rel)
        if not target.exists() or not target.is_file():
            raise HTTPException(status_code=404, detail=f"File not found: {entry.drive}/{rel}")

        resolved = target.resolve()
        if resolved in seen_paths:
            continue
        seen_paths.add(resolved)

        try:
            fsize = resolved.stat().st_size
            live_sha = await asyncio.to_thread(compute_sha256, resolved)
        except OSError as exc:
            raise HTTPException(status_code=500, detail=f"Failed to read duplicate file: {exc}")

        item_expected = (entry.hash or "").strip().lower() or req_expected_hash
        if item_expected and live_sha != item_expected:
            raise HTTPException(
                status_code=409,
                detail=f"File modified since duplicate scan (hash mismatch): {entry.drive}/{rel}",
            )

        resolved_targets.append((entry.drive, resolved, root, live_sha, fsize))
        if live_sha not in by_hash:
            by_hash[live_sha] = (fsize, set())
        by_hash[live_sha][1].add(resolved)

    if not resolved_targets:
        return {"status": "trashed", "trashed_count": 0, "trashed": []}

    surv_item = payload.survivor or payload.keep
    candidate_survivor: Optional[tuple[Path, Path]] = None
    if surv_item is not None:
        surv_rel = (surv_item.rel_path if surv_item.rel_path is not None else surv_item.path) or ""
        if surv_rel.strip():
            sroot, starget = resolve_safe_path(surv_item.drive, surv_rel)
            candidate_survivor = (sroot, starget)

    # Confirm at least one intact copy with each SHA-256 remains outside the deletion set.
    for sha, (fsize, group_paths) in by_hash.items():
        has_survivor = await asyncio.to_thread(
            find_surviving_hash_copy,
            sha,
            fsize,
            seen_paths,
            candidate_survivor,
        )
        if not has_survivor:
            raise HTTPException(
                status_code=409,
                detail=f"Cannot delete all copies of duplicate hash {sha[:12]}...; at least one intact copy must remain",
            )

    trashed = []
    for drv, target, root, _sha, _sz in resolved_targets:
        rec = move_to_trash(drv, target, root)
        trashed.append(rec)

    record_audit(
        "duplicates_resolved",
        target=f"{len(trashed)} file(s)",
        details=", ".join(r["original_rel_path"] for r in trashed[:5]),
        request=request,
    )

    return {
        "status": "trashed",
        "trashed_count": len(trashed),
        "trashed": trashed,
    }


class SimilarMusicResolveRequest(BaseModel):
    keep_track_id: int
    trash_track_ids: list[int]


@router.get("/api/duplicates/music-similar")
async def get_similar_music_duplicates(drive: Optional[str] = Query(None)):
    return await asyncio.to_thread(scan_similar_music_duplicates, drive)


@router.post("/api/duplicates/music-similar/resolve")
async def post_resolve_similar_music_duplicates(payload: SimilarMusicResolveRequest, request: Request):
    pid = get_request_profile_id(request)
    try:
        res = await asyncio.to_thread(
            resolve_similar_music_duplicates,
            payload.keep_track_id,
            payload.trash_track_ids,
            pid,
        )
    except ValueError as exc:
        raise HTTPException(status_code=400, detail=str(exc))
    record_audit(
        "music_similar_duplicates_resolved",
        target=f"keep={payload.keep_track_id}",
        details=f"trashed={res['trashed_count']}",
        request=request,
    )
    return res
