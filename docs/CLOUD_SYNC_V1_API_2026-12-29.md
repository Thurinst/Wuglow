# 无感翻译云同步 V1 接口文档与默认决策

状态：草案，待机主确认后写代码。本轮不写后端、不接 APP UI。
范围：邮箱登录 + 设置同步 + 历史同步。不做微信登录、MCP、翻译代理、L1/L2 记忆聚合。

## 默认决策（blocker 先行）

| # | 问题 | 默认决策 | 理由 |
|---|---|---|---|
| D1 | 平台 | 首选腾讯云 CloudBase 免费体验环境（云函数+云数据库+邮箱认证）；若邮箱发信/认证受限，切 Supabase（Auth+Postgres+RLS）或 Cloudflare（Workers+D1+Resend 发信） | 接口层与平台解耦，适配层隔离，切换不改客户端契约 |
| D2 | Token | Access JWT 15 分钟 + Refresh 30 天轮换，refresh 只存哈希，登出/改密吊销全部 refresh | Bearer JWT，客户端存 Keychain，服务端不存明文密码（托管 Auth 或 bcrypt/argon2） |
| D3 | 未验证邮箱 | 可登录但同步接口返回 403 forbidden（code=email_not_verified），验证后放行 | 防垃圾账号占用同步资源 |
| D4 | 设置冲突 | LWW 按 updated_at，相等时 device_id 字典序大者胜；返回 server_updated_at | 简单确定性 |
| D5 | 历史冲突 | 客户端 UUID 主键 + idempotency_key 唯一约束；同 id 更新按 updated_at LWW；删除 tombstone 保留 90 天后物理清理 | 重复提交不重复插入，多设备收到删除 |
| D6 | 增量拉取 | cursor = (updated_at,id) 复合游标，limit 默认 20 上限 100；last_sync_at 仅作提示，cursor 为准 | 防时钟漂移漏数据 |
| D7 | 隐私 | 默认不同步 context_text 全文；敏感 App 历史不上传（客户端拦截+服务端字段白名单，收到 context_text 直接丢弃不落库）；审计日志不记原文 | 与本地隐私修复一致 |
| D8 | 限流 | 登录 5 次/分钟/IP+邮箱；写接口 60 次/分钟/用户；读 120 次/分钟/用户；超限 429 rate_limited 带 Retry-After | 防爆破与滥用 |
| D9 | 租户隔离 | 所有业务表 user_id 强制过滤（CloudBase 安全规则 / Supabase RLS / D1 查询层强制注入），跨用户返回 404 不泄露存在性 | 安全底线 |
| D10 | 账户删除/导出 | DELETE /account 级联删除或匿名化（30 天冷静期可选，默认立即级联）；GET /account/export 导出全部设置+历史 JSON | 合规 |
| D11 | 错误格式 | {error:{code,message,retryable}}，code ∈ invalid_argument/unauthorized/forbidden/not_found/conflict/rate_limited/internal | 统一 |
| D12 | 幂等 | 所有写接口支持 Idempotency-Key 头或 body idempotency_key，24h 内同键同结果 | 弱网重试安全 |
| D13 | TLS | 全站 HTTPS，HSTS；客户端证书校验不关闭 | 必开 |

## 接口清单

认证：POST /auth/register、/auth/login、/auth/refresh、/auth/logout、/auth/password/reset/request、/auth/password/reset/confirm
设置：GET /settings、PUT /settings
历史：POST /history/batch、GET /history?cursor=&limit=、DELETE /history/{id}
同步状态：GET /sync/state、PUT /sync/state
账户：GET /account/export、DELETE /account
健康：GET /health

OpenAPI 3.0 草案见同目录 cloud-sync-v1.openapi.yaml。

## 数据库最小表

- users(id, email unique, password_hash 或托管映射, email_verified_at, created_at, deleted_at)
- devices(id, user_id, device_name, platform, last_seen_at, created_at)
- user_settings(user_id, setting_key, setting_value JSON, updated_at, device_id, PK(user_id,setting_key))
- translation_history(id UUID, user_id, source_text, translated_text, source_lang, target_lang, app_context, created_at, updated_at, device_id, deleted_at, idempotency_key, UNIQUE(user_id,idempotency_key), INDEX(user_id,updated_at,id))
- sync_state(user_id, device_id, last_pull_at, last_push_at, PK(user_id,device_id))
- audit_log(id, user_id, source, endpoint, result, created_at) — 不记原文全文
- refresh_tokens(id, user_id, token_hash, expires_at, revoked_at)（托管 Auth 时可省）

迁移 SQL 在确认平台后按 CloudBase 集合规则 / Postgres / D1 三选一交付。

## 平台适配

- CloudBase：云函数做 API 层，云数据库集合 + 安全规则按 user_id 隔离，邮箱认证走 CloudBase Auth；发信受限则外接 Resend/SES 只发验证与重置邮件。
- Supabase：Auth 邮箱验证开箱，Postgres+RLS 天然隔离，Edge Functions 做限流/幂等。
- Cloudflare：Workers API + D1 + KV 存 refresh/限流计数，Resend 发信；隔离靠查询层强制 user_id。

三者共用同一 OpenAPI 契约，客户端零改动。

## 验收用例

1. 注册→验证邮件→未验证同步 403→验证后同步成功
2. 登录/刷新轮换/登出后 refresh 失效/密码重置全流程
3. 未授权 401；跨用户读改删返回 404 且数据不可见
4. 多设备增量拉取 cursor 不漏不重；删除后他设备收到 tombstone
5. 同 idempotency_key 重复上传不重复插入；设置 LWW 冲突晚者胜
6. 登录/写限流触发 429；敏感字段 context_text 不落库不返回
7. 导出完整；删账户级联后登录失败、数据不可见

## 待机主确认

D1 平台顺序、D3 未验证策略、D5 tombstone 保留期、D10 删账户冷静期。确认后交付迁移 SQL、后端目录、部署说明与 curl 测试脚本再写代码。
