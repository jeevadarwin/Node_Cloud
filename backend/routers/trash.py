from fastapi import APIRouter, Request

from backend.core.auth import get_request_profile
from backend.services.audit import record_audit
from backend.services.trash import (
    empty_trash,
    list_trash_items,
    permanent_delete_trash_item,
    restore_trash_item,
)

router = APIRouter()


@router.get("/api/trash")
async def get_trash(request: Request):
    prof = get_request_profile(request)
    items = list_trash_items(profile_id=prof["id"], is_owner=bool(prof.get("is_owner", 1)))
    return {"items": items, "total": len(items)}


@router.post("/api/trash/{trash_id}/restore")
async def post_restore_trash_item(trash_id: int, request: Request):
    prof = get_request_profile(request)
    res = restore_trash_item(trash_id, profile_id=prof["id"], is_owner=bool(prof.get("is_owner", 1)))
    record_audit(
        "item_restored",
        target=f"{res.get('drive')}/{res.get('restored_path')}",
        details=f"trash_id={trash_id}",
        request=request,
    )
    return res


@router.delete("/api/trash/{trash_id}")
async def delete_trash_item_permanently(trash_id: int, request: Request):
    prof = get_request_profile(request)
    res = permanent_delete_trash_item(trash_id, profile_id=prof["id"], is_owner=bool(prof.get("is_owner", 1)))
    record_audit("trash_item_purged", target=f"trash:{trash_id}", request=request)
    return res


@router.post("/api/trash/empty")
async def post_empty_trash(request: Request):
    prof = get_request_profile(request)
    res = empty_trash(profile_id=prof["id"], is_owner=bool(prof.get("is_owner", 1)))
    record_audit(
        "trash_emptied",
        target="recycle_bin",
        details=f"deleted={res.get('deleted_count', 0)} deferred={res.get('deferred_offline_count', 0)}",
        request=request,
    )
    return res
