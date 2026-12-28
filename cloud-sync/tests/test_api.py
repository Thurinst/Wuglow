"""Contract tests for the local cloud-sync backend.

Runs the real HTTP server (ephemeral port) against MemoryStore and
SQLiteStore. No network, no accounts, no third-party packages:
    python3 -m unittest discover -s tests -v
"""
import json
import os
import re
import sys
import tempfile
import threading
import unittest
import urllib.error
import urllib.request
import uuid

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))

from app.http_app import make_server
from app.mailer import OutboxMailer
from app.service import Config, Service
from app.store import MemoryStore, SQLiteStore, make_store

PASSWORD = "secret123"


def fast_config(**overrides):
    cfg = Config(jwt_secret="test-secret", login_limit=1000, write_limit=1000,
                 read_limit=1000, resend_limit=1000)
    for key, value in overrides.items():
        setattr(cfg, key, value)
    return cfg


class Client:
    def __init__(self, base):
        self.base = base

    def call(self, method, path, body=None, token=None, idem="auto",
             device=None, headers=None):
        url = self.base + path
        data = json.dumps(body).encode() if body is not None else None
        req = urllib.request.Request(url, data=data, method=method)
        if data is not None:
            req.add_header("Content-Type", "application/json")
        if token:
            req.add_header("Authorization", f"Bearer {token}")
        if method in ("POST", "PUT", "DELETE"):
            if idem == "auto":
                req.add_header("Idempotency-Key", str(uuid.uuid4()))
            elif idem:
                req.add_header("Idempotency-Key", idem)
        if device:
            req.add_header("X-Device-Id", device)
        for key, value in (headers or {}).items():
            req.add_header(key, value)
        try:
            with urllib.request.urlopen(req, timeout=10) as resp:
                raw = resp.read()
                return resp.status, json.loads(raw) if raw else None, {k.lower(): v for k, v in resp.headers.items()}
        except urllib.error.HTTPError as exc:
            raw = exc.read()
            return exc.code, json.loads(raw) if raw else None, {k.lower(): v for k, v in exc.headers.items()}


class ServerFixture:
    def __init__(self, store=None, config=None):
        self.store = store or MemoryStore()
        self.mailer = OutboxMailer()
        self.service = Service(self.store, self.mailer, config or fast_config())
        self.server = make_server(self.service, "127.0.0.1", 0)
        self.port = self.server.server_address[1]
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.client = Client(f"http://127.0.0.1:{self.port}/v1")

    def __enter__(self):
        self.thread.start()
        return self

    def __exit__(self, *exc):
        self.server.shutdown()
        self.server.server_close()
        self.store.close()

    # helpers -------------------------------------------------------------
    def register(self, email="a@example.com", password=PASSWORD, **kw):
        return self.client.call("POST", "/auth/register",
                                {"email": email, "password": password}, **kw)

    def login(self, email="a@example.com", password=PASSWORD, **kw):
        return self.client.call("POST", "/auth/login",
                                {"email": email, "password": password}, **kw)

    def token_from_mail(self, email, subject_part):
        for msg in reversed(self.mailer.for_recipient(email)):
            if subject_part in msg["subject"]:
                match = re.search(r"token: (\S+)", msg["body"])
                if match:
                    return match.group(1)
        raise AssertionError(f"no mail {subject_part!r} for {email}")

    def verified_user(self, email="a@example.com", password=PASSWORD):
        status, body, _ = self.register(email, password)
        assert status == 201, body
        token = self.token_from_mail(email, "Verify")
        status, body, _ = self.client.call("POST", "/auth/email/verify", {"token": token})
        assert status == 200, body
        status, body, _ = self.login(email, password)
        assert status == 200, body
        return body  # TokenResponse


def history_item(item_id=None, source="brake", translated="制动器", **extra):
    item = {
        "id": item_id or str(uuid.uuid4()),
        "source_text": source, "translated_text": translated,
        "source_lang": "en", "target_lang": "zh", "app_context": "Safari",
        "client_created_at": "2026-12-29T00:00:00Z", "device_id": "mac-1",
    }
    item.update(extra)
    return item


class TestAuthAndContract(unittest.TestCase):
    def test_health_and_unified_errors(self):
        with ServerFixture() as fx:
            status, body, headers = fx.client.call("GET", "/health")
            self.assertEqual(status, 200)
            self.assertEqual(body["status"], "ok")
            self.assertIn("version", body)
            self.assertIn("time", body)
            self.assertIn("strict-transport-security", headers)

            status, body, _ = fx.client.call("GET", "/settings")
            self.assertEqual(status, 401)
            self.assertEqual(set(body["error"]), {"code", "message", "retryable"})
            self.assertEqual(body["error"]["code"], "unauthorized")

            status, body, _ = fx.client.call("GET", "/nope")
            self.assertEqual((status, body["error"]["code"]), (404, "not_found"))

            status, body, _ = fx.client.call("GET", "/auth/login")
            self.assertEqual(status, 405)

    def test_register_validation_duplicate_and_idempotency(self):
        with ServerFixture() as fx:
            status, body, _ = fx.register(email="not-an-email")
            self.assertEqual((status, body["error"]["code"]), (400, "invalid_argument"))
            status, _, _ = fx.register(password="short")
            self.assertEqual(status, 400)

            key = str(uuid.uuid4())
            status, body, _ = fx.register(idem=key)
            self.assertEqual(status, 201)
            self.assertFalse(body["email_verified"])
            # Replay: same key + same body -> same result, no duplicate user.
            status2, body2, _ = fx.register(idem=key)
            self.assertEqual((status2, body2), (201, body))
            # Same key, even with a different body -> original result
            # (contract: 同键同结果; docs curl-tests.sh relies on this).
            status3, body3, _ = fx.register(password="other-pass-1", idem=key)
            self.assertEqual((status3, body3), (201, body))
            # New key, same email -> conflict.
            status4, body4, _ = fx.register()
            self.assertEqual((status4, body4["error"]["code"]), (409, "conflict"))
            # Missing / malformed Idempotency-Key.
            status5, _, _ = fx.client.call("POST", "/auth/register",
                                           {"email": "b@example.com", "password": PASSWORD},
                                           idem=None)
            self.assertEqual(status5, 400)
            status6, _, _ = fx.register(email="b@example.com", idem="not-a-uuid")
            self.assertEqual(status6, 400)

    def test_unverified_gate_then_verify_and_resend(self):
        with ServerFixture() as fx:
            fx.register()
            status, tokens, _ = fx.login()
            self.assertEqual(status, 200)  # unverified may log in
            self.assertFalse(tokens["email_verified"])
            access = tokens["access_token"]

            for method, path, body in [
                    ("GET", "/settings", None),
                    ("PUT", "/settings", {"items": [{"setting_key": "theme",
                                                      "setting_value": "dark"}]}),
                    ("GET", "/history", None),
                    ("POST", "/history/batch", {"items": [history_item()]}),
                    ("GET", "/sync/state", None)]:
                status, body, _ = fx.client.call(method, path, body, token=access)
                self.assertEqual((status, body["error"]["code"]),
                                 (403, "email_not_verified"), path)
            # me / export stay available for unverified users.
            status, me, _ = fx.client.call("GET", "/auth/me", token=access)
            self.assertEqual(status, 200)
            self.assertTrue(me["token_valid"])
            self.assertIn("token_expires_at", me)
            status, _, _ = fx.client.call("GET", "/account/export", token=access)
            self.assertEqual(status, 200)

            # Resend invalidates the first token.
            first = fx.token_from_mail("a@example.com", "Verify")
            status, _, _ = fx.client.call("POST", "/auth/email/verify/resend",
                                          {}, token=access)
            self.assertEqual(status, 202)
            second = fx.token_from_mail("a@example.com", "Verify")
            self.assertNotEqual(first, second)
            status, _, _ = fx.client.call("POST", "/auth/email/verify", {"token": first})
            self.assertEqual(status, 401)
            status, body, _ = fx.client.call("POST", "/auth/email/verify", {"token": second})
            self.assertEqual(status, 200)
            self.assertTrue(body["email_verified"])
            # Token is single-use.
            status, _, _ = fx.client.call("POST", "/auth/email/verify", {"token": second})
            self.assertEqual(status, 401)
            # Sync now works with the same access token.
            status, _, _ = fx.client.call("GET", "/settings", token=access)
            self.assertEqual(status, 200)

    def test_login_refresh_rotation_logout(self):
        with ServerFixture() as fx:
            tokens = fx.verified_user()
            status, body, _ = fx.login(password="wrong-password")
            self.assertEqual((status, body["error"]["code"]), (401, "unauthorized"))
            status, _, _ = fx.login(email="ghost@example.com")
            self.assertEqual(status, 401)  # indistinguishable

            status, rotated, _ = fx.client.call(
                "POST", "/auth/refresh", {"refresh_token": tokens["refresh_token"]})
            self.assertEqual(status, 200)
            self.assertNotEqual(rotated["refresh_token"], tokens["refresh_token"])
            # Reusing the rotated-out token revokes everything (theft signal).
            status, _, _ = fx.client.call(
                "POST", "/auth/refresh", {"refresh_token": tokens["refresh_token"]})
            self.assertEqual(status, 401)
            status, _, _ = fx.client.call(
                "POST", "/auth/refresh", {"refresh_token": rotated["refresh_token"]})
            self.assertEqual(status, 401)

            _, fresh, _ = fx.login()
            status, body, _ = fx.client.call(
                "POST", "/auth/logout", {"refresh_token": fresh["refresh_token"]},
                token=fresh["access_token"])
            self.assertEqual((status, body), (204, None))
            status, _, _ = fx.client.call(
                "POST", "/auth/refresh", {"refresh_token": fresh["refresh_token"]})
            self.assertEqual(status, 401)

    def test_password_reset_flow(self):
        with ServerFixture() as fx:
            tokens = fx.verified_user()
            # Unknown email: same 202, no mail, no leak.
            status, body_unknown, _ = fx.client.call(
                "POST", "/auth/password/reset/request", {"email": "ghost@example.com"})
            self.assertEqual(status, 202)
            self.assertEqual(fx.mailer.for_recipient("ghost@example.com"), [])
            status, body_known, _ = fx.client.call(
                "POST", "/auth/password/reset/request", {"email": "a@example.com"})
            self.assertEqual((status, body_known), (202, body_unknown))

            token = fx.token_from_mail("a@example.com", "Reset")
            status, _, _ = fx.client.call(
                "POST", "/auth/password/reset/confirm",
                {"token": token, "new_password": "short"})
            self.assertEqual(status, 400)
            status, body, _ = fx.client.call(
                "POST", "/auth/password/reset/confirm",
                {"token": token, "new_password": "new-secret-9"})
            self.assertEqual((status, body), (204, None))
            # Single-use, old refresh revoked, old password dead, new works.
            status, _, _ = fx.client.call(
                "POST", "/auth/password/reset/confirm",
                {"token": token, "new_password": "another-123"})
            self.assertEqual(status, 401)
            status, _, _ = fx.client.call(
                "POST", "/auth/refresh", {"refresh_token": tokens["refresh_token"]})
            self.assertEqual(status, 401)
            status, _, _ = fx.login()
            self.assertEqual(status, 401)
            status, _, _ = fx.login(password="new-secret-9")
            self.assertEqual(status, 200)


class TestSettingsHistorySync(unittest.TestCase):
    def test_settings_lww_server_time(self):
        with ServerFixture() as fx:
            access = fx.verified_user()["access_token"]
            status, body, _ = fx.client.call(
                "PUT", "/settings",
                {"items": [{"setting_key": "theme", "setting_value": "dark",
                            "client_updated_at": "2999-01-01T00:00:00Z"}]},
                token=access, device="mac-1")
            self.assertEqual(status, 200)
            first = body["items"][0]
            self.assertEqual(first["device_id"], "mac-1")
            self.assertEqual(first["updated_at"], first["server_updated_at"])
            self.assertLess(first["server_updated_at"], "2999")  # server clock

            # Later arrival wins even with an ancient client clock.
            status, body, _ = fx.client.call(
                "PUT", "/settings",
                {"items": [{"setting_key": "theme", "setting_value": "light",
                            "client_updated_at": "2000-01-01T00:00:00Z"}]},
                token=access, device="iphone-1")
            second = body["items"][0]
            self.assertEqual(second["setting_value"], "light")
            self.assertGreater(second["server_updated_at"], first["server_updated_at"])

            # Duplicate key in one batch: last wins; complex values round-trip.
            status, body, _ = fx.client.call(
                "PUT", "/settings",
                {"items": [{"setting_key": "lang", "setting_value": "en"},
                           {"setting_key": "lang", "setting_value": "zh"},
                           {"setting_key": "prefs", "setting_value": {"a": [1, None]}}]},
                token=access)
            self.assertEqual(status, 200)
            by_key = {i["setting_key"]: i["setting_value"] for i in body["items"]}
            self.assertEqual(by_key, {"lang": "zh", "prefs": {"a": [1, None]}})

            status, body, _ = fx.client.call("GET", "/settings", token=access)
            self.assertEqual({i["setting_key"] for i in body["items"]},
                             {"theme", "lang", "prefs"})
            self.assertIn("server_time", body)

            for bad in ({"items": []},
                        {"items": [{"setting_key": "", "setting_value": 1}]},
                        {"items": [{"setting_key": "x"}]},
                        {"items": [{"setting_key": "x", "setting_value": 1,
                                    "client_updated_at": "not-a-date"}]}):
                status, _, _ = fx.client.call("PUT", "/settings", bad, token=access)
                self.assertEqual(status, 400, bad)

    def test_history_batch_cursor_tombstone(self):
        with ServerFixture() as fx:
            access = fx.verified_user()["access_token"]
            items = [history_item(source=f"word-{i}", translated=f"词-{i}",
                                  context_text="SECRET-CONTEXT")
                     for i in range(5)]
            key = str(uuid.uuid4())
            status, body, _ = fx.client.call("POST", "/history/batch",
                                             {"items": items}, token=access,
                                             device="mac-1", idem=key)
            self.assertEqual(status, 200)
            self.assertEqual([r["status"] for r in body["results"]], ["created"] * 5)
            self.assertNotIn("SECRET-CONTEXT", json.dumps(body))

            # Idempotent replay: identical result, no new rows.
            status, replay, _ = fx.client.call("POST", "/history/batch",
                                               {"items": items}, token=access,
                                               device="mac-1", idem=key)
            self.assertEqual(replay["results"], body["results"])

            # Same ids, same content, new key -> duplicate, timestamps unmoved.
            status, body, _ = fx.client.call("POST", "/history/batch",
                                             {"items": items}, token=access)
            self.assertEqual([r["status"] for r in body["results"]], ["duplicate"] * 5)

            # Changed content -> updated; invalid item -> rejected, batch proceeds.
            changed = history_item(items[0]["id"], source="word-0", translated="改了")
            invalid = history_item(source="")
            status, body, _ = fx.client.call(
                "POST", "/history/batch", {"items": [changed, invalid]}, token=access)
            self.assertEqual([r["status"] for r in body["results"]],
                             ["updated", "rejected"])
            self.assertEqual(body["results"][1]["error"]["error"]["code"],
                             "invalid_argument")

            # Cursor pagination: no misses, no repeats, stable order.
            seen, cursor = [], None
            while True:
                path = "/history?limit=2" + (f"&cursor={cursor}" if cursor else "")
                status, page, _ = fx.client.call("GET", path, token=access, device="mac-1")
                self.assertEqual(status, 200)
                seen.extend(i["id"] for i in page["items"])
                if not page["has_more"]:
                    self.assertIsNone(page["next_cursor"])
                    break
                cursor = page["next_cursor"]
            self.assertEqual(len(seen), 5)
            self.assertEqual(len(set(seen)), 5)
            self.assertNotIn("context_text", json.dumps(page))

            for bad_path in ("/history?limit=0", "/history?limit=101",
                             "/history?limit=abc", "/history?cursor=garbage"):
                status, _, _ = fx.client.call("GET", bad_path, token=access)
                self.assertEqual(status, 400, bad_path)

            # Delete -> tombstone visible on pull; re-delete is a no-op 200.
            target = items[1]["id"]
            status, body, _ = fx.client.call("DELETE", f"/history/{target}",
                                             token=access, device="mac-1")
            self.assertEqual(status, 200)
            self.assertIsNotNone(body["deleted_at"])
            status, again, _ = fx.client.call("DELETE", f"/history/{target}", token=access)
            self.assertEqual(again["deleted_at"], body["deleted_at"])
            status, page, _ = fx.client.call("GET", "/history?limit=100", token=access)
            tomb = [i for i in page["items"] if i["id"] == target]
            self.assertEqual(len(tomb), 1)
            self.assertIsNotNone(tomb[0]["deleted_at"])

            # Re-upload resurrects.
            status, body, _ = fx.client.call("POST", "/history/batch",
                                             {"items": [items[1]]}, token=access)
            self.assertEqual(body["results"][0]["status"], "updated")
            status, page, _ = fx.client.call("GET", "/history?limit=100", token=access)
            revived = [i for i in page["items"] if i["id"] == target][0]
            self.assertIsNone(revived["deleted_at"])

    def test_user_isolation_404(self):
        with ServerFixture() as fx:
            alice = fx.verified_user("alice@example.com")["access_token"]
            bob = fx.verified_user("bob@example.com")["access_token"]
            item = history_item()
            fx.client.call("POST", "/history/batch", {"items": [item]}, token=alice)
            fx.client.call("PUT", "/settings",
                           {"items": [{"setting_key": "theme", "setting_value": "dark"}]},
                           token=alice)

            status, body, _ = fx.client.call("DELETE", f"/history/{item['id']}", token=bob)
            self.assertEqual((status, body["error"]["code"]), (404, "not_found"))
            status, page, _ = fx.client.call("GET", "/history", token=bob)
            self.assertEqual(page["items"], [])
            status, settings, _ = fx.client.call("GET", "/settings", token=bob)
            self.assertEqual(settings["items"], [])
            # Bob may use the same client UUID for his own row.
            status, body, _ = fx.client.call("POST", "/history/batch",
                                             {"items": [item]}, token=bob)
            self.assertEqual(body["results"][0]["status"], "created")
            # Alice's row is untouched by Bob's delete attempt.
            status, page, _ = fx.client.call("GET", "/history", token=alice)
            self.assertIsNone(page["items"][0]["deleted_at"])
            # Nonexistent id is the same 404 as cross-user.
            status, _, _ = fx.client.call("DELETE", f"/history/{uuid.uuid4()}", token=alice)
            self.assertEqual(status, 404)

    def test_sync_state_and_export_and_delete_account(self):
        with ServerFixture() as fx:
            tokens = fx.verified_user()
            access = tokens["access_token"]
            status, state, _ = fx.client.call("GET", "/sync/state",
                                              token=access, device="mac-1")
            self.assertEqual(state["device_id"], "mac-1")
            self.assertIsNone(state["last_pull_at"])
            self.assertIsNone(state["last_push_at"])

            fx.client.call("PUT", "/settings",
                           {"items": [{"setting_key": "theme", "setting_value": "dark"}]},
                           token=access, device="mac-1")
            fx.client.call("GET", "/history", token=access, device="mac-1")
            status, state, _ = fx.client.call("GET", "/sync/state",
                                              token=access, device="mac-1")
            self.assertIsNotNone(state["last_push_at"])
            self.assertIsNotNone(state["last_pull_at"])
            # Other device has its own state.
            status, other, _ = fx.client.call("GET", "/sync/state",
                                              token=access, device="iphone-1")
            self.assertIsNone(other["last_push_at"])

            item = history_item(context_text="SECRET-CONTEXT")
            fx.client.call("POST", "/history/batch", {"items": [item]}, token=access)
            status, export, _ = fx.client.call("GET", "/account/export", token=access)
            self.assertEqual(status, 200)
            self.assertEqual(export["user"]["email"], "a@example.com")
            self.assertEqual(len(export["settings"]), 1)
            self.assertEqual(len(export["history"]), 1)
            self.assertNotIn("SECRET-CONTEXT", json.dumps(export))
            self.assertNotIn("context_text", json.dumps(export))

            status, _, _ = fx.client.call("DELETE", "/account",
                                          {"confirm": False}, token=access)
            self.assertEqual(status, 400)
            key = str(uuid.uuid4())
            status, body, _ = fx.client.call("DELETE", "/account",
                                             {"confirm": True}, token=access, idem=key)
            self.assertEqual((status, body), (204, None))
            # Replay of the delete returns the original 204 even though the
            # user (and its data) is gone.
            status, body, _ = fx.client.call("DELETE", "/account",
                                             {"confirm": True}, token=access, idem=key)
            self.assertEqual((status, body), (204, None))
            status, _, _ = fx.login()
            self.assertEqual(status, 401)
            status, _, _ = fx.client.call("GET", "/auth/me", token=access)
            self.assertEqual(status, 401)
            status, _, _ = fx.client.call(
                "POST", "/auth/refresh", {"refresh_token": tokens["refresh_token"]})
            self.assertEqual(status, 401)


class TestRateLimit(unittest.TestCase):
    def test_login_rate_limit_headers(self):
        cfg = fast_config(login_limit=3)
        with ServerFixture(config=cfg) as fx:
            fx.register()
            for _ in range(3):
                status, _, headers = fx.login(password="wrong-password")
                self.assertEqual(status, 401)
                self.assertEqual(headers.get("x-ratelimit-limit"), "3")
            status, body, headers = fx.login(password="wrong-password")
            self.assertEqual(status, 429)
            self.assertEqual(body["error"]["code"], "rate_limited")
            self.assertTrue(body["error"]["retryable"])
            self.assertGreaterEqual(int(headers["retry-after"]), 1)
            self.assertIn("x-ratelimit-reset", headers)
            # A different email from the same IP has its own bucket.
            status, _, _ = fx.login(email="other@example.com", password="wrong-password")
            self.assertEqual(status, 401)

    def test_write_rate_limit(self):
        cfg = fast_config(write_limit=2)
        with ServerFixture(config=cfg) as fx:
            access = fx.verified_user()["access_token"]
            for i in range(2):
                status, _, _ = fx.client.call(
                    "PUT", "/settings",
                    {"items": [{"setting_key": f"k{i}", "setting_value": i}]}, token=access)
                self.assertEqual(status, 200)
            status, body, headers = fx.client.call(
                "PUT", "/settings",
                {"items": [{"setting_key": "k3", "setting_value": 3}]}, token=access)
            self.assertEqual(status, 429)
            self.assertIn("retry-after", headers)


class TestSQLiteStore(unittest.TestCase):
    def test_persistence_and_context_text_not_on_disk(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = os.path.join(tmp, "sync.db")
            with ServerFixture(store=SQLiteStore(path)) as fx:
                access = fx.verified_user()["access_token"]
                fx.client.call("PUT", "/settings",
                               {"items": [{"setting_key": "theme",
                                           "setting_value": "dark"}]}, token=access)
                fx.client.call("POST", "/history/batch",
                               {"items": [history_item(context_text="SECRET-CONTEXT")]},
                               token=access)
            # Restart on the same file: data survives.
            with ServerFixture(store=SQLiteStore(path)) as fx:
                status, tokens, _ = fx.login()
                self.assertEqual(status, 200)
                status, settings, _ = fx.client.call(
                    "GET", "/settings", token=tokens["access_token"])
                self.assertEqual(settings["items"][0]["setting_value"], "dark")
                status, page, _ = fx.client.call(
                    "GET", "/history", token=tokens["access_token"])
                self.assertEqual(len(page["items"]), 1)
            with open(path, "rb") as fh:
                raw = fh.read()
            self.assertNotIn(b"SECRET-CONTEXT", raw)
            self.assertNotIn(b"context_text", raw)

    def test_reserved_adapters_raise_clearly(self):
        for kind in ("cloudbase", "supabase"):
            with self.assertRaises(NotImplementedError):
                make_store(kind)
        with self.assertRaises(ValueError):
            make_store("bogus")


if __name__ == "__main__":
    unittest.main()
