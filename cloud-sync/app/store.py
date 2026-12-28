"""Storage adapter layer.

Two working implementations (MemoryStore, SQLiteStore) share one interface.
CloudBase / Supabase are reserved adapters: they raise NotImplementedError
with the mapping notes, so switching platform means implementing this same
interface against the platform SDK -- the HTTP/service layer does not change.
Every business row is keyed/filtered by user_id; cross-user lookups simply
miss, and the service layer turns a miss into 404 (never 403), so existence
of another user's data is not leaked.

Note: there is deliberately no `context_text` column/field anywhere.
"""
from __future__ import annotations

import copy
import json
import sqlite3
import threading
from typing import Optional


class Store:
    """Interface. All timestamps are ISO-8601 UTC strings (ms, 'Z')."""

    # users -------------------------------------------------------------
    def create_user(self, user: dict) -> bool: raise NotImplementedError
    def get_user_by_email(self, email: str) -> Optional[dict]: raise NotImplementedError
    def get_user_by_id(self, user_id: str) -> Optional[dict]: raise NotImplementedError
    def update_user(self, user_id: str, fields: dict) -> None: raise NotImplementedError
    def delete_user_cascade(self, user_id: str) -> None: raise NotImplementedError

    # refresh tokens (hash only) ----------------------------------------
    def put_refresh(self, token_hash: str, user_id: str, expires_at: str) -> None: raise NotImplementedError
    def get_refresh(self, token_hash: str) -> Optional[dict]: raise NotImplementedError
    def revoke_refresh(self, token_hash: str) -> None: raise NotImplementedError
    def revoke_all_refresh(self, user_id: str) -> None: raise NotImplementedError

    # one-time auth tokens: email verify / password reset (hash only) ---
    def put_auth_token(self, token_hash: str, user_id: str, purpose: str, expires_at: str) -> None: raise NotImplementedError
    def delete_auth_tokens(self, user_id: str, purpose: str) -> None: raise NotImplementedError
    def consume_auth_token(self, token_hash: str, purpose: str, now: str) -> Optional[str]: raise NotImplementedError

    # settings ----------------------------------------------------------
    def list_settings(self, user_id: str) -> list: raise NotImplementedError
    def upsert_setting(self, user_id: str, item: dict) -> None: raise NotImplementedError

    # history -----------------------------------------------------------
    def get_history_item(self, user_id: str, item_id: str) -> Optional[dict]: raise NotImplementedError
    def upsert_history_item(self, user_id: str, item: dict) -> None: raise NotImplementedError
    def list_history(self, user_id: str) -> list: raise NotImplementedError

    # idempotency -------------------------------------------------------
    def get_idempotency(self, scope: str, key: str) -> Optional[dict]: raise NotImplementedError
    def put_idempotency(self, scope: str, key: str, record: dict) -> None: raise NotImplementedError

    # sync state --------------------------------------------------------
    def get_sync_state(self, user_id: str, device_id: str) -> Optional[dict]: raise NotImplementedError
    def touch_sync_state(self, user_id: str, device_id: str, field: str, ts: str) -> None: raise NotImplementedError

    # maintenance -------------------------------------------------------
    def purge_expired(self, now: str, tombstone_before: str, idempotency_before: str) -> dict: raise NotImplementedError
    def close(self) -> None: pass


class MemoryStore(Store):
    def __init__(self):
        self._lock = threading.RLock()
        self.users: dict = {}
        self.refresh: dict = {}
        self.auth_tokens: dict = {}
        self.settings: dict = {}      # (user_id, key) -> item
        self.history: dict = {}       # (user_id, id) -> item
        self.idempotency: dict = {}   # (scope, key) -> record
        self.sync_state: dict = {}    # (user_id, device_id) -> state

    def create_user(self, user):
        with self._lock:
            if any(u["email"] == user["email"] for u in self.users.values()):
                return False
            self.users[user["id"]] = copy.deepcopy(user)
            return True

    def get_user_by_email(self, email):
        with self._lock:
            for u in self.users.values():
                if u["email"] == email:
                    return copy.deepcopy(u)
            return None

    def get_user_by_id(self, user_id):
        with self._lock:
            u = self.users.get(user_id)
            return copy.deepcopy(u) if u else None

    def update_user(self, user_id, fields):
        with self._lock:
            if user_id in self.users:
                self.users[user_id].update(fields)

    def delete_user_cascade(self, user_id):
        with self._lock:
            self.users.pop(user_id, None)
            self.refresh = {k: v for k, v in self.refresh.items() if v["user_id"] != user_id}
            self.auth_tokens = {k: v for k, v in self.auth_tokens.items() if v["user_id"] != user_id}
            self.settings = {k: v for k, v in self.settings.items() if k[0] != user_id}
            self.history = {k: v for k, v in self.history.items() if k[0] != user_id}
            self.sync_state = {k: v for k, v in self.sync_state.items() if k[0] != user_id}
            # idempotency rows scoped to the user are kept <=24h so a replayed
            # DELETE /account can still return its original 204; they hold no
            # business data and are purged by purge_expired.

    def put_refresh(self, token_hash, user_id, expires_at):
        with self._lock:
            self.refresh[token_hash] = {"user_id": user_id, "expires_at": expires_at, "revoked": False}

    def get_refresh(self, token_hash):
        with self._lock:
            r = self.refresh.get(token_hash)
            return copy.deepcopy(r) if r else None

    def revoke_refresh(self, token_hash):
        with self._lock:
            if token_hash in self.refresh:
                self.refresh[token_hash]["revoked"] = True

    def revoke_all_refresh(self, user_id):
        with self._lock:
            for r in self.refresh.values():
                if r["user_id"] == user_id:
                    r["revoked"] = True

    def put_auth_token(self, token_hash, user_id, purpose, expires_at):
        with self._lock:
            self.auth_tokens[token_hash] = {"user_id": user_id, "purpose": purpose, "expires_at": expires_at}

    def delete_auth_tokens(self, user_id, purpose):
        with self._lock:
            self.auth_tokens = {k: v for k, v in self.auth_tokens.items()
                                if not (v["user_id"] == user_id and v["purpose"] == purpose)}

    def consume_auth_token(self, token_hash, purpose, now):
        with self._lock:
            t = self.auth_tokens.pop(token_hash, None)
            if not t or t["purpose"] != purpose or t["expires_at"] <= now:
                return None
            return t["user_id"]

    def list_settings(self, user_id):
        with self._lock:
            items = [copy.deepcopy(v) for (uid, _), v in self.settings.items() if uid == user_id]
            return sorted(items, key=lambda i: i["setting_key"])

    def upsert_setting(self, user_id, item):
        with self._lock:
            self.settings[(user_id, item["setting_key"])] = copy.deepcopy(item)

    def get_history_item(self, user_id, item_id):
        with self._lock:
            it = self.history.get((user_id, item_id))
            return copy.deepcopy(it) if it else None

    def upsert_history_item(self, user_id, item):
        with self._lock:
            self.history[(user_id, item["id"])] = copy.deepcopy(item)

    def list_history(self, user_id):
        with self._lock:
            items = [copy.deepcopy(v) for (uid, _), v in self.history.items() if uid == user_id]
            return sorted(items, key=lambda i: (i["server_updated_at"], i["id"]))

    def get_idempotency(self, scope, key):
        with self._lock:
            r = self.idempotency.get((scope, key))
            return copy.deepcopy(r) if r else None

    def put_idempotency(self, scope, key, record):
        with self._lock:
            self.idempotency[(scope, key)] = copy.deepcopy(record)

    def get_sync_state(self, user_id, device_id):
        with self._lock:
            s = self.sync_state.get((user_id, device_id))
            return copy.deepcopy(s) if s else None

    def touch_sync_state(self, user_id, device_id, field, ts):
        with self._lock:
            s = self.sync_state.setdefault((user_id, device_id),
                                           {"last_pull_at": None, "last_push_at": None})
            s[field] = ts

    def purge_expired(self, now, tombstone_before, idempotency_before):
        with self._lock:
            before = (len(self.history), len(self.idempotency), len(self.auth_tokens), len(self.refresh))
            self.history = {k: v for k, v in self.history.items()
                            if not (v.get("deleted_at") and v["deleted_at"] < tombstone_before)}
            self.idempotency = {k: v for k, v in self.idempotency.items()
                                if v["created_at"] >= idempotency_before}
            self.auth_tokens = {k: v for k, v in self.auth_tokens.items() if v["expires_at"] > now}
            self.refresh = {k: v for k, v in self.refresh.items() if v["expires_at"] > now}
            after = (len(self.history), len(self.idempotency), len(self.auth_tokens), len(self.refresh))
            return {"tombstones": before[0] - after[0], "idempotency": before[1] - after[1],
                    "auth_tokens": before[2] - after[2], "refresh_tokens": before[3] - after[3]}


_SCHEMA = """
CREATE TABLE IF NOT EXISTS users(
  id TEXT PRIMARY KEY, email TEXT NOT NULL UNIQUE, password_hash TEXT NOT NULL,
  email_verified INTEGER NOT NULL DEFAULT 0, created_at TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS refresh_tokens(
  token_hash TEXT PRIMARY KEY, user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  expires_at TEXT NOT NULL, revoked INTEGER NOT NULL DEFAULT 0);
CREATE TABLE IF NOT EXISTS auth_tokens(
  token_hash TEXT PRIMARY KEY, user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  purpose TEXT NOT NULL, expires_at TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS user_settings(
  user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE, setting_key TEXT NOT NULL,
  setting_value TEXT NOT NULL, updated_at TEXT NOT NULL, server_updated_at TEXT NOT NULL,
  device_id TEXT, PRIMARY KEY(user_id, setting_key));
CREATE TABLE IF NOT EXISTS translation_history(
  user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE, id TEXT NOT NULL,
  source_text TEXT NOT NULL, translated_text TEXT NOT NULL,
  source_lang TEXT NOT NULL, target_lang TEXT NOT NULL, app_context TEXT,
  created_at TEXT NOT NULL, updated_at TEXT NOT NULL, server_updated_at TEXT NOT NULL,
  device_id TEXT NOT NULL, deleted_at TEXT,
  PRIMARY KEY(user_id, id));
CREATE INDEX IF NOT EXISTS idx_history_cursor
  ON translation_history(user_id, server_updated_at, id);
CREATE TABLE IF NOT EXISTS idempotency_keys(
  scope TEXT NOT NULL, key TEXT NOT NULL, fingerprint TEXT NOT NULL,
  status INTEGER NOT NULL, body TEXT, created_at TEXT NOT NULL,
  PRIMARY KEY(scope, key));
CREATE TABLE IF NOT EXISTS sync_state(
  user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE, device_id TEXT NOT NULL,
  last_pull_at TEXT, last_push_at TEXT, PRIMARY KEY(user_id, device_id));
"""


class SQLiteStore(Store):
    def __init__(self, path: str):
        self._lock = threading.RLock()
        self._db = sqlite3.connect(path, check_same_thread=False)
        self._db.row_factory = sqlite3.Row
        with self._lock:
            self._db.execute("PRAGMA foreign_keys=ON")
            if path != ":memory:":
                self._db.execute("PRAGMA journal_mode=WAL")
            self._db.executescript(_SCHEMA)
            self._db.commit()

    def _one(self, sql, args):
        with self._lock:
            row = self._db.execute(sql, args).fetchone()
            return dict(row) if row else None

    def _all(self, sql, args):
        with self._lock:
            return [dict(r) for r in self._db.execute(sql, args).fetchall()]

    def _write(self, sql, args):
        with self._lock:
            cur = self._db.execute(sql, args)
            self._db.commit()
            return cur.rowcount

    @staticmethod
    def _user(row):
        if row:
            row["email_verified"] = bool(row["email_verified"])
        return row

    def create_user(self, user):
        try:
            self._write("INSERT INTO users(id,email,password_hash,email_verified,created_at)"
                        " VALUES(?,?,?,?,?)",
                        (user["id"], user["email"], user["password_hash"],
                         int(user["email_verified"]), user["created_at"]))
            return True
        except sqlite3.IntegrityError:
            return False

    def get_user_by_email(self, email):
        return self._user(self._one("SELECT * FROM users WHERE email=?", (email,)))

    def get_user_by_id(self, user_id):
        return self._user(self._one("SELECT * FROM users WHERE id=?", (user_id,)))

    def update_user(self, user_id, fields):
        allowed = {"password_hash", "email_verified", "email"}
        sets = {k: (int(v) if k == "email_verified" else v)
                for k, v in fields.items() if k in allowed}
        if not sets:
            return
        sql = "UPDATE users SET " + ",".join(f"{k}=?" for k in sets) + " WHERE id=?"
        self._write(sql, (*sets.values(), user_id))

    def delete_user_cascade(self, user_id):
        # FK ON DELETE CASCADE removes settings/history/refresh/auth/sync rows.
        # idempotency_keys has no FK on purpose (see MemoryStore note).
        self._write("DELETE FROM users WHERE id=?", (user_id,))

    def put_refresh(self, token_hash, user_id, expires_at):
        self._write("INSERT OR REPLACE INTO refresh_tokens VALUES(?,?,?,0)",
                    (token_hash, user_id, expires_at))

    def get_refresh(self, token_hash):
        r = self._one("SELECT user_id,expires_at,revoked FROM refresh_tokens WHERE token_hash=?",
                      (token_hash,))
        if r:
            r["revoked"] = bool(r["revoked"])
        return r

    def revoke_refresh(self, token_hash):
        self._write("UPDATE refresh_tokens SET revoked=1 WHERE token_hash=?", (token_hash,))

    def revoke_all_refresh(self, user_id):
        self._write("UPDATE refresh_tokens SET revoked=1 WHERE user_id=?", (user_id,))

    def put_auth_token(self, token_hash, user_id, purpose, expires_at):
        self._write("INSERT OR REPLACE INTO auth_tokens VALUES(?,?,?,?)",
                    (token_hash, user_id, purpose, expires_at))

    def delete_auth_tokens(self, user_id, purpose):
        self._write("DELETE FROM auth_tokens WHERE user_id=? AND purpose=?", (user_id, purpose))

    def consume_auth_token(self, token_hash, purpose, now):
        with self._lock:
            row = self._one("SELECT user_id,purpose,expires_at FROM auth_tokens WHERE token_hash=?",
                            (token_hash,))
            self._write("DELETE FROM auth_tokens WHERE token_hash=?", (token_hash,))
            if not row or row["purpose"] != purpose or row["expires_at"] <= now:
                return None
            return row["user_id"]

    def list_settings(self, user_id):
        rows = self._all("SELECT setting_key,setting_value,updated_at,server_updated_at,device_id"
                         " FROM user_settings WHERE user_id=? ORDER BY setting_key", (user_id,))
        for r in rows:
            r["setting_value"] = json.loads(r["setting_value"])
        return rows

    def upsert_setting(self, user_id, item):
        self._write("INSERT OR REPLACE INTO user_settings VALUES(?,?,?,?,?,?)",
                    (user_id, item["setting_key"], json.dumps(item["setting_value"], ensure_ascii=False),
                     item["updated_at"], item["server_updated_at"], item.get("device_id")))

    _HIST_COLS = ("id,source_text,translated_text,source_lang,target_lang,app_context,"
                  "created_at,updated_at,server_updated_at,device_id,deleted_at")

    def get_history_item(self, user_id, item_id):
        return self._one(f"SELECT {self._HIST_COLS} FROM translation_history"
                         " WHERE user_id=? AND id=?", (user_id, item_id))

    def upsert_history_item(self, user_id, item):
        self._write("INSERT OR REPLACE INTO translation_history VALUES(?,?,?,?,?,?,?,?,?,?,?,?)",
                    (user_id, item["id"], item["source_text"], item["translated_text"],
                     item["source_lang"], item["target_lang"], item.get("app_context"),
                     item["created_at"], item["updated_at"], item["server_updated_at"],
                     item["device_id"], item.get("deleted_at")))

    def list_history(self, user_id):
        return self._all(f"SELECT {self._HIST_COLS} FROM translation_history WHERE user_id=?"
                         " ORDER BY server_updated_at,id", (user_id,))

    def get_idempotency(self, scope, key):
        r = self._one("SELECT fingerprint,status,body,created_at FROM idempotency_keys"
                      " WHERE scope=? AND key=?", (scope, key))
        if r:
            r["body"] = json.loads(r["body"]) if r["body"] is not None else None
        return r

    def put_idempotency(self, scope, key, record):
        self._write("INSERT OR REPLACE INTO idempotency_keys VALUES(?,?,?,?,?,?)",
                    (scope, key, record["fingerprint"], record["status"],
                     json.dumps(record["body"], ensure_ascii=False) if record["body"] is not None else None,
                     record["created_at"]))

    def get_sync_state(self, user_id, device_id):
        return self._one("SELECT last_pull_at,last_push_at FROM sync_state"
                         " WHERE user_id=? AND device_id=?", (user_id, device_id))

    def touch_sync_state(self, user_id, device_id, field, ts):
        assert field in ("last_pull_at", "last_push_at")
        self._write(f"INSERT INTO sync_state(user_id,device_id,{field}) VALUES(?,?,?)"
                    f" ON CONFLICT(user_id,device_id) DO UPDATE SET {field}=excluded.{field}",
                    (user_id, device_id, ts))

    def purge_expired(self, now, tombstone_before, idempotency_before):
        return {
            "tombstones": self._write(
                "DELETE FROM translation_history WHERE deleted_at IS NOT NULL AND deleted_at<?",
                (tombstone_before,)),
            "idempotency": self._write(
                "DELETE FROM idempotency_keys WHERE created_at<?", (idempotency_before,)),
            "auth_tokens": self._write(
                "DELETE FROM auth_tokens WHERE expires_at<=?", (now,)),
            "refresh_tokens": self._write(
                "DELETE FROM refresh_tokens WHERE expires_at<=?", (now,)),
        }

    def close(self):
        with self._lock:
            self._db.close()


class _ReservedStore(Store):
    """Placeholder for a hosted platform. Implement Store against the SDK."""

    platform = "reserved"
    mapping = ""

    def __init__(self, *args, **kwargs):
        raise NotImplementedError(
            f"{self.platform} adapter is reserved, not implemented. {self.mapping} "
            "Use STORE=memory or STORE=sqlite for local integration.")


class CloudBaseStore(_ReservedStore):
    platform = "CloudBase"
    mapping = ("Collections users/user_settings/translation_history/sync_state/"
               "refresh_tokens/auth_tokens/idempotency_keys with security rule "
               "auth.uid==doc.user_id, unique index (user_id,id) on history, "
               "composite index (user_id,server_updated_at,id); timer trigger "
               "runs purge_expired (tombstone 90d, idempotency 24h).")


class SupabaseStore(_ReservedStore):
    platform = "Supabase"
    mapping = ("Postgres tables + RLS per docs/cloud-sync/migration_supabase.sql; "
               "service_role key only server-side and every query still injects "
               "user_id; pg_cron runs purge_expired equivalents.")


def make_store(kind: str, sqlite_path: str = ":memory:") -> Store:
    kind = (kind or "memory").lower()
    if kind == "memory":
        return MemoryStore()
    if kind == "sqlite":
        return SQLiteStore(sqlite_path)
    if kind == "cloudbase":
        return CloudBaseStore()
    if kind == "supabase":
        return SupabaseStore()
    raise ValueError(f"unknown STORE={kind!r} (memory|sqlite|cloudbase|supabase)")
