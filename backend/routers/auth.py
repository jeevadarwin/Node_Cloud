from fastapi import APIRouter, HTTPException, Request
from pydantic import BaseModel

from backend.core.auth import register_device_public_key
from backend.core.tls import issue_device_client_cert
from backend.services.audit import record_audit

router = APIRouter()


class RegisterKeyRequest(BaseModel):
    public_key_pem: str


@router.post("/api/auth/register-key")
async def register_device_key(payload: RegisterKeyRequest, request: Request):
    ctx = getattr(request.state, "auth", None) or {}
    device_id = ctx.get("device_id")
    if device_id is None:
        raise HTTPException(status_code=400, detail="Only paired device tokens can register a hardware keypair")

    try:
        res = register_device_public_key(int(device_id), payload.public_key_pem)
    except ValueError as exc:
        raise HTTPException(status_code=400, detail=str(exc))

    record_audit(
        "device_key_registered",
        target=f"device:{device_id}",
        details=f"fp={res['key_fingerprint'][:16]}...",
        request=request,
    )
    return {"ok": True, "key_fingerprint": res["key_fingerprint"]}


@router.post("/api/auth/client-cert")
async def enroll_device_client_cert(request: Request):
    """Allow an already-paired device to self-enroll an mTLS client certificate."""
    ctx = getattr(request.state, "auth", None) or {}
    device_id = ctx.get("device_id")
    device_name = str(ctx.get("device_name") or f"Device {device_id}")
    if device_id is None:
        raise HTTPException(status_code=400, detail="Only paired device tokens can enroll a client certificate")

    bundle = issue_device_client_cert(int(device_id), device_name)
    record_audit(
        "device_client_cert_enrolled",
        target=f"device:{device_id}",
        details=f"serial={bundle['serial']}",
        request=request,
    )
    return {"ok": True, **bundle}
