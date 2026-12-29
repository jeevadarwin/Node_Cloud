from pathlib import Path
from typing import Optional

from PIL import Image, ImageOps

import backend.core.config as cfg_mod
from backend.core.auth import get_online_drives, is_file_available
from backend.core.database import _db_lock, get_db


def compute_dhash_64(img: Image.Image) -> str:
    """Compute a 64-bit difference hash (9x8 grayscale) as a 16-char hex string."""
    gray = ImageOps.exif_transpose(img).convert("L").resize((9, 8), Image.Resampling.LANCZOS)
    px = gray.load()
    bits = 0
    for y in range(8):
        for x in range(8):
            bits = (bits << 1) | (1 if px[x, y] > px[x + 1, y] else 0)
    return f"{bits:016x}"


def hamming_distance_hex(h1: str, h2: str) -> int:
    return (int(h1, 16) ^ int(h2, 16)).bit_count()


def _compute_dhash_for_row(row: dict) -> str:
    cached = (row.get("dhash") or "").strip()
    if len(cached) == 16:
        return cached

    file_hash = (row.get("hash") or "").strip()
    thumb_path = cfg_mod.THUMB_DIR / f"{file_hash}.webp" if file_hash else None
    src: Optional[Path] = None
    if thumb_path is not None and thumb_path.exists():
        src = thumb_path
    else:
        raw_root = cfg_mod.DRIVES.get(row["drive"])
        if raw_root:
            cand = Path(raw_root) / row["rel_path"]
            if cand.exists() and cand.is_file():
                src = cand

    if src is None:
        return ""

    try:
        with Image.open(src) as img:
            return compute_dhash_64(img)
    except Exception:
        return ""


def find_similar_photo_groups(
    max_distance: int = 6,
    limit: int = 40,
    profile: Optional[dict] = None,
    online: Optional[dict[str, Path]] = None,
) -> list[dict]:
    """
    Cluster non-archived online photos with Hamming distance <= max_distance (excluding
    exact SHA-256 duplicates) for manual review only.
    """
    if online is None:
        online = get_online_drives()
    if not online:
        return []

    pid = int(profile["id"]) if profile else 1
    placeholders = ",".join("?" for _ in online)
    params: list = [pid, *online.keys()]

    with _db_lock:
        conn = get_db()
        try:
            rows = [
                dict(r)
                for r in conn.execute(
                    f"""
                    SELECT m.id, m.drive, m.rel_path, m.filename, m.file_size, m.width, m.height, m.taken_at, m.hash, m.dhash
                    FROM media m
                    LEFT JOIN media_user_state mus ON mus.media_id = m.id AND mus.profile_id = ?
                    WHERE m.media_type = 'image'
                      AND COALESCE(mus.is_archived, 0) = 0
                      AND m.drive IN ({placeholders})
                    ORDER BY m.taken_at DESC, m.id DESC
                    """,
                    tuple(params),
                ).fetchall()
            ]
        finally:
            conn.close()

    items: list[dict] = []
    updates: list[tuple[str, int]] = []
    for r in rows:
        if not is_file_available(r["drive"], r["rel_path"], online):
            continue
        dh = _compute_dhash_for_row(r)
        if len(dh) != 16:
            continue
        if (r.get("dhash") or "") != dh:
            updates.append((dh, r["id"]))
        r["dhash_val"] = int(dh, 16)
        items.append(r)

    if updates:
        with _db_lock:
            conn = get_db()
            try:
                conn.executemany("UPDATE media SET dhash = ? WHERE id = ?", updates)
                conn.commit()
            finally:
                conn.close()

    n = len(items)
    if n < 2:
        return []

    parent = list(range(n))

    def find(x: int) -> int:
        while parent[x] != x:
            parent[x] = parent[parent[x]]
            x = parent[x]
        return x

    def union(a: int, b: int) -> None:
        ra, rb = find(a), find(b)
        if ra != rb:
            parent[rb] = ra

    min_dist: dict[int, int] = {}
    for i in range(n):
        hi = items[i]["dhash_val"]
        sha_i = items[i]["hash"]
        for j in range(i + 1, n):
            if items[j]["hash"] == sha_i and sha_i:
                continue
            dist = (hi ^ items[j]["dhash_val"]).bit_count()
            if dist <= max_distance:
                union(i, j)
                min_dist[i] = min(min_dist.get(i, dist), dist)
                min_dist[j] = min(min_dist.get(j, dist), dist)

    clusters: dict[int, list[int]] = {}
    for i in range(n):
        if i in min_dist:
            clusters.setdefault(find(i), []).append(i)

    groups: list[dict] = []
    for gid, idxs in enumerate(clusters.values()):
        # Ensure at least 2 distinct SHA-256 hashes in the cluster
        distinct_hashes = {items[i]["hash"] for i in idxs}
        if len(idxs) < 2 or len(distinct_hashes) < 2:
            continue
        groups.append(
            {
                "group_id": gid + 1,
                "items": [
                    {
                        "id": items[i]["id"],
                        "drive": items[i]["drive"],
                        "rel_path": items[i]["rel_path"],
                        "filename": items[i]["filename"],
                        "size_bytes": items[i]["file_size"] or 0,
                        "width": items[i]["width"] or 0,
                        "height": items[i]["height"] or 0,
                        "taken_at": items[i]["taken_at"],
                        "distance": min_dist.get(i, 0),
                    }
                    for i in idxs
                ],
            }
        )
        if len(groups) >= limit:
            break

    return groups
