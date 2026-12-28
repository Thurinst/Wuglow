-- 无感翻译云同步 V1 迁移（主选：Supabase Postgres + RLS）
-- 租户隔离在数据库层强制：每张业务表 enable RLS，policy 只允许 auth.uid()=user_id；
-- API 层查询再叠加 user_id 过滤。跨用户行对请求者不可见，API 统一返回 404，
-- 不区分“不存在/无权”，不泄露存在性。service_role 仅服务端使用，绕过 RLS 时
-- 必须在代码层强制注入 user_id（见部署说明）。
create extension if not exists pgcrypto;

create table if not exists public.users (
  id uuid primary key,
  email text not null unique,
  email_verified_at timestamptz,
  created_at timestamptz not null default now(),
  deleted_at timestamptz
);
create table if not exists public.devices (
  id text not null,
  user_id uuid not null references public.users(id) on delete cascade,
  device_name text, platform text,
  last_seen_at timestamptz, created_at timestamptz not null default now(),
  primary key (user_id, id)
);
create table if not exists public.user_settings (
  user_id uuid not null references public.users(id) on delete cascade,
  setting_key text not null check (char_length(setting_key) <= 128),
  setting_value jsonb not null,
  updated_at timestamptz not null default now(),  -- 服务端生成，LWW 依据
  device_id text,
  primary key (user_id, setting_key)
);
create table if not exists public.translation_history (
  id uuid not null,
  user_id uuid not null references public.users(id) on delete cascade,
  source_text text not null check (char_length(source_text) <= 10000),
  translated_text text not null check (char_length(translated_text) <= 10000),
  source_lang text not null, target_lang text not null,
  app_context text check (char_length(app_context) <= 128), -- 仅 App 标识；无 context_text 列，结构上不落库
  client_created_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),  -- 服务端生成，cursor/LWW 依据
  device_id text not null,
  deleted_at timestamptz,
  idempotency_key uuid not null,
  primary key (user_id, id),
  unique (user_id, idempotency_key)
);
create index if not exists idx_history_cursor on public.translation_history (user_id, updated_at, id);
create table if not exists public.sync_state (
  user_id uuid not null references public.users(id) on delete cascade,
  device_id text not null,
  last_pull_at timestamptz, last_push_at timestamptz,
  primary key (user_id, device_id)
);
create table if not exists public.audit_log (
  id bigint generated always as identity primary key,
  user_id uuid, source text, endpoint text, result text,
  created_at timestamptz not null default now()  -- 不记原文全文
);
create table if not exists public.refresh_tokens (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.users(id) on delete cascade,
  token_hash text not null unique,  -- 只存哈希
  expires_at timestamptz not null, revoked_at timestamptz,
  created_at timestamptz not null default now()
);
create table if not exists public.idempotency_keys (
  user_id uuid not null, idempotency_key uuid not null,
  endpoint text not null, response_status int not null, response_body jsonb not null,
  created_at timestamptz not null default now(),
  primary key (user_id, idempotency_key)
);

alter table public.users enable row level security;
alter table public.devices enable row level security;
alter table public.user_settings enable row level security;
alter table public.translation_history enable row level security;
alter table public.sync_state enable row level security;
alter table public.audit_log enable row level security;
alter table public.refresh_tokens enable row level security;
alter table public.idempotency_keys enable row level security;

create policy own_users on public.users for all using (auth.uid() = id) with check (auth.uid() = id);
create policy own_devices on public.devices for all using (auth.uid() = user_id) with check (auth.uid() = user_id);
create policy own_settings on public.user_settings for all using (auth.uid() = user_id) with check (auth.uid() = user_id);
create policy own_history on public.translation_history for all using (auth.uid() = user_id) with check (auth.uid() = user_id);
create policy own_sync on public.sync_state for all using (auth.uid() = user_id) with check (auth.uid() = user_id);
-- audit_log / refresh_tokens / idempotency_keys：无 policy = 仅 service_role 可达

-- tombstone 90 天物理清理 + 幂等键 24h 清理：Supabase pg_cron 每日执行
-- select cron.schedule('cloud-sync-cleanup','17 3 * * *', $$
--   delete from public.translation_history where deleted_at < now() - interval '90 days';
--   delete from public.idempotency_keys where created_at < now() - interval '24 hours';
-- $$);
-- CloudBase 适配：同名字段建集合，安全规则 {"read":"auth.uid==doc.user_id","write":"auth.uid==doc.user_id"}，
-- 唯一索引 (user_id,idempotency_key)、复合索引 (user_id,updated_at,id)，定时触发器做 90 天清理。
-- Cloudflare D1 适配：同表结构（uuid/text、jsonb→text、timestamptz→text ISO8601），无 RLS，
-- 隔离在 Worker 查询层强制注入 user_id，Cron Trigger 做清理。接口契约不变。
