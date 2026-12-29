import base64
import hashlib
import json
import time
import uuid

from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec

import backend.core.config as cfg_mod
import backend.core.database as db_mod
from backend.core.tls import issue_device_client_cert


def _generate_p256_keypair():
    priv = ec.generate_private_key(ec.SECP256R1())
    pub_pem = priv.public_key().public_bytes(
        encoding=serialization.Encoding.PEM,
        format=serialization.PublicFormat.SubjectPublicKeyInfo,
    ).decode("utf-8")
    return priv, pub_pem


def _sign_request(
    priv,
    device_id: int,
    method: str,
    path_and_query: str,
    body_bytes: bytes = b"",
    *,
    ts: int | None = None,
    nonce: str | None = None,
) -> dict[str, str]:
    ts_str = str(int(time.time()) if ts is None else ts)
    nonce_str = nonce or uuid.uuid4().hex
    body_sha = hashlib.sha256(body_bytes).hexdigest()
    canonical = f"{method.upper()}\n{path_and_query}\n{ts_str}\n{nonce_str}\n{body_sha}".encode("utf-8")
    sig_der = priv.sign(canonical, ec.ECDSA(hashes.SHA256()))
    return {
        "X-Device-Id": str(device_id),
        "X-Auth-Timestamp": ts_str,
        "X-Auth-Nonce": nonce_str,
        "X-Auth-Signature": base64.b64encode(sig_der).decode("ascii"),
    }


def test_health_probe_unauthenticated_and_non_sensitive(isolated_env):
    remote = isolated_env["remote_client"]
    res1 = remote.get("/api/health")
    res2 = remote.get("/api/health")
    assert res1.status_code == 200
    assert res2.status_code == 200
    body1 = res1.json()
    body2 = res2.json()
    assert body1["ok"] is True
    assert body1["server_id"]
    assert body1["server_id"] == body2["server_id"]
    assert body1["auth_modes"] == ["token", "ecdsa_pop", "mtls"]
    assert "version" in body1
    # Zero sensitive user data
    for forbidden in ("drives", "devices", "profiles", "token", "signing_secret"):
        assert forbidden not in body1


def test_ecdsa_pop_registration_replay_tamper_and_revocation(isolated_env):
    local = isolated_env["local_client"]
    remote = isolated_env["remote_client"]
    drive = isolated_env["drive"]

    pair_res = local.post("/api/admin/devices/pair", json={"device_name": "Keystore Phone"})
    assert pair_res.status_code == 200, pair_res.text
    dev_id = pair_res.json()["device"]["id"]
    tok = pair_res.json()["token"]
    tok_hdr = {"X-API-Key": tok}

    priv, pub_pem = _generate_p256_keypair()

    # Register public key using paired device token
    reg_res = remote.post(
        "/api/auth/register-key",
        json={"public_key_pem": pub_pem},
        headers=tok_hdr,
    )
    assert reg_res.status_code == 200, reg_res.text
    reg_data = reg_res.json()
    assert reg_data["ok"] is True
    assert len(reg_data["key_fingerprint"]) == 64

    # Unsigned X-API-Key alone must now fail once require_signature == 1
    assert remote.get("/api/storage", headers=tok_hdr).status_code == 401

    # Valid signed GET request (with token AND pure PoP headers)
    sig_hdrs = _sign_request(priv, dev_id, "GET", "/api/storage")
    ok_with_tok = remote.get("/api/storage", headers={**tok_hdr, **sig_hdrs})
    assert ok_with_tok.status_code == 200, ok_with_tok.text

    sig_hdrs_pop = _sign_request(priv, dev_id, "GET", "/api/storage")
    ok_pure_pop = remote.get("/api/storage", headers=sig_hdrs_pop)
    assert ok_pure_pop.status_code == 200, ok_pure_pop.text

    # Replaying the exact same nonce -> 401
    assert remote.get("/api/storage", headers=sig_hdrs_pop).status_code == 401

    # Signed POST request with body tampering -> 401, authentic body -> 200
    mkdir_body = json.dumps({"drive": drive, "path": "", "name": "SignedFolder"}).encode("utf-8")
    post_hdrs = _sign_request(priv, dev_id, "POST", "/api/mkdir", mkdir_body)
    tampered_body = json.dumps({"drive": drive, "path": "", "name": "EvilFolder"}).encode("utf-8")
    assert (
        remote.post(
            "/api/mkdir",
            content=tampered_body,
            headers={"Content-Type": "application/json", **post_hdrs},
        ).status_code
        == 401
    )
    # Wrong path for the signature -> 401
    assert (
        remote.post(
            "/api/mkdir?extra=1",
            content=mkdir_body,
            headers={"Content-Type": "application/json", **post_hdrs},
        ).status_code
        == 401
    )
    ok_post = remote.post(
        "/api/mkdir",
        content=mkdir_body,
        headers={"Content-Type": "application/json", **post_hdrs},
    )
    assert ok_post.status_code == 200, ok_post.text

    # Expired timestamp (> 90s skew) -> 401
    old_hdrs = _sign_request(priv, dev_id, "GET", "/api/storage", ts=int(time.time()) - 120)
    assert remote.get("/api/storage", headers=old_hdrs).status_code == 401

    # Short-lived HMAC signed URL stays exempt even when strict_signed_auth is on
    cfg_mod.STRICT_SIGNED_AUTH = True
    sign_body = json.dumps({"path": "/api/storage", "ttl_seconds": 300}).encode("utf-8")
    sign_res = remote.post(
        "/api/auth/sign",
        content=sign_body,
        headers={
            "Content-Type": "application/json",
            **_sign_request(priv, dev_id, "POST", "/api/auth/sign", sign_body),
        },
    )
    assert sign_res.status_code == 200
    signed_q = sign_res.json()["query"]
    assert remote.get(f"/api/storage?{signed_q}").status_code == 200

    # Revoking device immediately rejects future signed requests
    assert local.post(f"/api/admin/devices/{dev_id}/revoke").status_code == 200
    fresh_after_revoke = _sign_request(priv, dev_id, "GET", "/api/storage")
    assert remote.get("/api/storage", headers=fresh_after_revoke).status_code == 401
    assert remote.get("/api/storage", headers={**tok_hdr, **fresh_after_revoke}).status_code == 401


def test_dual_endpoint_qr_and_client_cert_minting(isolated_env, tmp_path):
    local = isolated_env["local_client"]

    # Non-HTTPS remote_url must fail validation
    bad_net = local.patch("/api/admin/network", json={"remote_url": "http://insecure.example.com"})
    assert bad_net.status_code == 400

    ok_net = local.patch(
        "/api/admin/network",
        json={
            "remote_url": "https://nodecloud.example.com/",
            "strict_signed_auth": True,
            "mtls_enabled": False,
        },
    )
    assert ok_net.status_code == 200, ok_net.text
    assert ok_net.json()["remote_url"] == "https://nodecloud.example.com"
    assert ok_net.json()["strict_signed_auth"] is True

    pair_res = local.post("/api/admin/devices/pair", json={"device_name": "DualEndpointPhone"})
    assert pair_res.status_code == 200, pair_res.text
    dev_id = pair_res.json()["device"]["id"]
    qr = json.loads(pair_res.json()["qr_payload"])

    assert qr["server_id"]
    assert qr["local_url"].startswith("http://")
    assert qr["url"] == qr["local_url"]
    assert qr["remote_url"] == "https://nodecloud.example.com"
    assert "tls_fingerprint" in qr
    assert qr["token"] == pair_res.json()["token"]
    assert qr["profile_id"] == 1
    assert qr["profile_name"] == "Owner"

    # Optional client cert minting for TCP passthrough mTLS
    cert_bundle = issue_device_client_cert(
        dev_id,
        "DualEndpointPhone",
        ca_cert_path=tmp_path / "ca.crt",
        ca_key_path=tmp_path / "ca.key",
    )
    assert "BEGIN CERTIFICATE" in cert_bundle["cert_pem"]
    assert "BEGIN PRIVATE KEY" in cert_bundle["key_pem"]
    assert "BEGIN CERTIFICATE" in cert_bundle["ca_cert_pem"]

    with db_mod.get_db() as conn:
        row = conn.execute(
            "SELECT client_cert_serial FROM authorized_devices WHERE id = ?",
            (dev_id,),
        ).fetchone()
    assert row["client_cert_serial"] == cert_bundle["serial"]
