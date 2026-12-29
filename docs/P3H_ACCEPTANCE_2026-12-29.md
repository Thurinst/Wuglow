# p3h 验收：账户与云同步 APP 接入（阶段 E）

日期：2026-12-29。依据 `docs/cloud-sync/openapi.yaml`。
不发布 2.3.0、不生产部署；候选包 `Wuglow-2.3.0-p3h.zip` 待 p3g/p3h CI
全绿后由 CI 检查任务放下载文件夹。

## 实现

- `mac-无感翻译/TranslateApp/Data/CloudSyncClient.swift`（Foundation，
  数据层单测可跑，传输层可注入）：
  - 账户：邮箱注册 / 登录 / `GET /auth/me` 状态刷新 / 重发验证邮件 /
    密码重置（请求邮件 + 凭令牌确认，重置后本地登出）/ 登出（吊销
    refresh，离线也清本地会话）/ 删除账户（`confirm:true`，清会话并关
    同步开关，本机数据保留）。
  - Token：access/refresh 只存 Keychain（`SecretMigration.save` 回读
    验证，失败不回退明文）；UserDefaults 只存非机密标记（已登录/邮箱/
    已验证/开关/上次同步/cursor/device id）。401 自动 refresh 轮换重试
    一次；refresh 失效清会话要求重登。
  - 服务器地址：默认占位 `https://dev.sync.example.com/v1`，设置页可改；
    占位未改时不发任何请求并明示未配置；只接受 https（本机联调允许
    http://localhost / 127.0.0.1）。写接口带 `Idempotency-Key`，
    全部请求带 `X-Device-Id`，超时 15s。
  - 手动同步（开关默认关，不自动后台同步）：拉设置（与本地备份同一
    37 键允许清单 fail-closed，机密键/清单外/非法枚举挡下，
    clipboardWatch 不因同步自动开启）→ 推合并后设置 → 本地已删的
    已同步历史发 tombstone 删除 → 历史分批（100/批）推送 → cursor
    增量拉全部分页后一次性合并落本地（id 并集、tombstone 删、
    同原文去重收藏取或、上限 500 收藏全保留）。
  - 离线/失败：只报状态（未验证邮箱 403、429 带 Retry-After、离线
    明示本地未改动），历史合并只在全部拉取成功后落本地，本地翻译/
    历史/记忆不受影响。`context_text` 本地模型不存在，天然不上传；
    记忆库与 API Key 不同步。
- 设置页新增「账户与云同步」卡（备份与恢复之后）：服务器地址+保存、
  邮箱/密码、登录/注册、验证提示+重发+刷新状态、忘记密码（发邮件/
  凭令牌重置）、同步开关、立即同步、登出、删除账户（二次确认）、
  状态行（未配置/未登录/已登录未验证/已验证/上次同步）。
  打开设置页只读非机密标记，不读钥匙串、不发请求。
- `HistoryStore.applySyncedRecords`：合并结果一次性落本地并通知刷新。
- 编译清单同步：`build.sh`、`.github/workflows/test.yml`、
  `Tests/run_tests.sh`（单测 + 整包 diag）均加入 CloudSyncClient.swift；
  Xcode 工程为文件夹同步引用，新文件自动纳入。

## 单测（Tests/main.swift 新增云同步段，假传输层不联网）

服务器地址 https 校验与 localhost 例外、邮箱/密码校验、占位地址零请求、
注册/登录/me 与 token 只进 SecretStore 且 defaults 无明文、写接口
Idempotency-Key 与 Bearer 头、401 refresh 轮换重试、同步设置允许清单
（clipboardWatch 不自动开、apiKey 不应用不推送）、历史推送/拉取/
tombstone/本地删除传播/cursor 落存、离线不 apply 本地、
email_not_verified 识别、重置请求+删账户清会话、mergeHistory
同原文去重保收藏。

## 未做/边界

- 无真实服务器：默认占位地址，联调需机主提供部署后的 dev 地址填入
  设置页（本轮不生产部署）；真机验收待机主（注册→验证→同步全流程、
  设置页视觉、钥匙串授权弹窗）。
- 不自动后台同步（手动「立即同步」）；收藏状态不进云端 schema
  （openapi 历史无 favorite 字段），跨设备收藏不互通，本机收藏合并时保留。
- 设置冲突以同步时服务端 LWW 为准（先拉后推合并集）。
