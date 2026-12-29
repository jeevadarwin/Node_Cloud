import base64
import hashlib
import json
import time
import uuid

from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec


def _keypair():
    private = ec.generate_private_key(ec.SECP256R1())
    public_pem = private.public_key().public_bytes(
        encoding=serialization.Encoding.PEM,
        format=serialization.PublicFormat.SubjectPublicKeyInfo,
    ).decode("utf-8")
    return private, public_pem


def _signature_headers(private, device_id, method, path_query, body=b"", *, streaming_length=None):
    ts = str(int(time.time()))
    nonce = uuid.uuid4().hex
    if streaming_length is None:
        canonical = f"{method.upper()}\n{path_query}\n{ts}\n{nonce}\n{hashlib.sha256(body).hexdigest()}"
    else:
        canonical = f"{method.upper()}\n{path_query}\n{ts}\n{nonce}\n{streaming_length}\nSTREAMING_MULTIPART"
    sig = private.sign(canonical.encode(), ec.ECDSA(hashes.SHA256()))
    return {
        "X-Device-Id": str(device_id),
        "X-Auth-Timestamp": ts,
        "X-Auth-Nonce": nonce,
        "X-Auth-Signature": base64.b64encode(sig).decode("ascii"),
    }


def _registered_signed_device(env):
    local = env["local_client"]
    remote = env["remote_client"]
    paired = local.post("/api/admin/devices/pair", json={"device_name": "Upload signing test"})
    assert paired.status_code == 200, paired.text
    data = paired.json()
    private, public_pem = _keypair()
    registered = remote.post(
        "/api/auth/register-key",
        headers={"X-API-Key": data["token"]},
        json={"public_key_pem": public_pem},
    )
    assert registered.status_code == 200, registered.text
    return private, data["device"]["id"], data["token"]


def _send_multipart_signed(client, private, device_id, token, path, *, data, files):
    request = client.build_request(
        "POST",
        path,
        data=data,
        files=files,
        headers={"X-API-Key": token},
    )
    body = request.content
    request.headers.update(
        {
            "X-Auth-Body-SHA256": "STREAMING_MULTIPART",
            **_signature_headers(
                private,
                device_id,
                "POST",
                path,
                streaming_length=len(body),
            ),
        }
    )
    return client.send(request)


def test_registered_device_signed_streaming_photo_upload_and_missing_signature(isolated_env):
    client = isolated_env["remote_client"]
    private, device_id, token = _registered_signed_device(isolated_env)
    image = base64.b64decode(
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+/\n"
        "l9sAAAAASUVORK5CYII="
    )

    unsigned = client.post(
        "/api/photos/upload",
        headers={"X-API-Key": token},
        data={"drive": isolated_env["drive"]},
        files={"files": ("unsigned.png", image, "image/png")},
    )
    assert unsigned.status_code == 401
    assert unsigned.json()["reason"] == "missing_signature"

    uploaded = _send_multipart_signed(
        client,
        private,
        device_id,
        token,
        "/api/photos/upload",
        data={"drive": isolated_env["drive"]},
        files={"files": ("signed.png", image, "image/png")},
    )
    assert uploaded.status_code == 200, uploaded.text


def test_registered_device_signed_resumable_upload_and_tamper_rejection(isolated_env):
    client = isolated_env["remote_client"]
    private, device_id, token = _registered_signed_device(isolated_env)
    payload = b"signed resumable upload payload"
    init_body = json.dumps(
        {
            "drive": isolated_env["drive"],
            "rel_dir": "",
            "filename": "signed-chunk.bin",
            "total_bytes": len(payload),
            "sha256_expected": hashlib.sha256(payload).hexdigest(),
            "conflict_mode": "fail",
        },
        separators=(",", ":"),
    ).encode()
    init = client.post(
        "/api/uploads/init",
        content=init_body,
        headers={
            "X-API-Key": token,
            "Content-Type": "application/json",
            **_signature_headers(private, device_id, "POST", "/api/uploads/init", init_body),
        },
    )
    assert init.status_code == 200, init.text
    upload_id = init.json()["upload_id"]

    chunk_path = f"/api/uploads/{upload_id}"
    bad_chunk = client.patch(
        chunk_path,
        content=payload + b"!",
        headers={
            "X-API-Key": token,
            "X-Chunk-Offset": "0",
            "Content-Type": "application/octet-stream",
            **_signature_headers(private, device_id, "PATCH", chunk_path, payload),
        },
    )
    assert bad_chunk.status_code == 401
    assert bad_chunk.json()["reason"] == "invalid_signature"

    chunk = client.patch(
        chunk_path,
        content=payload,
        headers={
            "X-API-Key": token,
            "X-Chunk-Offset": "0",
            "Content-Type": "application/octet-stream",
            **_signature_headers(private, device_id, "PATCH", chunk_path, payload),
        },
    )
    assert chunk.status_code == 200, chunk.text

    complete_path = f"{chunk_path}/complete"
    complete_body = json.dumps(
        {"sha256_expected": hashlib.sha256(payload).hexdigest()}, separators=(",", ":")
    ).encode()
    complete = client.post(
        complete_path,
        content=complete_body,
        headers={
            "X-API-Key": token,
            "Content-Type": "application/json",
            **_signature_headers(private, device_id, "POST", complete_path, complete_body),
        },
    )
    assert complete.status_code == 200, complete.text

    revoked = isolated_env["local_client"].post(
        f"/api/admin/devices/{device_id}/revoke"
    )
    assert revoked.status_code == 200
    after_revoke = client.get("/api/storage", headers={"X-API-Key": token})
    assert after_revoke.status_code == 401
    assert after_revoke.json()["reason"] == "revoked_device"


def test_upload_init_conflict_has_machine_readable_reason(isolated_env):
    root = isolated_env["drv_root"]
    (root / "already-there.bin").write_bytes(b"existing")
    response = isolated_env["remote_client"].post(
        "/api/uploads/init",
        headers=isolated_env["headers"],
        json={
            "drive": isolated_env["drive"],
            "rel_dir": "",
            "filename": "already-there.bin",
            "total_bytes": 8,
            "conflict_mode": "fail",
        },
    )
    assert response.status_code == 409
    assert response.json()["reason"] == "file_exists"
    assert response.json()["path"] == "already-there.bin"

