"""Wuglow cloud-sync V1 service layer (contract: docs/cloud-sync/openapi.yaml).

Platform-agnostic: routing, auth, LWW, cursor, tombstone, idempotency,
rate limiting and the unified error shape live here; persistence and mail
are adapters (store.py / mailer.py). Server time is the only ordering
authority: updated_at/server_updated_at are always server-generated and
client_*_at fields are accepted for reference only.
"""
from __future__ import annotations

import base64
import hashlib
import hmac
import json
import re
import secrets
import threading
import time
import uuid
from dataclasses import dataclass, field
from datetime import datetime, timedelta, timezone

VERSION = "1.0.0"
EMAIL_RE = re.compile(r"^[^@\s]+@[^@\s]+\.[^@\s]+$")


class ApiError(Exception):
    def __init__(self, status: int, code: str, message: str, retryable: bool = False):
        super().__init__(message)
        self.status, self.code, self.message, self.retryable = status, code, message, retryable

    def body(self):
        return {"error": {"code": self.code, "message": self.message, "retryable": self.retryable}}


def err_invalid(msg="invalid argument"): return ApiError(400, "invalid_argument", msg)
def err_unauth(msg="unauthorized"): return ApiError(401, "unauthorized", msg)
def err_not_found(msg="not found"): return ApiError(404, "not_found", msg)


@dataclass
class Config:
    jwt_secret: str = "dev-only-secret-change-me"
    access_ttl: int = 900                 # 15 min
    refresh_ttl: int = 30 * 24 * 3600     # 30 days, rotating
    verify_ttl: int = 24 * 3600
    reset_ttl: int = 3600
    idempotency_ttl: int = 24 * 3600
    tombstone_days: int = 90
    login_limit: int = 5                  # per minute per IP+email
    write_limit: int = 60                 # per minute per user
    read_limit: int = 120                 # per minute per user
    resend_limit: int = 3                 # per minute per user
    auto_verify_email: bool = False       # local dev only, never production
    dev_outbox: bool = False              # expose GET /dev/outbox (local only)
    now_fn: object = field(default=time.time)  # epoch seconds, injectable


def iso(epoch: float) -> str:
    dt = datetime.fromtimestamp(epoch, tz=timezone.utc)
    return dt.strftime("%Y-%m-%dT%H:%M:%S.") + f"{dt.microsecond // 1000:03d}Z"


def parse_iso(value):
    """Parse an ISO-8601 datetime to epoch seconds, or None."""
    if not isinstance(value, str):
        return None
    try:
        dt = datetime.fromisoformat(value.replace("Z", "+00:00"))
    except ValueError:
        return None
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=timezone.utc)
    return dt.timestamp()


def _b64url(raw: bytes) -> str:
    return base64.urlsafe_b64encode(raw).rstrip(b"=").decode()


def _b64url_decode(text: str) -> bytes:
    return base64.urlsafe_b64decode(text + "=" * (-len(text) % 4))


def hash_password(password: str) -> str:
    salt = secrets.token_bytes(16)
    digest = hashlib.pbkdf2_hmac("sha256", password.encode(), salt, 200_000)
    return f"pbkdf2$200000${_b64url(salt)}${_b64url(digest)}"


def check_password(password: str, stored: str) -> bool:
    try:
        _, iterations, salt, digest = stored.split("$")
        calc = hashlib.pbkdf2_hmac("sha256", password.encode(),
                                    _b64url_decode(salt), int(iterations))
        return hmac.compare_digest(_b64url(calc), digest)
    except (ValueError, TypeError):
        return False


def token_hash(token: str) -> str:
    return hashlib.sha256(token.encode()).hexdigest()


class RateLimiter:
    """Fixed-window limiter. In-memory: production needs a shared store
    (platform KV / DB) behind this same check() shape."""

    def __init__(self, now_fn):
        self._now = now_fn
        self._lock = threading.Lock()
        self._buckets: dict = {}

    def check(self, key: str, limit: int, window: int = 60):
        now = self._now()
        window_start = int(now // window) * window
        with self._lock:
            bucket = self._buckets.get(key)
            if not bucket or bucket[0] != window_start:
                bucket = [window_start, 0]
                self._buckets[key] = bucket
            bucket[1] += 1
            count = bucket[1]
            if len(self._buckets) > 10000:  # opportunistic cleanup
                self._buckets = {k: v for k, v in self._buckets.items()
                                 if v[0] == window_start}
        reset = window_start + window
        allowed = count <= limit
        return {
            "allowed": allowed, "limit": limit,
            "remaining": max(0, limit - count), "reset": reset,
            "retry_after": max(1, int(reset - now + 0.999)) if not allowed else 0,
        }


class Service:
    def __init__(self, store, mailer, config: Config | None = None):
        self.store = store
        self.mailer = mailer
        self.cfg = config or Config()
        self.limiter = RateLimiter(self.cfg.now_fn)
        self._lock = threading.RLock()   # serializes writes: idempotency+LWW atomicity
        self._last_tick = 0.0

    # -- time ------------------------------------------------------------
    def _now(self) -> float:
        return float(self.cfg.now_fn())

    def _tick_iso(self) -> str:
        """Strictly increasing server timestamp (ms resolution). Guarantees
        cursor order and LWW-by-arrival even within the same millisecond."""
        now = max(self._now(), self._last_tick + 0.001)
        self._last_tick = now
        return iso(now)

    # -- JWT -------------------------------------------------------------
    def _issue_access(self, user: dict) -> str:
        now = int(self._now())
        header = {"alg": "HS256", "typ": "JWT"}
        payload = {"sub": user["id"], "iat": now, "exp": now + self.cfg.access_ttl,
                   "jti": uuid.uuid4().hex}
        signing = f"{_b64url(json.dumps(header).encode())}.{_b64url(json.dumps(payload).encode())}"
        sig = hmac.new(self.cfg.jwt_secret.encode(), signing.encode(), hashlib.sha256).digest()
        return f"{signing}.{_b64url(sig)}"

    def _verify_access(self, token: str) -> dict:
        try:
            head, payload, sig = token.split(".")
            signing = f"{head}.{payload}"
            expect = hmac.new(self.cfg.jwt_secret.encode(), signing.encode(), hashlib.sha256).digest()
            if not hmac.compare_digest(_b64url(expect), sig):
                raise err_unauth("invalid access token")
            claims = json.loads(_b64url_decode(payload))
        except ApiError:
            raise
        except Exception:
            raise err_unauth("invalid access token")
        if not isinstance(claims, dict) or not claims.get("sub"):
            raise err_unauth("invalid access token")
        if claims.get("exp", 0) <= self._now():
            raise err_unauth("access token expired")
        return claims

    def _issue_tokens(self, user: dict):
        refresh = secrets.token_urlsafe(32)
        self.store.put_refresh(token_hash(refresh), user["id"],
                               iso(self._now() + self.cfg.refresh_ttl))
        return 200, {
            "access_token": self._issue_access(user),
            "refresh_token": refresh,
            "token_type": "Bearer",
            "expires_in": self.cfg.access_ttl,
            "user_id": user["id"],
            "email_verified": bool(user["email_verified"]),
        }

    # -- validation helpers ------------------------------------------------
    @staticmethod
    def _body_dict(body, required=True):
        if body is None:
            if required:
                raise err_invalid("JSON body required")
            return {}
        if not isinstance(body, dict):
            raise err_invalid("JSON body must be an object")
        return body

    @staticmethod
    def _email(body) -> str:
        email = body.get("email")
        if not isinstance(email, str) or len(email) > 254 or not EMAIL_RE.match(email.strip()):
            raise err_invalid("valid email required")
        return email.strip().lower()

    @staticmethod
    def _password(body, field_name="password") -> str:
        pw = body.get(field_name)
        if not isinstance(pw, str) or not (8 <= len(pw) <= 128):
            raise err_invalid(f"{field_name} must be 8-128 characters")
        return pw

    @staticmethod
    def _device(headers, fallback=None):
        device = headers.get("x-device-id") or fallback or "default"
        return str(device)[:128]

    def _send_auth_mail(self, user: dict, purpose: str):
        ttl = self.cfg.verify_ttl if purpose == "verify" else self.cfg.reset_ttl
        token = secrets.token_urlsafe(32)
        self.store.delete_auth_tokens(user["id"], purpose)
        self.store.put_auth_token(token_hash(token), user["id"], purpose,
                                  iso(self._now() + ttl))
        if purpose == "verify":
            subject = "Verify your Wuglow email"
            body = ("Welcome to Wuglow cloud sync.\n"
                    f"Verification token: {token}\n"
                    "Submit it to POST /v1/auth/email/verify within 24 hours.")
        else:
            subject = "Reset your Wuglow password"
            body = ("A password reset was requested for this email.\n"
                    f"Reset token: {token}\n"
                    "Submit it to POST /v1/auth/password/reset/confirm within 1 hour. "
                    "If you did not request this, ignore this mail.")
        self.mailer.send(user["email"], subject, body)

    # -- routing -----------------------------------------------------------
    # (method, path pattern, handler, auth, verified_required, rate_kind)
    ROUTES = [
        ("GET", "/health", "_health", False, False, None),
        ("POST", "/auth/register", "_register", False, False, "auth"),
        ("POST", "/auth/login", "_login", False, False, "auth"),
        ("POST", "/auth/refresh", "_refresh", False, False, "auth_token"),
        ("POST", "/auth/logout", "_logout", True, False, "write"),
        ("GET", "/auth/me", "_me", True, False, "read"),
        ("POST", "/auth/email/verify/resend", "_resend_verify", True, False, "resend"),
        ("POST", "/auth/email/verify", "_verify_email", False, False, "auth_token"),
        ("POST", "/auth/password/reset/request", "_reset_request", False, False, "auth"),
        ("POST", "/auth/password/reset/confirm", "_reset_confirm", False, False, "auth_token"),
        ("GET", "/settings", "_get_settings", True, True, "read"),
        ("PUT", "/settings", "_put_settings", True, True, "write"),
        ("POST", "/history/batch", "_history_batch", True, True, "write"),
        ("GET", "/history", "_get_history", True, True, "read"),
        ("DELETE", "/history/{id}", "_delete_history", True, True, "write"),
        ("GET", "/sync/state", "_sync_state", True, True, "read"),
        ("GET", "/account/export", "_export", True, False, "read"),
        ("DELETE", "/account", "_delete_account", True, False, "write"),
        ("GET", "/dev/outbox", "_dev_outbox", False, False, None),
    ]

    def handle(self, method: str, path: str, query: dict, headers: dict,
               body, client_ip: str = "127.0.0.1"):
        """Returns (status, body_or_None, extra_headers)."""
        with self._lock:
            try:
                return self._handle(method.upper(), path, query or {},
                                    {k.lower(): v for k, v in (headers or {}).items()},
                                    body, client_ip)
            except ApiError as exc:
                return exc.status, exc.body(), getattr(exc, "headers", {})
            except Exception:  # never leak internals
                exc = ApiError(500, "internal", "internal error", retryable=True)
                return exc.status, exc.body(), {}

    def _match(self, method, path):
        path_known = False
        for m, pattern, handler, auth, verified, rate in self.ROUTES:
            params = {}
            if "{id}" in pattern:
                prefix = pattern.split("{id}")[0]
                if path.startswith(prefix) and "/" not in path[len(prefix):] and path[len(prefix):]:
                    params["id"] = path[len(prefix):]
                else:
                    continue
            elif path != pattern:
                continue
            path_known = True
            if m == method:
                return handler, auth, verified, rate, params
        if path_known:
            raise ApiError(405, "invalid_argument", "method not allowed")
        raise err_not_found("route not found")

    def _handle(self, method, path, query, headers, body, client_ip):
        if path == "/v1":
            path = "/"
        elif path.startswith("/v1/"):
            path = path[3:]
        if len(path) > 1 and path.endswith("/"):
            path = path.rstrip("/")
        handler_name, need_auth, need_verified, rate_kind, params = self._match(method, path)
        if handler_name == "_dev_outbox" and not self.cfg.dev_outbox:
            raise err_not_found("route not found")
        self._purge()

        is_write = method in ("POST", "PUT", "DELETE")
        idem_key = None
        if is_write:
            idem_key = headers.get("idempotency-key")
            if not idem_key:
                raise err_invalid("Idempotency-Key header required")
            try:
                uuid.UUID(str(idem_key))
            except (ValueError, TypeError):
                raise err_invalid("Idempotency-Key must be a UUID")

        claims, user = None, None
        if need_auth:
            authz = headers.get("authorization", "")
            if not authz.lower().startswith("bearer ") or not authz[7:].strip():
                raise err_unauth("bearer token required")
            claims = self._verify_access(authz[7:].strip())
            user = self.store.get_user_by_id(claims["sub"])
            if user is None:
                # Replay of a completed DELETE /account: the user is gone but
                # the stored idempotent result is still authoritative.
                if handler_name == "_delete_account" and idem_key:
                    replay = self._idempotency_lookup(claims["sub"], idem_key, method, path, body)
                    if replay:
                        return replay[0], replay[1], {}
                raise err_unauth("user not found")
            if need_verified and not user["email_verified"]:
                raise ApiError(403, "email_not_verified", "email not verified")

        # Idempotency: replay returns the stored result without re-executing
        # (and without consuming rate-limit budget -- safe client retries).
        scope = None
        if is_write:
            scope = self._idem_scope(user, body)
            replay = self._idempotency_lookup(scope, idem_key, method, path, body)
            if replay:
                return replay[0], replay[1], {}

        rate_headers = {}
        if rate_kind:
            key, limit = self._rate_key(rate_kind, handler_name, user, body, client_ip)
            result = self.limiter.check(key, limit)
            rate_headers = {
                "X-RateLimit-Limit": str(result["limit"]),
                "X-RateLimit-Remaining": str(result["remaining"]),
                "X-RateLimit-Reset": str(result["reset"]),
            }
            if not result["allowed"]:
                exc = ApiError(429, "rate_limited", "too many requests", retryable=True)
                exc.headers = {**rate_headers, "Retry-After": str(result["retry_after"])}
                raise exc

        ctx = {"query": query, "headers": headers, "body": body, "user": user,
               "claims": claims, "params": params, "client_ip": client_ip}
        try:
            status, response = getattr(self, handler_name)(ctx)
        except ApiError as exc:
            exc.headers = {**rate_headers, **getattr(exc, "headers", {})}
            raise

        if is_write and 200 <= status < 300:
            # Only successes are stored: a failed attempt may be retried with
            # the same key after fixing the request. Stored bodies for
            # login/refresh contain tokens -- production adapters must
            # encrypt idempotency records at rest (see README).
            self.store.put_idempotency(scope, idem_key, {
                "fingerprint": self._fingerprint(method, path, body),
                "status": status, "body": response,
                "created_at": iso(self._now()),
            })
        return status, response, rate_headers

    def _purge(self):
        now = self._now()
        self.store.purge_expired(
            iso(now),
            iso(now - self.cfg.tombstone_days * 86400),
            iso(now - self.cfg.idempotency_ttl))

    @staticmethod
    def _fingerprint(method, path, body):
        canonical = json.dumps(body, sort_keys=True, ensure_ascii=False, default=str)
        return hashlib.sha256(f"{method} {path}\n{canonical}".encode()).hexdigest()

    def _idem_scope(self, user, body):
        if user:
            return user["id"]
        if isinstance(body, dict):
            if isinstance(body.get("email"), str):
                return "email:" + body["email"].strip().lower()
            for field_name in ("refresh_token", "token"):
                if isinstance(body.get(field_name), str):
                    return "token:" + token_hash(body[field_name])
        return "anonymous"

    def _idempotency_lookup(self, scope, key, method, path, body):
        record = self.store.get_idempotency(scope, key)
        if not record:
            return None
        if record["created_at"] < iso(self._now() - self.cfg.idempotency_ttl):
            return None  # expired; purge will remove it
        # Contract: same key within 24h returns the same result without
        # re-executing (docs curl-tests.sh replays with a slightly different
        # body and expects the original result). The fingerprint is stored
        # for audit only. Keys must be unguessable UUIDs; scope is per
        # user (or per email/token before auth).
        return record["status"], record["body"]

    def _rate_key(self, kind, handler_name, user, body, client_ip):
        if kind == "auth":
            # Per-endpoint buckets: register must not eat the login budget.
            email = body.get("email", "") if isinstance(body, dict) else ""
            return (f"auth:{handler_name}:{client_ip}:{str(email).strip().lower()}",
                    self.cfg.login_limit)
        if kind == "auth_token":
            return f"authtoken:{handler_name}:{client_ip}", max(self.cfg.login_limit * 4, 20)
        if kind == "resend":
            return f"resend:{user['id']}", self.cfg.resend_limit
        if kind == "write":
            return f"write:{user['id']}", self.cfg.write_limit
        return f"read:{user['id']}", self.cfg.read_limit

    # -- system / dev --------------------------------------------------------
    def _health(self, ctx):
        return 200, {"status": "ok", "version": VERSION, "time": iso(self._now())}

    def _dev_outbox(self, ctx):
        # Local integration only; disabled unless DEV_OUTBOX=1. Never enable
        # in production: it exposes verification/reset tokens.
        email = (ctx["query"].get("email") or [""])[0].strip().lower()
        messages = []
        if hasattr(self.mailer, "for_recipient"):
            messages = self.mailer.for_recipient(email) if email else list(self.mailer.messages)
        return 200, {"messages": messages}

    # -- auth ----------------------------------------------------------------
    def _register(self, ctx):
        body = self._body_dict(ctx["body"])
        email = self._email(body)
        password = self._password(body)
        user = {
            "id": str(uuid.uuid4()), "email": email,
            "password_hash": hash_password(password),
            "email_verified": bool(self.cfg.auto_verify_email),
            "created_at": self._tick_iso(),
        }
        if not self.store.create_user(user):
            raise ApiError(409, "conflict", "email already registered")
        if not user["email_verified"]:
            self._send_auth_mail(user, "verify")
        return 201, {"user_id": user["id"], "email": email,
                     "email_verified": user["email_verified"]}

    def _login(self, ctx):
        body = self._body_dict(ctx["body"])
        email = self._email(body)
        password = body.get("password")
        if not isinstance(password, str) or not password:
            raise err_invalid("password required")
        user = self.store.get_user_by_email(email)
        # Generic failure: never reveal whether the email exists.
        if not user or not check_password(password, user["password_hash"]):
            raise err_unauth("invalid email or password")
        return self._issue_tokens(user)

    def _refresh(self, ctx):
        body = self._body_dict(ctx["body"])
        token = body.get("refresh_token")
        if not isinstance(token, str) or not token:
            raise err_invalid("refresh_token required")
        record = self.store.get_refresh(token_hash(token))
        if not record or record["expires_at"] <= iso(self._now()):
            raise err_unauth("invalid refresh token")
        if record["revoked"]:
            # Reuse of a rotated/revoked token: treat as theft, kill all.
            self.store.revoke_all_refresh(record["user_id"])
            raise err_unauth("refresh token revoked")
        user = self.store.get_user_by_id(record["user_id"])
        if not user:
            raise err_unauth("invalid refresh token")
        self.store.revoke_refresh(token_hash(token))  # rotation
        return self._issue_tokens(user)

    def _logout(self, ctx):
        body = self._body_dict(ctx["body"], required=False)
        token = body.get("refresh_token")
        if isinstance(token, str) and token:
            record = self.store.get_refresh(token_hash(token))
            if record and record["user_id"] == ctx["user"]["id"]:
                self.store.revoke_refresh(token_hash(token))
        # Access token is short-lived and expires on its own (contract:
        # logout revokes refresh).
        return 204, None

    def _me_body(self, ctx):
        user = ctx["user"]
        body = {"user_id": user["id"], "email": user["email"],
                "email_verified": bool(user["email_verified"]), "token_valid": True}
        if ctx.get("claims", {}).get("exp"):
            body["token_expires_at"] = iso(ctx["claims"]["exp"])
        return body

    def _me(self, ctx):
        return 200, self._me_body(ctx)

    def _resend_verify(self, ctx):
        user = ctx["user"]
        if user["email_verified"]:
            return 202, {"message": "email already verified"}
        self._send_auth_mail(user, "verify")
        return 202, {"message": "verification email sent"}

    def _verify_email(self, ctx):
        """Extension beyond openapi.yaml (which only defines resend; hosted
        Auth would own the link). Needed for a self-hosted local backend --
        proposed contract addition, see README."""
        body = self._body_dict(ctx["body"])
        token = body.get("token")
        if not isinstance(token, str) or not token:
            raise err_invalid("token required")
        user_id = self.store.consume_auth_token(token_hash(token), "verify", iso(self._now()))
        if not user_id or not self.store.get_user_by_id(user_id):
            raise err_unauth("invalid or expired verification token")
        self.store.update_user(user_id, {"email_verified": True})
        return 200, {"message": "email verified", "email_verified": True}

    def _reset_request(self, ctx):
        body = self._body_dict(ctx["body"])
        email = self._email(body)
        user = self.store.get_user_by_email(email)
        if user:
            self._send_auth_mail(user, "reset")
        # Always 202: never reveal whether the email exists.
        return 202, {"message": "if the email exists, a reset mail has been sent"}

    def _reset_confirm(self, ctx):
        body = self._body_dict(ctx["body"])
        token = body.get("token")
        if not isinstance(token, str) or not token:
            raise err_invalid("token required")
        password = self._password(body, "new_password")
        user_id = self.store.consume_auth_token(token_hash(token), "reset", iso(self._now()))
        if not user_id or not self.store.get_user_by_id(user_id):
            raise err_unauth("invalid or expired reset token")
        # Reset via mailbox proves ownership: also marks email verified.
        self.store.update_user(user_id, {"password_hash": hash_password(password),
                                         "email_verified": True})
        self.store.revoke_all_refresh(user_id)
        return 204, None

    # -- settings --------------------------------------------------------------
    def _settings_response(self, user_id):
        return {"items": self.store.list_settings(user_id), "server_time": iso(self._now())}

    def _get_settings(self, ctx):
        user = ctx["user"]
        self.store.touch_sync_state(user["id"], self._device(ctx["headers"]),
                                    "last_pull_at", self._tick_iso())
        return 200, self._settings_response(user["id"])

    def _put_settings(self, ctx):
        body = self._body_dict(ctx["body"])
        items = body.get("items")
        if not isinstance(items, list) or not (1 <= len(items) <= 100):
            raise err_invalid("items must be an array of 1-100")
        device = self._device(ctx["headers"])
        # Validate everything first: batch is all-or-nothing (no per-item
        # result in the contract for settings).
        prepared = []
        for item in items:
            if not isinstance(item, dict):
                raise err_invalid("each item must be an object")
            key = item.get("setting_key")
            if not isinstance(key, str) or not key or len(key) > 128:
                raise err_invalid("setting_key must be 1-128 characters")
            if "setting_value" not in item:
                raise err_invalid("setting_value required")
            if len(json.dumps(item["setting_value"], ensure_ascii=False)) > 65536:
                raise err_invalid("setting_value too large")
            if "client_updated_at" in item and item["client_updated_at"] is not None \
                    and parse_iso(item["client_updated_at"]) is None:
                raise err_invalid("client_updated_at must be ISO-8601")
            prepared.append((key, item["setting_value"]))
        # LWW by server time: arrival order decides, client clock is ignored.
        # Duplicate keys in one batch: last occurrence wins.
        user = ctx["user"]
        for key, value in prepared:
            ts = self._tick_iso()
            self.store.upsert_setting(user["id"], {
                "setting_key": key, "setting_value": value,
                "updated_at": ts, "server_updated_at": ts, "device_id": device,
            })
        self.store.touch_sync_state(user["id"], device, "last_push_at", self._tick_iso())
        wanted = {k for k, _ in prepared}
        result = [i for i in self.store.list_settings(user["id"])
                  if i["setting_key"] in wanted]
        return 200, {"items": result, "server_time": iso(self._now())}

    # -- history ---------------------------------------------------------------
    _HISTORY_CONTENT = ("source_text", "translated_text", "source_lang",
                        "target_lang", "app_context")

    def _validate_history_item(self, item):
        """Returns (normalized_item, None) or (None, error_message).
        Field whitelist: context_text and any unknown field are dropped here
        and therefore never stored or returned."""
        if not isinstance(item, dict):
            return None, "item must be an object"
        try:
            item_id = str(uuid.UUID(str(item.get("id"))))
        except (ValueError, TypeError, AttributeError):
            return None, "id must be a UUID"
        for field_name, max_len in (("source_text", 10000), ("translated_text", 10000),
                                    ("source_lang", 16), ("target_lang", 16)):
            value = item.get(field_name)
            if not isinstance(value, str) or not value or len(value) > max_len:
                return None, f"{field_name} must be 1-{max_len} characters"
        app_context = item.get("app_context")
        if app_context is not None and (not isinstance(app_context, str) or len(app_context) > 128):
            return None, "app_context must be a string of at most 128 characters"
        device_id = item.get("device_id")
        if not isinstance(device_id, str) or not device_id or len(device_id) > 128:
            return None, "device_id required (1-128 characters)"
        created_epoch = parse_iso(item.get("client_created_at"))
        if created_epoch is None:
            return None, "client_created_at must be ISO-8601"
        if "client_updated_at" in item and item["client_updated_at"] is not None \
                and parse_iso(item["client_updated_at"]) is None:
            return None, "client_updated_at must be ISO-8601"
        return {
            "id": item_id,
            "source_text": item["source_text"],
            "translated_text": item["translated_text"],
            "source_lang": item["source_lang"],
            "target_lang": item["target_lang"],
            "app_context": app_context,
            "created_at": iso(created_epoch),
            "device_id": device_id,
        }, None

    def _history_batch(self, ctx):
        body = self._body_dict(ctx["body"])
        items = body.get("items")
        if not isinstance(items, list) or not (1 <= len(items) <= 100):
            raise err_invalid("items must be an array of 1-100")
        user = ctx["user"]
        results = []
        for raw in items:
            normalized, error = self._validate_history_item(raw)
            if error:
                raw_id = raw.get("id") if isinstance(raw, dict) else None
                results.append({
                    "id": raw_id if isinstance(raw_id, str) and raw_id
                          else "00000000-0000-0000-0000-000000000000",
                    "status": "rejected", "server_updated_at": None,
                    "error": {"error": {"code": "invalid_argument",
                                        "message": error, "retryable": False}},
                })
                continue
            existing = self.store.get_history_item(user["id"], normalized["id"])
            if existing and not existing.get("deleted_at") and all(
                    existing[f] == normalized[f] for f in self._HISTORY_CONTENT):
                results.append({"id": normalized["id"], "status": "duplicate",
                                "server_updated_at": existing["server_updated_at"]})
                continue
            ts = self._tick_iso()
            record = dict(normalized)
            record["created_at"] = existing["created_at"] if existing else normalized["created_at"]
            record["updated_at"] = ts
            record["server_updated_at"] = ts
            record["deleted_at"] = None  # re-upload resurrects a tombstone
            self.store.upsert_history_item(user["id"], record)
            results.append({"id": normalized["id"],
                            "status": "updated" if existing else "created",
                            "server_updated_at": ts})
        device = self._device(ctx["headers"],
                              items[0].get("device_id") if isinstance(items[0], dict) else None)
        self.store.touch_sync_state(user["id"], device, "last_push_at", self._tick_iso())
        return 200, {"results": results, "server_time": iso(self._now())}

    @staticmethod
    def _encode_cursor(item) -> str:
        raw = json.dumps([item["server_updated_at"], item["id"]]).encode()
        return _b64url(raw)

    @staticmethod
    def _decode_cursor(cursor: str):
        try:
            value = json.loads(_b64url_decode(cursor))
            ts, item_id = value
            if not isinstance(ts, str) or parse_iso(ts) is None:
                raise ValueError
            uuid.UUID(str(item_id))
            return ts, str(item_id)
        except Exception:
            raise err_invalid("invalid cursor")

    def _get_history(self, ctx):
        query = ctx["query"]
        raw_limit = (query.get("limit") or [None])[0]
        if raw_limit is None:
            limit = 20
        else:
            try:
                limit = int(raw_limit)
            except (TypeError, ValueError):
                raise err_invalid("limit must be an integer 1-100")
            if not (1 <= limit <= 100):
                raise err_invalid("limit must be 1-100")
        cursor = (query.get("cursor") or [None])[0]
        after = self._decode_cursor(cursor) if cursor else None
        # last_sync_at is a hint only; cursor is authoritative (ignored).
        user = ctx["user"]
        items = self.store.list_history(user["id"])  # incl. tombstones
        if after:
            items = [i for i in items if (i["server_updated_at"], i["id"]) > after]
        page, has_more = items[:limit], len(items) > limit
        self.store.touch_sync_state(user["id"], self._device(ctx["headers"]),
                                    "last_pull_at", self._tick_iso())
        return 200, {
            "items": page,
            "next_cursor": self._encode_cursor(page[-1]) if has_more and page else None,
            "has_more": has_more,
            "server_time": iso(self._now()),
        }

    def _delete_history(self, ctx):
        item_id = ctx["params"]["id"]
        try:
            item_id = str(uuid.UUID(item_id))
        except ValueError:
            raise err_invalid("id must be a UUID")
        user = ctx["user"]
        existing = self.store.get_history_item(user["id"], item_id)
        if not existing:
            raise err_not_found("history item not found")  # cross-user is also 404
        if existing.get("deleted_at"):
            return 200, existing  # already tombstoned: no timestamp bump
        ts = self._tick_iso()
        existing["deleted_at"] = ts
        existing["updated_at"] = ts
        existing["server_updated_at"] = ts
        self.store.upsert_history_item(user["id"], existing)
        self.store.touch_sync_state(user["id"], self._device(ctx["headers"]),
                                    "last_push_at", self._tick_iso())
        return 200, existing

    # -- sync / account ----------------------------------------------------------
    def _sync_state(self, ctx):
        user = ctx["user"]
        device = self._device(ctx["headers"])
        state = self.store.get_sync_state(user["id"], device) or {
            "last_pull_at": None, "last_push_at": None}
        return 200, {"device_id": device,
                     "last_pull_at": state["last_pull_at"],
                     "last_push_at": state["last_push_at"],
                     "server_time": iso(self._now())}

    def _export(self, ctx):
        user = ctx["user"]
        return 200, {
            "exported_at": iso(self._now()),
            "user": self._me_body(ctx),
            "settings": self.store.list_settings(user["id"]),
            "history": self.store.list_history(user["id"]),  # incl. tombstones
        }

    def _delete_account(self, ctx):
        body = self._body_dict(ctx["body"])
        if body.get("confirm") is not True:
            raise err_invalid("confirm must be true")
        token = body.get("confirmation_token")
        if token is not None and not isinstance(token, str):
            raise err_invalid("confirmation_token must be a string")
        self.store.delete_user_cascade(ctx["user"]["id"])
        return 204, None
