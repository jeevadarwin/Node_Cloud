import ssl
import sys

from backend.core.config import MTLS_ENABLED, SERVER_HOST, SERVER_LOG_PATH, SERVER_PORT, TLS_ENABLED
from backend.core.single_instance import SERVER_MUTEX_NAME, NamedMutex, is_port_in_use

if __name__ == "__main__":
    if sys.stdout is None or sys.stderr is None:
        log_file = open(SERVER_LOG_PATH, "a", encoding="utf-8")
        if sys.stdout is None:
            sys.stdout = log_file
        if sys.stderr is None:
            sys.stderr = log_file

    server_mutex = NamedMutex(SERVER_MUTEX_NAME)
    if not server_mutex.acquire():
        print(f"[INFO] Node Cloud server is already running (mutex '{SERVER_MUTEX_NAME}' held). Exiting.")
        sys.exit(0)

    try:
        if is_port_in_use(SERVER_PORT):
            print(f"[ERROR] Port {SERVER_PORT} is already in use. Exiting without starting duplicate server.")
            sys.exit(1)

        import uvicorn

        from backend.app import app
        from backend.core.auth import install_log_redaction

        install_log_redaction()
        uvicorn_kwargs = {"host": SERVER_HOST, "port": SERVER_PORT}
        if TLS_ENABLED:
            from backend.core.tls import ensure_local_ca, ensure_tls_certificate

            tls_info = ensure_tls_certificate()
            uvicorn_kwargs["ssl_certfile"] = tls_info["cert_path"]
            uvicorn_kwargs["ssl_keyfile"] = tls_info["key_path"]
            if MTLS_ENABLED:
                ca_info = ensure_local_ca()
                uvicorn_kwargs["ssl_ca_certs"] = ca_info["ca_cert_path"]
                uvicorn_kwargs["ssl_cert_reqs"] = ssl.CERT_REQUIRED
            print(f"[INFO] TLS enabled (SHA-256: {tls_info['cert_sha256']})")
        uvicorn.run(app, **uvicorn_kwargs)
    finally:
        server_mutex.release()
