# Wuglow 云同步后端（本地联调版）

按 `docs/cloud-sync/openapi.yaml` 契约实现的**可本地联调后端**：Python 3 标准库、零依赖。
本目录只做本地联调，**未生产部署、未注册任何账号**。上生产前必须先过下方「生产部署清单」，
并由机主本人完成平台账号与域名操作。

## 快速开始

```bash
cd cloud-sync
# 方式一：SQLite 持久化 + 开发邮箱箱（验证/重置 token 可从 dev outbox 取）
STORE=sqlite SQLITE_PATH=./wuglow-sync.db DEV_OUTBOX=1 JWT_SECRET=dev-secret python3 server.py
# 方式二：纯内存 + 自动验证（跑 docs/cloud-sync/curl-tests.sh 最省事）
STORE=memory AUTO_VERIFY_EMAIL=1 JWT_SECRET=dev-secret python3 server.py
```

默认监听 `http://127.0.0.1:8787`，接口前缀 `/v1`（无前缀路径也兼容）。
联调脚本：`BASE=http://127.0.0.1:8787/v1 EMAIL=test@example.com PASS=secret123 bash ../docs/cloud-sync/curl-tests.sh`
（需 `AUTO_VERIFY_EMAIL=1`，否则未验证邮箱同步接口按契约返回 403）。

不自动验证时走完整邮箱流程：注册后从开发邮箱箱取 token 再验证——

```bash
curl 'http://127.0.0.1:8787/v1/dev/outbox?email=test@example.com'   # 仅 DEV_OUTBOX=1
curl -X POST http://127.0.0.1:8787/v1/auth/email/verify \
  -H 'Content-Type: application/json' -H "Idempotency-Key: $(uuidgen)" \
  -d '{"token":"<outbox 里的 token>"}'
```

## 测试

```bash
./run_tests.sh          # 或 python3 -m unittest discover -s tests -v
```

13 个用例、真实 HTTP 服务（随机端口）+ 内存/SQLite 双存储，覆盖：健康检查与统一错误、
注册校验/重复/幂等、未验证 403 门禁、验证与重发失效旧 token、登录/刷新轮换/复用吊销/登出、
密码重置全流程、设置 LWW 服务端时间、历史 batch 逐项结果/cursor 分页/tombstone/复活、
跨用户 404 隔离、sync/state、导出、删账户级联与重放、登录/写限流 429 头、
SQLite 重启持久化、`context_text` 不落盘、预留适配器报错。

## 已实现契约面

| 面 | 说明 |
|---|---|
| `GET /health` | `{status, version, time}`，免鉴权 |
| auth | register 201 / login / refresh 轮换 / logout 吊销 refresh / me / email verify resend 202 / password reset request 202 不泄露邮箱存在性 / confirm 吊销全部 refresh |
| 未验证门禁 | 可登录、me、export；settings/history/sync 返回 403 `email_not_verified` |
| settings | GET 全部；PUT 批量 upsert（1–100，全有全无），LWW 以**服务端时间/到达顺序**为准，`client_updated_at` 只校验格式不参与排序 |
| history | POST batch 逐项 `created/updated/duplicate/rejected`；GET cursor 复合游标 `(server_updated_at,id)` 分页含 tombstone，`limit` 1–100 默认 20；DELETE 软删 tombstone 90 天，再上传同 id 复活 |
| sync/state | 仅 GET；pull/push 由服务端在 settings/history 读写时按 `X-Device-Id` 自动维护 |
| account | GET export（设置+历史含 tombstone）；DELETE `confirm:true` 立即级联删除 |
| 幂等 | 所有写接口必填 `Idempotency-Key`（UUID）；24h 内同作用域同键返回原结果不重执行（作用域：已登录按 user，未登录按 email/token 哈希）；仅成功结果入存，失败可同键重试 |
| 限流 | 登录/注册/重置请求 5/分钟/IP+邮箱（分端点桶）；写 60/分钟/用户；读 120/分钟/用户；重发验证 3/分钟/用户；429 带 `Retry-After` 与 `X-RateLimit-*`（正常响应也带后者） |
| 错误 | 统一 `{error:{code,message,retryable}}`，code 取契约枚举；跨用户一律 404 |
| 隐私 | `context_text` 及未知字段在校验层白名单丢弃，表结构无此列，不落库不返回；密码 PBKDF2-HMAC-SHA256（20 万轮）；refresh/验证/重置 token 只存 SHA-256 哈希；审计不记原文（本实现不写业务日志） |
| token | Access JWT HS256 15 分钟；Refresh 不透明令牌 30 天轮换，复用已轮换 token 视为盗用、吊销该用户全部 refresh |

### 契约缺口（本地版补的扩展，需回写 openapi.yaml）

1. **`POST /auth/email/verify {token}`**：契约只有 resend、没有验证确认端点（原假设托管 Auth 拥有验证链接）。
   自托管后端必须有它；本地版已实现并标注为扩展，建议补进契约。成功返回
   `200 {message, email_verified:true}`，token 无效/过期 401，单次使用、24h 有效。
2. **`GET /dev/outbox`**：仅本地联调，`DEV_OUTBOX=1` 才存在（默认 404）。会暴露验证/重置 token，**生产严禁开启**。
3. 密码重置成功同时置 `email_verified=true`（能读邮箱即证明所有权）；导出含 tombstone；
   设置批量校验失败整批 400（契约无逐项结果）；历史逐项 `rejected` 时无合法 id 的项回填全零 UUID。
   以上均为本地版决策，联调时如与客户端预期不符以契约修订为准。

## 目录与适配层

```
cloud-sync/
  server.py            # 入口，环境变量配置
  app/
    service.py         # 路由/鉴权/LWW/cursor/tombstone/幂等/限流/统一错误（平台无关）
    store.py           # 存储适配层：MemoryStore / SQLiteStore 已实现；
                       # CloudBaseStore / SupabaseStore 预留（抛 NotImplementedError + 映射说明）
    mailer.py          # 邮件适配层：OutboxMailer / ConsoleMailer / SmtpMailer(标准库)
    http_app.py        # http.server 薄适配，安全头（HSTS/nosniff/no-store）
  tests/test_api.py    # 契约测试
  .env.example
```

切平台 = 实现 `store.Store` 接口（每条查询强制 `user_id` 隔离）+ 换 `Mailer`，
`service.py` 与客户端契约不动。Supabase 表结构/RLS 见 `docs/cloud-sync/migration_supabase.sql`；
CloudBase 集合与安全规则映射写在 `CloudBaseStore` 的 docstring 里。
过期清理（tombstone 90 天、幂等 24h、过期 token）由 `store.purge_expired` 在每次请求时顺带执行，
生产平台改定时任务（pg_cron / CloudBase 定时触发器）调用等价清理。

## 配置（环境变量）

见 `.env.example`。要点：`STORE=memory|sqlite|cloudbase|supabase`（后两者未实现、启动即报错）、
`SQLITE_PATH`、`JWT_SECRET`（不设则用开发默认值并打印警告）、`MAILER=outbox|console|smtp`、
`DEV_OUTBOX`、`AUTO_VERIFY_EMAIL`（仅本地）、`HOST/PORT`、四个限流阈值。

## 生产部署清单（未执行，机主确认平台后逐项做）

1. **平台与账号**：CloudBase 首选 / Supabase 备选，账号注册与实名由机主本人操作；先按
   `docs/cloud-sync/README.md` 的 CloudBase spike 验证邮箱认证发信可用性，不行切 Supabase。
2. **实现平台适配器**：按 `Store` 接口接 CloudBase 集合或 Supabase Postgres+RLS；
   service_role 等高权限密钥只放服务端环境变量，代码层每条查询仍强制注入 `user_id`。
3. **幂等记录加密**：login/refresh 的幂等结果含 token，生产适配器必须加密落库（或只存于
   短 TTL 加密 KV）；本地 SQLite/内存为明文，仅限联调。
4. **限流共享存储**：当前限流是单进程内存固定窗；多实例生产需换平台 KV/DB 计数。
5. **邮件**：配置真实发件域名 SPF/DKIM/DMARC，`MAILER=smtp` 或平台邮件服务；
   关闭 `DEV_OUTBOX` 与 `AUTO_VERIFY_EMAIL`，验证邮件链接指向正式验证页/端点。
6. **HTTPS/HSTS**：域名绑证书，TLS 在平台/反代终止；本服务已发 HSTS 头，`servers` 占位域名换真实 dev/prod。
7. **密钥**：`JWT_SECRET` 用强随机值经平台密钥管理注入，禁止开发默认值；制定轮换预案（轮换即全员 access 失效、refresh 不受影响）。
8. **并发模型**：当前服务层用全局锁串行化请求保证幂等/LWW 原子性，适合单实例小流量；
   扩容前需把原子性下沉到数据库唯一约束/事务，并做并发压测。
9. **上线验收**：跑本目录测试 + `docs/cloud-sync/curl-tests.sh` 指向 dev 环境，
   再按 `docs/cloud-sync/README.md` 验收用例逐项核（跨用户 404、cursor 不漏不重、限流头、删账户级联）。
