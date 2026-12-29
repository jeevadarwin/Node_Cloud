import hashlib
import socket
import ssl
import threading
import time
from pathlib import Path

import httpx
import uvicorn

from backend.app import app
from backend.core.tls import ensure_tls_certificate, get_cert_info


def _find_free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return int(s.getsockname()[1])


def test_self_signed_cert_generation_and_fingerprint(tmp_path: Path):
    cert_path = tmp_path / "certs" / "server.crt"
    key_path = tmp_path / "certs" / "server.key"

    info1 = ensure_tls_certificate(cert_path=cert_path, key_path=key_path)
    assert cert_path.exists()
    assert key_path.exists()
    assert info1["regenerated"] is True
    assert "DNS:localhost" in info1["sans"]
    assert "IP:127.0.0.1" in info1["sans"]
    assert len(info1["cert_sha256"]) == 64
    assert info1["cert_sha256"] == info1["cert_sha256"].upper()

    # Re-calling without force_regenerate returns identical fingerprint deterministically
    info2 = ensure_tls_certificate(cert_path=cert_path, key_path=key_path)
    assert info2["regenerated"] is False
    assert info2["cert_sha256"] == info1["cert_sha256"]

    parsed = get_cert_info(cert_path)
    assert parsed is not None
    assert parsed["cert_sha256"] == info1["cert_sha256"]

    # Force regenerate issues a new cert
    info3 = ensure_tls_certificate(cert_path=cert_path, key_path=key_path, force_regenerate=True)
    assert info3["regenerated"] is True
    assert info3["cert_sha256"] != info1["cert_sha256"]


def test_uvicorn_serves_https_with_generated_cert(tmp_path: Path, isolated_env):
    cert_path = tmp_path / "certs" / "server.crt"
    key_path = tmp_path / "certs" / "server.key"
    info = ensure_tls_certificate(cert_path=cert_path, key_path=key_path)

    port = _find_free_port()
    config = uvicorn.Config(
        app,
        host="127.0.0.1",
        port=port,
        ssl_certfile=str(cert_path),
        ssl_keyfile=str(key_path),
        log_config=None,
        access_log=False,
    )
    server = uvicorn.Server(config)
    server.install_signal_handlers = lambda: None  # type: ignore[method-assign]

    t = threading.Thread(target=server.run, daemon=True)
    t.start()
    try:
        deadline = time.monotonic() + 8.0
        while not server.started and time.monotonic() < deadline:
            time.sleep(0.05)
        assert server.started

        with httpx.Client(verify=str(cert_path), timeout=5.0) as client:
            res = client.get(f"https://127.0.0.1:{port}/api/ping")
            assert res.status_code == 200
            assert res.json()["ok"] is True

        # Verify peer DER certificate SHA-256 matches expected fingerprint
        ctx = ssl.create_default_context(cafile=str(cert_path))
        with socket.create_connection(("127.0.0.1", port), timeout=5.0) as sock:
            with ctx.wrap_socket(sock, server_hostname="localhost") as ssock:
                der = ssock.getpeercert(binary_form=True)
                assert der is not None
                peer_sha = hashlib.sha256(der).hexdigest().upper()
                assert peer_sha == info["cert_sha256"]
    finally:
        server.should_exit = True
        t.join(timeout=5.0)
