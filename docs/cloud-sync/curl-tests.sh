#!/usr/bin/env bash
# 云同步 V1 curl 联调脚本。用法：BASE=https://dev.sync.example.com/v1 EMAIL=a@b.c PASS=secret123 ./curl-tests.sh
set -u
BASE="${BASE:-https://dev.sync.example.com/v1}"; EMAIL="${EMAIL:-test@example.com}"; PASS="${PASS:-secret123}"
uuid() { python3 -c 'import uuid;print(uuid.uuid4())'; }
echo "== health =="; curl -s "$BASE/health"; echo
echo "== register =="; curl -s -X POST "$BASE/auth/register" -H 'Content-Type: application/json' -H "Idempotency-Key: $(uuid)" -d "{\"email\":\"$EMAIL\",\"password\":\"$PASS\"}"; echo
echo "== login =="; LOGIN=$(curl -s -X POST "$BASE/auth/login" -H 'Content-Type: application/json' -H "Idempotency-Key: $(uuid)" -d "{\"email\":\"$EMAIL\",\"password\":\"$PASS\"}"); echo "$LOGIN"
TOKEN=$(echo "$LOGIN" | python3 -c 'import sys,json;print(json.load(sys.stdin).get("access_token",""))')
REFRESH=$(echo "$LOGIN" | python3 -c 'import sys,json;print(json.load(sys.stdin).get("refresh_token",""))')
AUTH="Authorization: Bearer $TOKEN"; DEV="X-Device-Id: mac-1"
echo "== me =="; curl -s "$BASE/auth/me" -H "$AUTH"; echo
echo "== put settings =="; curl -s -X PUT "$BASE/settings" -H "$AUTH" -H "$DEV" -H 'Content-Type: application/json' -H "Idempotency-Key: $(uuid)" -d '{"items":[{"setting_key":"theme","setting_value":"dark"}]}'; echo
echo "== get settings =="; curl -s "$BASE/settings" -H "$AUTH"; echo
HID=$(uuid); KEY=$(uuid)
echo "== push history =="; curl -s -X POST "$BASE/history/batch" -H "$AUTH" -H "$DEV" -H 'Content-Type: application/json' -H "Idempotency-Key: $KEY" -d "{\"items\":[{\"id\":\"$HID\",\"source_text\":\"brake\",\"translated_text\":\"制动器\",\"source_lang\":\"en\",\"target_lang\":\"zh\",\"app_context\":\"Safari\",\"client_created_at\":\"2026-12-29T00:00:00Z\",\"device_id\":\"mac-1\"}]}"; echo
echo "== replay same Idempotency-Key (expect same result, no duplicate) =="; curl -s -X POST "$BASE/history/batch" -H "$AUTH" -H "$DEV" -H 'Content-Type: application/json' -H "Idempotency-Key: $KEY" -d "{\"items\":[{\"id\":\"$HID\",\"source_text\":\"brake\",\"translated_text\":\"制动器\",\"source_lang\":\"en\",\"target_lang\":\"zh\",\"client_created_at\":\"2026-12-29T00:00:00Z\",\"device_id\":\"mac-1\"}]}"; echo
echo "== pull history =="; curl -s "$BASE/history?limit=20" -H "$AUTH" -H "$DEV"; echo
echo "== delete history (tombstone) =="; curl -s -X DELETE "$BASE/history/$HID" -H "$AUTH" -H "$DEV" -H "Idempotency-Key: $(uuid)"; echo
echo "== sync state =="; curl -s "$BASE/sync/state" -H "$AUTH" -H "$DEV"; echo
echo "== export =="; curl -s "$BASE/account/export" -H "$AUTH"; echo
echo "== refresh (rotation) =="; curl -s -X POST "$BASE/auth/refresh" -H 'Content-Type: application/json' -H "Idempotency-Key: $(uuid)" -d "{\"refresh_token\":\"$REFRESH\"}"; echo
echo "== unauthorized (expect 401) =="; curl -s -o /dev/null -w '%{http_code}\n' "$BASE/settings"
echo "== logout =="; curl -s -o /dev/null -w '%{http_code}\n' -X POST "$BASE/auth/logout" -H "$AUTH" -H 'Content-Type: application/json' -H "Idempotency-Key: $(uuid)" -d "{\"refresh_token\":\"$REFRESH\"}"
# 删账户（慎用，取消注释执行）：curl -X DELETE "$BASE/account" -H "$AUTH" -H "Idempotency-Key: $(uuid)" -H 'Content-Type: application/json' -d '{"confirm":true}'
