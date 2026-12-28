# 本地备份 V1（导出 / 导入 / 回滚）

状态：设计定版待实现（阶段 C/D 审计产物，2026-12-29）。本轮只写文档，不改 Swift。
格式细节见 `BACKUP_FORMAT_SPEC.md`，数据模型见 `DATA_MODEL.md`（三者冲突时以
`BACKUP_FORMAT_SPEC.md` 的格式条款与本文的产品语义为准，`DATA_MODEL.md` 描述现状）。

## 1. 目标与非目标

目标：用户换机、重装、升级前，能把无感翻译（Wuglow，Bundle ID
`com.pudding.wuganfanyi`）的全部本地数据导出为一个 ZIP 文件，并在另一台 Mac
或同一台 Mac 上安全恢复；导入失败或后悔时能一键回到导入前状态。

非目标（V1 不做）：

- 不做云同步、不做自动定时备份、不做增量备份（云同步另见
  `CLOUD_SYNC_V1_API_2026-12-29.md`，其数据模型与本文的合并规则须对齐，见 §9）。
- 不备份 API Key 等机密（见 §3.3）；恢复后用户需重新填写，UI 必须明示。
- 不做备份文件加密。ZIP 内含历史原文与上下文，属敏感文件，导出时必须提示
  用户妥善保管；manifest 预留 `encryption` 字段，V2 再做口令加密。
- 不迁移 macOS 系统权限（辅助功能、屏幕录制 TCC 授权）与开机自启注册状态
  本体；恢复后按设置值重新注册/引导授权（见 §6.4）。

## 2. 现状审计结论（备份范围的依据）

审计对象：`mac-无感翻译/TranslateApp/` 全部 Swift 源码（2026-12-29 快照）。
持久化分布在四处，缺一不可：

| # | 存储 | 位置 | 内容 | 权威性 |
|---|---|---|---|---|
| 1 | SQLite | `~/Library/Application Support/无感翻译/TranslationMemory/memory.db`（WAL 模式，`Database.swift:84-86`） | Schema v3、24 张表（见 `DATA_MODEL.md`） | 记忆/事件/术语/纠错的唯一底账 |
| 2 | JSON 文件 | `~/Library/Application Support/无感翻译/history.json`（`HistoryStore.swift:68-72`） | 历史记录+收藏，上限 500 条 | **主窗口历史 UI 的活数据源**，与 DB 内 `translation_history` 表是双轨（见 §2.1） |
| 3 | UserDefaults | `com.pudding.wuganfanyi` 偏好域 | 引擎/语言/快捷键/Soul 偏好等约 40 个键（清单见 §3.2） | 设置的活数据源 |
| 4 | Keychain | service `com.pudding.wuganfanyi`（`KeychainStore.swift:32`） | `apiKey` / `deepLKey` / `deepSeekTTSKey` 三个机密 | 机密，**不进备份** |
| 5 | 派生文件 | `TranslationMemory/{MEMORY,STYLE,PROFILE}.md` | 记忆 Markdown 摘要（`MemoryMarkdown.swift:19`） | 派生，可重生成 |
| 6 | 缓存文件 | `~/Library/Application Support/无感翻译/TTSCache/*.wav`（上限 300 个，`SpeechService.swift:503,568-583`） | DeepSeek TTS 合成音频 | 缓存，可重合成（收费） |
| 7 | 迁移备份 | `TranslationMemory/memory-backup-<时间戳>.db`（`Database.swift:262-268`） | 每次 schema 迁移前的整库快照 | 内部回滚点，不进用户备份 |

### 2.1 必须正视的双轨问题

- `history.json` 是历史/收藏的实际读写源（`HistoryStore` 全量读写、500 条上限、
  按原文去重计数）；DB 的 `translation_history` 表只承接过一次旧 JSON 导入
  （`Repositories.swift:613-652`，`meta.legacy_history_imported` 标记），此后
  新历史**不写 DB**。只备 DB 会丢全部近期历史与收藏，只备 JSON 会丢记忆底账。
  V1 备份必须两者都带，导入合并规则分别定义（`BACKUP_FORMAT_SPEC.md` §7）。
- 设置同样双轨：翻译/Soul 设置在 UserDefaults；记忆采集/检索开关与当前领域在
  DB `user_preferences`（`memory_collect_enabled` / `memory_retrieval_enabled` /
  `teach_domain`）。备份须覆盖两边，导入时分别落位。
- 删除语义不完整（影响备份内容预期）：`deleteAllMemory()`
  （`MemoryService.swift:806-818`）清 DB 内 13 张表，但**不清 `history.json`**、
  不清词形五层与 `domains`/`excluded_apps`/`user_preferences`。即用户"删除全部
  记忆"后导出的备份仍可能含完整历史。V1 不改此语义，但导出确认框须列明
  实际包含的类别与条数，让用户看见自己在备份什么（见 §5.1）。

### 2.2 已有可复用能力

- `Database.backup()` 已用 SQLite Online Backup API 做一致性快照，
  `restore(from:)` 做整文件替换+完整性检查，`migrate()` 有迁移前备份+
  磁盘空间预检（库大小 2 倍+50MB）+备份校验。V1 导出/回滚直接复用这三件，
  不另写拷贝逻辑；但 `restore()` 目前不保留被替换的旧库，导入回滚需在
  调用方先做快照（见 §6.2），不得直接拿用户备份覆盖现库。
- 事件导入已有幂等先例：`importEventsJSON` 以 `request_id` 唯一索引
  `INSERT OR IGNORE` 并重算 L1（`MemoryService.swift:878` 起）。合并模式
  沿用同一原则：L0 事件只追加、按 ID 去重、派生层重算不信任导入值。

## 3. 数据清单：纳入 / 排除

### 3.1 纳入（默认全选，用户可在导出时取消类别）

| 类别 ID | 内容 | 来源 | 说明 |
|---|---|---|---|
| `database` | `memory.db` 一致性快照（全部 24 表，含事件/记忆/术语/纠错/复习/排除名单/偏好表） | Online Backup API 快照 | 含 `translation_cache` 与派生表原样带走（覆盖模式可直接用；合并模式只取权威表，见格式规范 §7.2） |
| `history` | `history.json` 原文件（历史+收藏+计数） | 文件拷贝（导出前 flush） | 与 DB 内 `translation_history` 并存，互不替代 |
| `settings` | UserDefaults 允许清单键（§3.2）序列化为 `settings.json` | 逐键读取、带类型 | 不导出整个 plist，避免带入系统/机密残留键 |
| `markdown` | `MEMORY.md` / `STYLE.md` / `PROFILE.md`（导出时现场重生成） | `MemoryMarkdownExporter` | 派生摘要，供人阅读/给其他 Agent；导入时不回写 DB，恢复后由 DB 重生成覆盖 |

### 3.2 settings 允许清单（UserDefaults 键）

以下键全部纳入（缺失即未设置，导入时保持缺失=默认值，不写假值）：

- 引擎与接口：`engine`、`apiBaseURL`、`model`、
  `engineEnabled_googleFree`、`engineEnabled_openAI`、`engineEnabled_deepL`
- 语言与行为：`autoDetect`、`fixedSource`、`fixedTarget`、
  `autoTranslateOnSelect`、`dragSelectEnabled`、`doubleClickSelectEnabled`、
  `showOriginal`、`popupShowExplanation`、`showPopButton`、
  `recordSelectionHistory`、`clipboardWatch`、`clipboardFallback`
- 朗读：`autoSpeak`、`speechEngine`、`speechVoice_zh`、`speechVoice_en`、
  `englishAccent`、`deepSeekVoice`
- 通用：`launchAtLogin`、`showStatusBarName`、`autoCheckForUpdates`
- 快捷键：`hotkey_selection`、`hotkey_input`、`hotkey_screenshot`、
  `hotkey_silentOCR`（值格式 `"keyCode,modifierRawValue"`）
- Soul 偏好：`soul_accuracy_first`、`soul_keep_terminology`、
  `soul_show_alternatives`、`soul_formal_style`、`soul_explain_when_needed`、
  `soul_use_memory`

实现要求：允许清单在代码中为单一常量表（键名+类型+校验规则），导出与导入
共用；新增设置键时必须同步登记，未登记者默认不进备份（fail-closed）。
导入时逐键做类型与取值校验（枚举键只接受已知 rawValue，快捷键须可解析），
非法值跳过并计入导入报告，不整包失败。

### 3.3 排除（永不进备份，manifest 中明示）

| 内容 | 理由 | 恢复后处理 |
|---|---|---|
| Keychain 三机密 `apiKey`/`deepLKey`/`deepSeekTTSKey` | 机密不落明文文件；ZIP 无加密 | UI 列出待重新填写的 Key（依据备份中 `engine` 等设置推断需要哪些），不假装已恢复 |
| UserDefaults 旧明文机密键 `apiKey`/`deepLKey`/`deepSeekTTSKey`（迁移残留） | 同上；正常情况下迁移后已被删除（`TranslationService.swift:119,136`） | 导出时若发现残留，跳过并在报告中警告用户该机存在明文残留 |
| `secretConfigured_*` 标记 | 非机密但与本机 Keychain 绑定；导入为 true 会误导 UI 以为已配置 | 导入后按本机 Keychain 实际状态重算（无 Key 即 false） |
| `TTSCache/*.wav` | 缓存，可重合成；体积大且含朗读文本的音频 | 不恢复；首次朗读重新合成（DeepSeek 收费，设置页已有清除/说明口径） |
| `memory.db-wal` / `-shm` | WAL 临时文件，快照已包含其内容 | 快照导出，禁止直接拷贝活库文件 |
| `memory-backup-*.db` 迁移快照、回滚点 | 内部机制，嵌套备份无意义 | 不带；目标机导入时自建回滚点 |
| `permissionPrompted`、`updatePermissionPrompted_*`、`clipboardPrivacyMigrationVersion` | 本机一次性提示/迁移标记，与目标机状态无关 | 目标机按自身状态走；注意 `clipboardWatch` 本身在允许清单内，若导入为 true 须二次确认（§6.4） |
| `historyPanelWidthV2` 等窗口几何 | 本机 UI 状态 | 不恢复，用默认值 |
| 剪贴板内容、截图、OCR 中间结果、更新下载的 DMG/脚本（临时目录） | 临时数据 | — |
| 设备名、用户名、主机名、绝对路径 | 隐私；备份文件可能被转发 | manifest 不记录（见格式规范 §4） |
| 内置词库 `lexicon.tsv`、App 本体与图标 | 随 App 发布 | — |

## 4. 三种导入模式

导入入口统一先做**只读校验+预览**（格式规范 §6），展示：备份时间、来源
App 版本、schema 版本、各类别条数（事件/词条/历史/收藏/术语/纠错）、
与本机现状的对比，然后由用户选模式。默认模式为「合并导入」。

### 4.1 模式 A：覆盖恢复（replace）

语义：本机数据整体回到备份时刻。适用于换机恢复、重装恢复、回滚到旧备份。

- `memory.db` 整文件替换（走快照校验后原子替换）；`history.json` 整文件替换。
- settings 允许清单键：备份中有的写入，备份中没有的**删除**（回到默认值），
  保证与备份机一致；清单外键不动。
- 备份中未包含的类别（如导出时取消了 `history`）：本机对应数据**保持不变**，
  预览中必须逐项标明"将覆盖 / 保持不变"，禁止静默清空未包含类别。
- 删除忠实性：只有覆盖模式能忠实恢复"备份时已删除"状态；合并模式不能
  传播删除（无 tombstone，见 §9），预览文案须说明。

### 4.2 模式 B：合并导入（merge）

语义：把备份数据并入本机现有数据，不删除本机已有内容。适用于两台机器
各用一段时间后汇合、或从旧备份找回误删词条。

- DB：只合并权威表（事件、术语、纠错、记忆记录/记忆点、领域、排除名单、
  复习计划、词形五层、DB 历史、偏好表），派生表（`term_state` 等）与
  `translation_cache` 不导入、合并后全量重算/清空。逐表冲突规则见
  格式规范 §7.2，核心原则：事件按 `request_id`/`id` 去重只追加；
  用户指定 > 用户确认 > 系统推断；被拒绝的候选（rejected）胜过 pending；
  排除名单取并集（隐私从严）；词形五层按自然键对齐并重映射 ID。
- `history.json`：按原文合并，收藏取或、计数取大、时间取新；合并后超
  500 条上限时保留全部收藏+最近的非收藏，被截断条数写入导入报告
  （禁止静默丢弃）。
- settings：**不覆盖本机已设置的键**，只补本机缺失的键（本机现状优先，
  因为 defaults 无时间戳无法判新旧）；报告列出补入与跳过的键。
  例外：`clipboardWatch` 即使本机缺失也不自动补入 true（隐私默认关）。

### 4.3 模式 C：选择性导入（selective）

语义：用户勾选类别子集，每个类别独立选择覆盖或合并。适用于只恢复设置、
只找回术语表等场景。类别与可选策略：

| 类别 | 覆盖 | 合并 | 依赖 |
|---|---|---|---|
| `settings` | ✓（§4.1 语义） | ✓（§4.2 语义） | 无 |
| `history` | ✓ | ✓ | 无 |
| `database` | ✓ | ✓ | 无（DB 内含偏好表，与 `settings` 类别独立） |
| `markdown` | — | — | 仅供查看，永不导入回写 |

注：DB 内部不再细拆到表级选择（事件与记忆强耦合，拆开会产生孤儿引用）；
"只恢复术语"这类需求由合并模式+冲突规则覆盖，不单独开表级入口。

## 5. 导出流程

1. 前置：DataLayer 已就绪（`isReady`）；未就绪时禁用导出并说明原因，
   不导出半成品。导出期间暂停新的事件写入（或接受快照时刻一致性：
   Online Backup 快照本身一致，`history.json`/`settings` 为读取时刻值，
   三者时间差在 manifest `created_at` 语义内可接受，UI 不承诺跨文件
   事务一致）。
2. 确认框：列明将包含的类别与条数、明确"不含 API Key"、提示文件含
   历史原文须妥善保管。用户可取消 `markdown` 类别（默认包含）。
3. 生成：临时目录组装 → DB 快照 → 拷贝 history → 序列化 settings →
   重生成 markdown → 写 manifest 与 checksums → 打 ZIP → 对成品 ZIP
   做一次自校验（按导入校验流程只读跑一遍）→ 原子移动到用户选定位置。
   任一步失败删除临时文件并报告，不留半成品 ZIP。
4. 文件名：`Wuglow-Backup-YYYYMMDD-HHmmss.zip`（本地时间），保存面板默认
   文档目录。重名由保存面板处理，不静默覆盖。
5. 完成报告：文件路径、大小、各类别条数、"API Key 未包含"提醒。

## 6. 导入流程与安全回滚

### 6.1 校验与预览（只读，零写入）

按格式规范 §6 全量校验：ZIP 结构安全、manifest 合法、checksums 全对、
DB 快照完整性与 schema 版本兼容、settings/history 可解析。任一硬错误
整包拒绝并说明原因，本机数据零改动。校验通过才进入模式选择与预览。

版本兼容：备份 schema 版本 ≤ 本机 `Schema.currentVersion` 时可导入
（低版本 DB 在覆盖/合并前先在暂存区迁移到当前版本，复用现有迁移链）；
高于本机版本（备份来自更新的 App）拒绝导入并提示先升级 App，
禁止降级打开高版本库。

### 6.2 回滚点（导入前自动快照）

用户确认导入后、任何写入之前，先把**本机现状**做成回滚点：

- 位置：`TranslationMemory/rollback/<时间戳>/`，含 `memory.db` 快照、
  `history.json` 拷贝、`settings.json`（允许清单）、`rollback.json`
  （创建时间、触发原因=导入文件名与模式、App/schema 版本）。
- 回滚点生成失败（磁盘不足等）则中止导入，不带病写入。磁盘预检沿用
  迁移口径：可用空间 ≥（现库+备份库）×2 + 50MB。
- 保留最近 3 个回滚点，更旧的在新回滚点成功后清理；设置页提供
  "恢复到导入前状态"入口（列出回滚点时间与原因），恢复本身也先对
  当前状态再做一个回滚点（可反悔的反悔）。
- 回滚点与迁移快照 `memory-backup-*.db` 是两套机制，互不清理。

### 6.3 执行与验证（暂存区 + 原子切换）

1. 解压到暂存目录（`TranslationMemory/import-staging-<uuid>/`），
   在暂存区完成全部校验、DB 迁移、合并计算（合并在现库的副本上做，
   不直接改活库）。
2. 暂停数据层写入（事件采集排队或丢弃并计数，翻译主流程不受影响；
   历史写入暂停，导入期间的新翻译历史在切换后补记或明确丢弃并告知，
   实现时二选一并写进验收用例，禁止静默丢失无说明）。
3. 原子切换：关闭 DB → 替换 `memory.db`（清 `-wal`/`-shm`）→ 替换
   `history.json`（原子写）→ 写 settings → 重开 DB 并完整性检查 →
   重算派生层（`recomputeAllTerms`）→ 清 `translation_cache` →
   重生成 markdown → 刷新 UI（历史列表、设置页、记忆面板）。
4. 任一步失败：自动用 §6.2 回滚点恢复全部三处（DB/history/settings），
   恢复后完整性检查，报告"导入失败，已恢复导入前状态"及失败原因。
   自动回滚也失败时保留回滚点目录并给出手动恢复指引路径，不删证据。
5. 成功报告：模式、各类别新增/跳过/冲突条数、被截断历史条数、
   待重新填写的 API Key 清单、回滚点位置与保留说明。

### 6.4 导入后处理

- API Key：按备份 settings 推断所需 Key（引擎=openAI 需 `apiKey`，
  deepL 需 `deepLKey`，朗读引擎=deepseek 需 `deepSeekTTSKey` 或可复用的
  DeepSeek `apiKey`），本机 Keychain 无对应项时在报告与设置页提示补填；
  `secretConfigured_*` 按本机实际重算。
- `clipboardWatch=true` 被导入（覆盖模式）：二次确认弹窗说明复制翻译
  将监听剪贴板，用户拒绝则该键落 false，其余照常。
- `launchAtLogin` 与导入值不一致时按导入值重新 `SMAppService`
  注册/注销，失败只提示不回滚数据。
- 快捷键与系统/其他 App 冲突不做检测（与现状一致），导入值原样生效。
- 权限（辅助功能/屏幕录制）不随备份迁移，换机后走现有授权引导。

## 7. UI 落点（建议，实现时可调）

设置页新增「备份与恢复」区：导出备份… / 导入备份… / 恢复到导入前状态
（回滚点列表）/ 上次导出时间。导入走三步向导：选择文件→校验预览与
模式选择→执行与报告。所有破坏性动作（覆盖、回滚）用现有确认弹窗规范
（原位按钮+确认弹窗，不加锁）。

## 8. 验收用例（实现时逐条过）

1. 导出→同机覆盖导入：历史/收藏/记忆/术语/设置与导出时一致；
   API Key 仍可用（本机 Keychain 未被动过）。
2. 导出→新机（空数据）覆盖导入：数据完整，报告提示补填 Key，
   补填前 Google 免费引擎可正常翻译。
3. 合并导入同一备份两次：第二次新增条数为 0（幂等），计数不翻倍。
4. 合并两台各有数据的备份：事件并集、收藏并集、被拒候选不复活、
   排除名单并集、历史超 500 截断有报告。
5. 篡改 ZIP 内任一文件：校验拒绝，本机零改动。
6. 备份 schema 高于本机：拒绝并提示升级；低于本机：暂存区迁移后导入成功。
7. 导入中途模拟失败（暂存区损坏/磁盘不足）：自动回滚到导入前，
   数据与导入前一致，翻译主流程可用。
8. 导入后手动回滚：回到导入前状态；再次回滚可回到导入后状态。
9. 导出文件不含任何 API Key 明文（全文搜索三机密值无命中）、
   不含设备名/用户名/绝对路径。
10. `clipboardWatch=true` 覆盖导入出现二次确认；拒绝后其余数据正常导入。

## 9. 与云同步的关系

云同步 V1（`CLOUD_SYNC_V1_API_2026-12-29.md`）只同步设置+历史，
其冲突规则（设置 LWW、历史 UUID+ tombstone）与本地合并不同：
本地合并是无时间戳条件下的保守规则（本机优先、只追加）。
两条线共用同一数据模型（`DATA_MODEL.md` §8 列出同步就绪缺口：
多数表无 `updated_at`/`deleted_at`/`device_id`，`history.json` 无
更新时间）。若先做云同步，schema 须先升 v4 补齐这些字段，
本地合并规则随之升级为 LWW+tombstone；V1 备份格式通过
`backup_format_version` 演进，不要求旧 App 读新格式。
