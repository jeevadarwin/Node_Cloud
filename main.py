import ssl
import sys
import threading

from backend.core.config import MTLS_ENABLED, SERVER_HOST, SERVER_LOG_PATH, SERVER_PORT, TLS_ENABLED, set_live_tls_enabled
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

        from backend.app import app, install_windows_disconnect_noise_filter
        from backend.core.auth import install_log_redaction

        install_log_redaction()
        install_windows_disconnect_noise_filter()
        set_live_tls_enabled(TLS_ENABLED)
        uvicorn_kwargs = {
            "host": SERVER_HOST,
            "port": SERVER_PORT,
            "timeout_keep_alive": 45,
            "timeout_graceful_shutdown": 1,
        }
        if TLS_ENABLED:
            from backend.core.tls import ensure_local_ca, ensure_tls_certificate

            tls_info = ensure_tls_certificate()
            uvicorn_kwargs["ssl_certfile"] = tls_info["cert_path"]
            uvicorn_kwargs["ssl_keyfile"] = tls_info["key_path"]
            if MTLS_ENABLED:
                ca_info = ensure_local_ca()
                uvicorn_kwargs["ssl_ca_certs"] = ca_info["ca_cert_path"]
                # Keep handshake verification optional so newly paired devices
                # can enroll their client certificate without deadlocking.
                uvicorn_kwargs["ssl_cert_reqs"] = ssl.CERT_OPTIONAL
            print(f"[INFO] TLS enabled (SHA-256: {tls_info['cert_sha256']})")

            # Keep the network-facing listener protected by TLS/mTLS, while
            # giving the machine hosting Node Cloud a browser-friendly admin
            # URL that does not trigger warnings for the project's
            # self-signed development certificate. This listener is strictly
            # loopback-only and cannot be reached from the LAN.
            local_admin_port = SERVER_PORT + 1
            if is_port_in_use(local_admin_port):
                print(
                    "[WARN] Local HTTP admin listener was not started because "
                    f"port {local_admin_port} is already in use."
                )
            else:
                def serve_local_admin() -> None:
                    try:
                        uvicorn.run(
                            app,
                            host="127.0.0.1",
                            port=local_admin_port,
                            timeout_keep_alive=45,
                            timeout_graceful_shutdown=1,
                        )
                    except Exception as exc:
                        print(f"[WARN] Local HTTP admin listener stopped: {exc}")

                threading.Thread(
                    target=serve_local_admin,
                    name="node-cloud-local-admin",
                    daemon=True,
                ).start()
                print(
                    "[INFO] Local admin (HTTP, loopback only): "
                    f"http://127.0.0.1:{local_admin_port}/admin"
                )
        uvicorn.run(app, **uvicorn_kwargs)
    finally:
        server_mutex.release()
