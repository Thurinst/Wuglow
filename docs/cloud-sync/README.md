# 无感翻译云同步 V1 交付包（修订版，待机主确认后写正式代码）

项目只有机主与助手：机主唯一开发者兼用户，最终确认；助手先给默认方案推进。本轮不写正式后端、不接 APP UI、不做微信登录/MCP/L1-L2 记忆聚合、不发布 2.3.0。

## 附件清单

- `openapi.yaml` — 完整 OpenAPI 3.0.3（16 路径，写接口全 requestBody，请求/响应 schema 分离，401/403/400/409/429 齐全，429 带 Retry-After 与 rate limit headers，operationId/tags 齐全，servers dev/prod 占位符）
- `migration_supabase.sql` — 主选 Supabase Postgres+RLS 迁移；文件尾含 CloudBase 集合规则 / Cloudflare D1 适配说明与 tombstone 90 天清理定时任务
- `curl-tests.sh` — curl 联调脚本（健康/注册/登录/me/设置/历史/幂等重放/tombstone/导出/刷新/401/登出）
- 本文件 — 后端目录、部署说明、示例、验收用例、CloudBase spike 步骤与 blocker

## OpenAPI 校验

命令：`python3 -m venv /tmp/oav && /tmp/oav/bin/pip install openapi-spec-validator pyyaml && /tmp/oav/bin/python -c "from openapi_spec_validator import validate; import yaml; validate(yaml.safe_load(open('openapi.yaml')))"`
结果（2026-12-29 实跑）：`openapi-spec-validator: VALID, paths 16`。

## 已确认决策 D1–D13 与本轮修订

CloudBase 首选、受限切 Supabase/Cloudflare；未验证邮箱可登录但同步 403 `email_not_verified`；tombstone 90 天；登录 5/分钟/IP+邮箱、写 60/分钟/用户、读 120/分钟/用户；`context_text` 全文不落库不返回（表结构无此列）；业务表按 `user_id` 隔离，跨用户 404；错误统一 `{error:{code,message,retryable}}`；全站 HTTPS/HSTS；删账户立即级联；导出全部设置+历史 JSON。
修订落实：新增 `GET /auth/me`、`POST /auth/email/verify/resend`；`updated_at` 服务端生成，请求只收 `client_updated_at`，LWW/cursor 以服务端时间为准；幂等统一 `Idempotency-Key` header（24h 同键同结果，无双轨）；取消 `PUT /sync/state`，服务端 pull/push 自动维护，只留 GET；`/health` 返回 `{status,version,time}`；批量 per-item result、分页 `next_cursor/has_more`、导出 schema 齐全。

## 后端代码目录（确认后按此建，本轮未写）

```
cloud-sync-server/
  src/
    index.ts            # 路由入口（平台适配层之下共用）
    auth/               # register/login/refresh/logout/me/verify/resend/reset
    settings/           # GET/PUT，LWW
    history/            # batch/pull/delete tombstone
    sync/               # GET state，服务端维护
    account/            # export/delete
    middleware/         # bearer 校验、email_verified 门禁、限流、幂等、错误格式、审计
    adapters/           # cloudbase.ts | supabase.ts | cloudflare.ts（同契约三选一）
  migrations/           # migration_supabase.sql 等
  tests/                # 验收用例自动化
  .env.example          # 平台密钥占位，不入仓真值
```

## 部署说明（默认 Supabase 路径；CloudBase/D1 同契约替换适配层）

1. 建 Supabase 项目（机主本人账号操作），Auth 开邮箱验证，配置发件域名/SPF/DKIM。
2. SQL Editor 执行 `migration_supabase.sql`；确认 RLS 已开、policy 存在。
3. 部署 Edge Functions/API 层，环境变量只放服务端：`SUPABASE_URL`、`SUPABASE_SERVICE_ROLE_KEY`、JWT 密钥、限流参数。service_role 绕过 RLS，代码层每条查询强制注入 `user_id`，跨用户查不到统一 404。
4. 域名绑 HTTPS + HSTS；`servers` 占位符替换为真实 dev/prod 域名。
5. pg_cron 启用文件尾清理任务（tombstone 90 天、幂等键 24h）。
6. 跑 `curl-tests.sh` 全链路，再跑下方验收用例。

## 接口示例

```http
PUT /v1/settings
Authorization: Bearer <access_token>
Idempotency-Key: 3f6b2c1e-0000-4000-8000-000000000001
X-Device-Id: mac-1
{"items":[{"setting_key":"theme","setting_value":"dark","client_updated_at":"2026-12-29T00:00:00Z"}]}
→ 200 {"items":[{"setting_key":"theme","setting_value":"dark","updated_at":"2026-12-29T00:00:01Z","server_updated_at":"2026-12-29T00:00:01Z","device_id":"mac-1"}],"server_time":"2026-12-29T00:00:01Z"}
未验证邮箱 → 403 {"error":{"code":"email_not_verified","message":"email not verified","retryable":false}}
```

```http
POST /v1/history/batch  (Idempotency-Key 必填)
{"items":[{"id":"<uuid>","source_text":"brake","translated_text":"制动器","source_lang":"en","target_lang":"zh","app_context":"Safari","client_created_at":"2026-12-29T00:00:00Z","device_id":"mac-1"}]}
→ 200 {"results":[{"id":"<uuid>","status":"created","server_updated_at":"..."}],"server_time":"..."}
GET /v1/history?cursor=<next_cursor>&limit=20 → {"items":[...含 deleted_at tombstone...],"next_cursor":"...","has_more":false,"server_time":"..."}
```

## CloudBase 邮箱认证 spike（blocker：需机主账号，助手不代注册）

助手不能替机主注册腾讯云/CloudBase 账号，也无现成环境凭据，spike 无法由助手单独跑通。机主建好免费体验环境后，按此最小链路实测并回传截图/日志，助手据此判定去留：

1. CloudBase 控制台建环境 → 开邮箱登录 → 注册测试邮箱，看验证邮件是否到达（记录发件人域名、延迟、是否进垃圾箱）。
2. 点验证链接 → 登录 → 调 `GET /auth/me` 等价接口确认 verified 状态。
3. 密码重置全流程；重发验证邮件并测限流。
4. 记录免费体验环境发信额度、域名/发件人要求、自定义域名限制。
判定：任一环节不可用或不稳，直接切 Supabase Auth（或 Cloudflare Workers+D1+Resend），接口契约不变，不卡 CloudBase。

## 验收用例

1. 注册→验证邮件→未验证同步 403 `email_not_verified`→验证后同步成功。
2. 登录/刷新轮换（旧 refresh 失效）/登出后 refresh 失效/密码重置全流程；重发验证限流。
3. 未授权 401；跨用户读改删 404 且数据不可见。
4. 多设备增量拉取 cursor 不漏不重；删除后其他设备收到 tombstone。
5. 同一 `Idempotency-Key` 24h 重放同结果不重复插入；设置 LWW 以服务端 `updated_at` 晚者胜；客户端时钟错误时 LWW/cursor 仍正确。
6. 登录/写限流 429 带 `Retry-After`；`context_text` 不落库不返回（表无此列+字段白名单）。
7. 导出完整；删账户级联后登录失败、数据不可见。

待机主确认本交付包后，再写正式后端代码。
