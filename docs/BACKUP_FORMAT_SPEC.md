# 备份文件格式规范（Wuglow Backup Format v1）

状态：设计定版待实现（2026-12-29）。产品语义见 `LOCAL_BACKUP_V1.md`，
数据模型见 `DATA_MODEL.md`。本文是格式的唯一权威：实现与校验都以本文为准。

## 1. 总则

- 备份文件是一个 ZIP 归档，扩展名 `.zip`，建议名
  `Wuglow-Backup-YYYYMMDD-HHmmss.zip`。导入不依赖文件名，只认内容。
- `backup_format_version = 1`。格式演进规则：新增可选文件/字段不升版本；
  删除或改变既有字段语义、改变合并规则必须升版本。旧 App 遇到更高
  `backup_format_version` 必须拒绝导入并提示升级，禁止猜测解析。
- 归档内所有文本文件 UTF-8、LF 换行；JSON 键排序输出（sortedKeys），
  时间一律 ISO 8601 UTC（`2026-12-29T01:05:11Z`），不带本地时区。
- 归档不含机密、不含设备标识（设备名/用户名/主机名/绝对路径）。

## 2. ZIP 结构

```
Wuglow-Backup-20261229-010511.zip
├── manifest.json          # 必需，格式与内容清单（§4）
├── SHA256SUMS             # 必需，全部文件的 SHA-256（§5）
├── database/
│   └── memory.db          # 类别 database：SQLite 一致性快照
├── history/
│   └── history.json       # 类别 history：原样拷贝
├── settings/
│   └── settings.json      # 类别 settings：允许清单键（§3.3）
└── markdown/              # 类别 markdown（可选，派生摘要）
    ├── MEMORY.md
    ├── STYLE.md
    └── PROFILE.md
```

规则：

- 路径一律相对、正斜杠、无 `..`、无绝对路径、无符号链接、无空目录条目
  以外的冗余条目。出现清单外文件：忽略但计入校验警告（前向兼容），
  出现路径穿越/符号链接/重复条目：整包拒绝。
- 压缩：DEFLATE 即可（`memory.db` 已是二进制，不要求 store）。
  条目顺序固定：`manifest.json`、`SHA256SUMS`、其余按路径字典序，
  便于人工检查与确定性测试。
- 解压安全上限（防 zip bomb）：单文件解压后 ≤ 2 GiB，全部文件合计
  ≤ 4 GiB，文件数 ≤ 64，压缩比 > 100:1 的条目拒绝。超限整包拒绝。
- 类别可缺省（导出时用户取消），但 `manifest.json` 与 `SHA256SUMS`
  必需，且至少包含 `database`/`history`/`settings` 之一。

## 3. 各载荷定义

### 3.1 `database/memory.db`

- 必须由 SQLite Online Backup API 从活库生成一致性快照
  （现有 `Database.backup(to:)`），禁止直接拷贝活库文件及其
  `-wal`/`-shm`。
- 快照的 `PRAGMA user_version` 即备份 schema 版本，须与 manifest
  `schema_version` 一致，不一致整包拒绝。
- 快照须通过 `PRAGMA integrity_check = ok`（导出自校验与导入校验都查）。
- 导出前不做 VACUUM（避免改变页布局与耗时）；快照含全部 24 表原样，
  包括派生表与 `translation_cache`——覆盖模式直接使用，合并模式按
  §7.2 只取权威表。`client_quota`、`user_profile_snapshots` 现为空表
  预留（见 `DATA_MODEL.md`），原样带走不特殊处理。

### 3.2 `history/history.json`

- `history.json` 原文件字节拷贝，不转码、不重排。结构为
  `[HistoryRecord]`（`id/source/translation/engine/date/favorite/
  sourceLang/targetLang/count`，`HistoryStore.swift:12-54`），
  `date` 为 JSON 数字（`Date` 的 Codable 默认编码，自 2001-01-01
  起秒数）——导入方必须用同一解码方式，禁止按 Unix 时间戳误读。
- 导出时记录条数与收藏数进 manifest；导入校验时能解码且条数一致，
  否则整包拒绝（不做部分抢救，避免静默丢历史）。

### 3.3 `settings/settings.json`

结构：键名 → `{type, value}`，只含允许清单内、且导出机上实际存在的键
（清单见 `LOCAL_BACKUP_V1.md` §3.2）。`type` ∈ `bool|string|double`，
与 UserDefaults 原生类型一致。示例：

```json
{
  "autoDetect": {"type": "bool", "value": true},
  "engine": {"type": "string", "value": "openAI"},
  "hotkey_selection": {"type": "string", "value": "2,524288"},
  "soul_accuracy_first": {"type": "bool", "value": true}
}
```

- 禁止出现清单外键；导入方遇到清单外键跳过并警告（前向兼容新设置），
  遇到机密键名（`apiKey`/`deepLKey`/`deepSeekTTSKey`/
  `secretConfigured_*`）整包拒绝——正常导出永不产生，出现即视为
  篡改或第三方工具伪造，不予信任。
- 枚举类字符串（`engine`、`speechEngine`、`englishAccent`、
  `deepSeekVoice`、`fixedSource`、`fixedTarget`）导入时校验取值域，
  非法值跳过该键并计入报告。

### 3.4 `markdown/*.md`

导出时由 `MemoryMarkdownExporter` 现场重生成的三份派生摘要。
仅供人阅读与外部 Agent 上下文，导入时永不回写数据库；
覆盖/合并导入完成后由本机 DB 重生成，覆盖数据目录中的旧文件。

## 4. `manifest.json`

```json
{
  "format": "wuglow-backup",
  "backup_format_version": 1,
  "backup_id": "9B1D…-UUID",
  "created_at": "2026-12-29T01:05:11Z",
  "app": {
    "name": "无感翻译",
    "name_en": "Wuglow",
    "bundle_id": "com.pudding.wuganfanyi",
    "version": "2.3.0",
    "build": "2.3.0",
    "platform": "macOS"
  },
  "schema_version": 3,
  "encryption": {"type": "none"},
  "contents": {
    "database": {"included": true, "event_count": 0, "term_count": 0,
                 "glossary_count": 0, "correction_count": 0},
    "history":  {"included": true, "record_count": 0, "favorite_count": 0},
    "settings": {"included": true, "key_count": 0},
    "markdown": {"included": true}
  },
  "excluded": ["api_keys", "tts_cache", "system_permissions"],
  "files": [
    {"path": "database/memory.db", "size": 0, "sha256": "…"},
    {"path": "history/history.json", "size": 0, "sha256": "…"},
    {"path": "markdown/MEMORY.md", "size": 0, "sha256": "…"},
    {"path": "markdown/PROFILE.md", "size": 0, "sha256": "…"},
    {"path": "markdown/STYLE.md", "size": 0, "sha256": "…"},
    {"path": "settings/settings.json", "size": 0, "sha256": "…"}
  ]
}
```

字段规则：

- `format` 必须为 `"wuglow-backup"`，否则不是本格式，拒绝。
- `backup_id` 为导出时生成的 UUID，仅标识这一份备份（回滚点记录引用），
  不标识设备或用户。
- `contents.*_count` 为导出时刻真实计数，供预览展示；导入校验时与
  实际载荷复核，`record_count`/`favorite_count` 不符整包拒绝，
  DB 内计数不符只警告（快照与计数读取时刻的微小竞态可接受），
  预览以复核值为准。
- `files` 列出除 `manifest.json` 与 `SHA256SUMS` 外的全部文件，
  按 `path` 字典序，每项含字节数与 SHA-256（小写十六进制）。
  归档内实际文件集合与 `files` 不一致（多/少）整包拒绝；
  例外：清单外未知文件按 §2 忽略+警告，但未知文件不得冒充已知路径。
- `excluded` 为固定声明数组，UI 据此向用户明示未包含项；
  V1 固定为 `["api_keys", "tts_cache", "system_permissions"]`。
- 未知顶层字段忽略（前向兼容）；必需字段缺失或类型错误整包拒绝。

## 5. `SHA256SUMS`

- 格式同 GNU coreutils：每行 `<sha256>␣␣<path>`，覆盖归档内除
  `SHA256SUMS` 自身外的全部文件，**包括 `manifest.json`**，
  按 path 字典序，LF 结尾。
- 与 manifest `files` 双重校验：任一文件哈希与任一处记录不符，
  整包拒绝。双写的目的：manifest 被篡改时 SHA256SUMS 仍可发现
  不一致（反之亦然）；两者同时被改则超出本格式的防篡改能力，
  V1 不做签名，UI 不得宣称"防篡改"，只能宣称"完整性校验"。
- 校验必须在解压到暂存区后、任何写入本机数据之前完成。

## 6. 导入校验流水线（只读，任一步失败整包拒绝、零写入）

1. ZIP 可读、条目满足 §2 安全规则与上限。
2. `manifest.json` 存在、可解析、`format`/`backup_format_version`
   兼容（版本 > 本机支持则拒绝并提示升级 App）。
3. `SHA256SUMS` 覆盖完整且全部哈希相符；manifest `files` 与实际
   文件集合、大小、哈希三方一致。
4. `settings.json`（若含）可解析、无机密键名；清单外键记录警告。
5. `history.json`（若含）可按 `HistoryRecord` 解码，条数/收藏数与
   manifest 一致。
6. `memory.db`（若含）在暂存区打开：`integrity_check = ok`、
   `user_version` 与 manifest `schema_version` 一致、
   `schema_version` ≤ 本机当前版本（高于则拒绝并提示升级）、
   24 张预期表齐全（低版本备份按其版本表集校验，迁移后复核）。
7. 磁盘空间预检：可用 ≥（现库大小 + 备份库大小）× 2 + 50MB
   （沿用迁移口径），不足拒绝并说明所需空间。
8. 生成预览数据（计数复核值、模式可选性、警告清单）交 UI；
   用户确认后才进入回滚点与执行阶段（`LOCAL_BACKUP_V1.md` §6）。

低版本 schema 的处理：覆盖与合并都先把暂存区 DB 用现有迁移链
（`Schema.migrations`）升到当前版本再继续；迁移失败整包拒绝，
本机零改动。禁止把低版本库直接替换为活库再靠启动迁移兜底
（那样失败时已污染本机）。

## 7. 导入合并算法

覆盖模式（replace）与选择性模式的类别策略见 `LOCAL_BACKUP_V1.md` §4；
本节只定合并（merge）的逐项规则。合并在现库副本上以单事务完成，
失败整事务回滚（外层还有回滚点兜底）。

### 7.1 通用原则

- 只追加、不删除：合并永不删除本机已有行；删除传播靠覆盖模式。
- 幂等：同一备份合并两次，第二次新增为 0。所有插入以主键/唯一键
  `INSERT OR IGNORE` 或等价 upsert 实现。
- 信任序：`user_specified` > `user_confirmed` > `system_inference`/
  `auto_inferred`；低信任永不覆盖高信任（与记忆系统既有规则一致）。
- 派生不信任：`term_state`、`term_contexts`、`word_statistics`、
  `user_profile_snapshots` 不导入，合并后由 L0 全量重算；
  `translation_cache` 不导入且合并后清空（术语/记忆版本已变）。

### 7.2 逐表规则（DB 合并）

前置：暂存 DB 已迁移到当前 schema。词形五层先行对齐并建立
`旧ID → 本机ID` 映射，后续表引用一律经映射改写：

| 表 | 对齐/去重键 | 冲突规则 |
|---|---|---|
| `parts_of_speech` | `code` 唯一 | 已有则映射到已有 ID；种子行 ID 本就稳定 |
| `lexemes` | `lemma` 唯一 | 同上 |
| `word_forms` | `(lexeme_id, form)` 唯一（lexeme 经映射） | `first_seen_at` 取小，`last_seen_at` 取大 |
| `senses` | `(form_id, pos_id, sense_key, domain)` 唯一（经映射） | `gloss` 本机为空才补 |
| `word_form_relations` | 复合主键（经映射） | 忽略重复 |
| `domains` | `name` 唯一 | `enabled` 取或（任一启用即启用）；`is_custom` 取或 |
| `glossary` | `(term, domain)` 唯一 | `updated_at` 新者胜；相等保留本机。`note` 为"用户纠错指定"者视为 user_specified，同键冲突时胜过普通行（不看时间） |
| `corrections` | 内容键 `(original, wrong_translation, correct_translation, context)` | 无此唯一约束，合并时按内容键查重后插入；同 `original` 多条并存，取用仍按 `created_at` 最新（现状语义不变） |
| `memory_records` | 内容键 `(kind, content, trust_level)` | 查重插入；`confidence` 取大，`use_count` 取大，`last_used_at` 取新；auto_inferred 与 user_specified 同内容并存时保留两者（取用层已保证不覆盖） |
| `memory_points` | `memory_id` 主键；候选另按 `(term_id, type)` 查重 | 同 ID：`rejected` 胜 `pending` 胜 `accepted`（拒绝永久忽略，防复活）；同 `(term_id,type)` 不同 ID 的 pending 只留本机一条 |
| `behavior_events` | `id` 主键 + `request_id` 唯一索引 | `INSERT OR IGNORE` 只追加；`form_id`/`sense_id` 经映射改写，映射不到置 NULL（事件本体不丢）；`context_text` 原样导入（本机排除名单命中的 `app_context` 事件跳过，隐私从严，跳过数入报告） |
| `context_instances` | `id` 主键 | `sense_id` 经映射，映射不到置 NULL；`history_id` 原样（弱引用，无外键） |
| `translation_history`（DB 内） | `content_hash` 唯一 | 忽略重复；`favorite` 取或 |
| `word_learning_status` | `form_id`（经映射） | `favorite` 取或；`status` 取进度高者（unseen<first_seen<learning<mastered）；`updated_by=user` 胜 `system` |
| `review_schedule` | `term_id` 主键 | `updated_at` 新者胜（整行） |
| `excluded_apps` | `app_context` 主键 | 并集；`created_at` 取小。合并后对本机已有事件中命中新增排除项的，按现有 `addExcludedApp` 语义删除并重算（隐私从严，删除数入报告） |
| `user_preferences` | `key` 主键 | 采集/检索开关：取更严者（任一为关即关，隐私从严）；`teach_domain` 本机优先；未知键本机缺失才补 |
| `meta` | `key` 主键 | `glossary_version`/`memory_version` 取两边最大值再 +1（使缓存失效）；`legacy_history_imported` 任一为 1 即 1；其余本机优先 |
| `term_state`/`term_contexts`/`word_statistics`/`user_profile_snapshots` | — | 不导入，重算 |
| `translation_cache` | — | 不导入，合并后清空本机缓存 |
| `client_quota` | — | 不导入（本机额度状态，当前为空表预留） |

合并后动作：`recomputeAllTerms()` 全量重算 L1 → 递增
`memory_version`/`glossary_version` → 重生成 markdown →
刷新排除名单快照与领域缓存 → 导入报告（逐表新增/跳过/冲突数）。

### 7.3 `history.json` 合并

- 以 `source`（原文，HistoryStore 既有去重键）对齐：本机已有同原文时
  `favorite` 取或、`count` 取大、`date` 取新，`translation`/`engine`/
  语言字段随较新一条；本机没有则插入（保留备份中的 `id`，
  与本机 id 冲突时生成新 UUID）。
- 合并后按 `date` 降序排序；超 500 条上限时：收藏全保留，
  非收藏按新到旧保留至上限，截断条数与其中收藏数（应为 0）
  写入报告。收藏本身超 500 时全保留并警告（突破上限仅此一例，
  下次新增历史时由 HistoryStore 既有逻辑再截断——实现时须确认
  该路径不丢收藏，否则先修 HistoryStore 再做合并）。

### 7.4 settings 合并

- 只补本机缺失键，本机已有键一律保留（无时间戳，不猜新旧）；
  补入/跳过清单入报告。
- 例外：`clipboardWatch` 不自动补入（见 `LOCAL_BACKUP_V1.md` §4.2）；
  `launchAtLogin` 补入后按值同步 SMAppService 注册状态。

## 8. 覆盖模式的格式层要求

- DB：暂存区校验+迁移完成后，关活库、删 `-wal`/`-shm`、原子替换
  （同卷 rename）、重开并 `integrity_check`；失败走回滚点恢复。
- history：原子写替换；settings：允许清单键按备份有无写/删，
  清单外键不动，`secretConfigured_*` 按本机 Keychain 重算。
- 备份未包含的类别本机保持不变（见 `LOCAL_BACKUP_V1.md` §4.1）。

## 9. 兼容与演进

- 读方必须容忍：未知 manifest 字段、未知 settings 键（跳过）、
  归档内未知文件（忽略+警告）、低 schema 版本（迁移后导入）。
- 读方必须拒绝：更高 `backup_format_version`、更高 schema 版本、
  哈希不符、机密键名出现、路径穿越/符号链接、超限归档。
- V2 预留：`encryption.type = "password"`（口令派生密钥加密载荷）、
  签名段、增量备份的 `base_backup_id`。V1 读方遇到
  `encryption.type != "none"` 必须拒绝并提示升级，不得尝试明文解析。
