#!/usr/bin/env python3
"""Entry point. Local integration only -- see README before any deployment.

Env: HOST PORT STORE(memory|sqlite|cloudbase|supabase) SQLITE_PATH
     JWT_SECRET MAILER(outbox|console|smtp) DEV_OUTBOX AUTO_VERIFY_EMAIL
     LOGIN_LIMIT WRITE_LIMIT READ_LIMIT RESEND_LIMIT
"""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from app.http_app import make_server
from app.mailer import make_mailer
from app.service import Config, Service
from app.store import make_store


def env_bool(name):
    return os.environ.get(name, "").lower() in ("1", "true", "yes")


def main():
    secret = os.environ.get("JWT_SECRET", "")
    if not secret:
        secret = "dev-only-secret-change-me"
        print("WARNING: JWT_SECRET not set, using dev secret. "
              "Never run production like this.", file=sys.stderr)
    config = Config(
        jwt_secret=secret,
        auto_verify_email=env_bool("AUTO_VERIFY_EMAIL"),
        dev_outbox=env_bool("DEV_OUTBOX"),
        login_limit=int(os.environ.get("LOGIN_LIMIT", "5")),
        write_limit=int(os.environ.get("WRITE_LIMIT", "60")),
        read_limit=int(os.environ.get("READ_LIMIT", "120")),
        resend_limit=int(os.environ.get("RESEND_LIMIT", "3")),
    )
    if config.auto_verify_email:
        print("WARNING: AUTO_VERIFY_EMAIL on (local dev only).", file=sys.stderr)
    if config.dev_outbox:
        print("WARNING: DEV_OUTBOX on -- /v1/dev/outbox exposes mail tokens "
              "(local dev only).", file=sys.stderr)
    store = make_store(os.environ.get("STORE", "sqlite"),
                       os.environ.get("SQLITE_PATH", "wuglow-sync.db"))
    service = Service(store, make_mailer(os.environ.get("MAILER", "outbox")), config)
    host = os.environ.get("HOST", "127.0.0.1")
    port = int(os.environ.get("PORT", "8787"))
    server = make_server(service, host, port)
    print(f"Wuglow cloud-sync listening on http://{host}:{port}/v1 "
          f"(store={os.environ.get('STORE', 'sqlite')})", flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        store.close()


if __name__ == "__main__":
    main()
