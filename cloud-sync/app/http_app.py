"""Thin stdlib HTTP adapter around Service.handle (http.server only)."""
from __future__ import annotations

import json
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

MAX_BODY = 2 * 1024 * 1024  # history batch: 100 items x ~20KB worst case


def make_handler(service):
    class Handler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"
        server_version = "WuglowSync/1.0"

        def log_message(self, fmt, *args):  # keep stdout clean; no body logging
            pass

        def _dispatch(self, method):
            parsed = urlparse(self.path)
            length = int(self.headers.get("Content-Length") or 0)
            if length > MAX_BODY:
                return self._send(413, {"error": {"code": "invalid_argument",
                                                  "message": "body too large",
                                                  "retryable": False}}, {})
            raw = self.rfile.read(length) if length else b""
            body = None
            if raw:
                try:
                    body = json.loads(raw.decode("utf-8"))
                except (ValueError, UnicodeDecodeError):
                    return self._send(400, {"error": {"code": "invalid_argument",
                                                      "message": "invalid JSON",
                                                      "retryable": False}}, {})
            headers = {k: v for k, v in self.headers.items()}
            status, payload, extra = service.handle(
                method, parsed.path, parse_qs(parsed.query), headers, body,
                client_ip=self.client_address[0])
            self._send(status, payload, extra)

        def _send(self, status, payload, extra):
            data = b"" if payload is None else json.dumps(
                payload, ensure_ascii=False).encode("utf-8")
            self.send_response(status)
            if payload is not None:
                self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Content-Length", str(len(data)))
            self.send_header("Cache-Control", "no-store")
            self.send_header("X-Content-Type-Options", "nosniff")
            # TLS is terminated by the platform/reverse proxy in production;
            # HSTS is sent unconditionally per contract (ignored over http).
            self.send_header("Strict-Transport-Security",
                             "max-age=31536000; includeSubDomains")
            for key, value in (extra or {}).items():
                self.send_header(key, value)
            self.end_headers()
            if data:
                self.wfile.write(data)

        do_GET = lambda self: self._dispatch("GET")
        do_POST = lambda self: self._dispatch("POST")
        do_PUT = lambda self: self._dispatch("PUT")
        do_DELETE = lambda self: self._dispatch("DELETE")
        do_PATCH = lambda self: self._dispatch("PATCH")

    return Handler


def make_server(service, host="127.0.0.1", port=8787):
    return ThreadingHTTPServer((host, port), make_handler(service))
