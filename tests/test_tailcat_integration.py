import base64
import json

from backend.core import auth as auth_mod
from backend.routers.admin import encode_pairing_token


def test_nc1_pairing_contains_tailcat_without_legacy_json_exposure(isolated_env, monkeypatch):
    address = "tc" + "A" * 44
    from backend.services import tunnel as tunnel_mod

    monkeypatch.setattr(tunnel_mod.tunnel_manager, "pairing_tailcat_address", lambda: address)
    response = isolated_env["local_client"].post(
        "/api/admin/devices/pair",
        json={"device_name": "TailcatPhone", "host_ip": "127.0.0.1"},
    )
    assert response.status_code == 200
    data = response.json()
    assert address not in data["qr_payload"]
    encoded = data["pairing_token"][4:]
    decoded = json.loads(base64.urlsafe_b64decode(encoded + "=" * (-len(encoded) % 4)))
    assert decoded["tc"] == address
    assert decoded["di"] == data["device"]["id"]
    assert address not in json.dumps(data["device"])


def test_pairing_encoder_keeps_old_tokens_and_tailcat_is_redacted():
    base = {"server_id": "sid", "token": "secret", "local_url": "http://127.0.0.1:8000"}
    legacy = encode_pairing_token(base)
    old_body = legacy[4:]
    old_data = json.loads(base64.urlsafe_b64decode(old_body + "=" * (-len(old_body) % 4)))
    assert old_data["v"] == 1
    assert "tc" not in old_data
    assert "di" not in old_data

    address = "tc" + "b" * 48
    newer = encode_pairing_token({**base, "tc": address})
    body = newer[4:]
    data = json.loads(base64.urlsafe_b64decode(body + "=" * (-len(body) % 4)))
    assert data["tc"] == address
    assert address not in auth_mod.redact_secret_text(f"tailcat ready {address}")


def test_tailcat_identity_uses_protected_secret_store(isolated_env):
    address = "tc" + "C" * 44
    auth_mod.set_tailcat_identity("nodekey:private-test", "privkey:psk-test", address)
    private_key, psk, stored_address = auth_mod.get_tailcat_identity()
    assert (private_key, psk, stored_address) == (
        "nodekey:private-test", "privkey:psk-test", address
    )
    disk = json.loads(auth_mod.SECRET_PATH.read_text(encoding="utf-8"))
    if auth_mod.sys.platform == "win32" and auth_mod.os.environ.get("SERVER_DISABLE_DPAPI") != "1":
        assert str(disk["tailcat_private_key"]).startswith("dpapi:")
        assert str(disk["tailcat_preshared_key"]).startswith("dpapi:")
        assert str(disk["tailcat_address"]).startswith("dpapi:")
    else:
        assert auth_mod.SECRET_PATH.stat().st_mode & 0o777 == 0o600
    auth_mod.set_tailcat_identity("", "", "")
    assert auth_mod.get_tailcat_identity() == ("", "", "")
