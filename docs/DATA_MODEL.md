# 数据模型（统一版）

状态：现状审计定版（2026-12-29，阶段 C/D）。本文描述**代码中实际存在**的
模型，是本地备份（`LOCAL_BACKUP_V1.md` / `BACKUP_FORMAT_SPEC.md`）与后续
云同步的共同依据。本文取代 `phase1/DATA_MODEL.md`（2026-12-19 设计稿，
其中 `words`/`translation_contexts`/`schema_version` 表等从未按稿落地，
仅作历史参考）；与 `MEMORY_V2_DESIGN.md` 的 L0–L3 概念对应关系见 §3。

审计范围：`mac-无感翻译/TranslateApp/Data/Schema.swift`（Schema v3）、
`Database.swift`、`DataLayer.swift`、`Repositories.swift`、
`MemoryService.swift`、`HistoryStore.swift`、`TranslationService.swift`、
`KeychainStore.swift`、`SpeechService.swift`、`Data/UILogic.swift`。

## 1. 存储总览

| 存储 | 位置 | 内容 | 备份类别 |
|---|---|---|---|
| SQLite `memory.db` | `~/Library/Application Support/无感翻译/TranslationMemory/`，WAL，`foreign_keys=ON`，`busy_timeout=3000` | 24 张表（§4） | `database` |
| `history.json` | `~/Library/Application Support/无感翻译/` | 历史+收藏 ≤500 条（§5） | `history` |
| UserDefaults | 偏好域 `com.pudding.wuganfanyi` | 设置约 40 键（§6.1） | `settings`（允许清单） |
| Keychain | service `com.pudding.wuganfanyi`，generic password | 3 个 API Key（§6.3） | 永不备份 |
| `MEMORY.md`/`STYLE.md`/`PROFILE.md` | 与 `memory.db` 同目录 | 派生摘要（§5） | `markdown`（只出不进） |
| `TTSCache/*.wav` | `~/Library/Application Support/无感翻译/TTSCache/`，≤300 文件 | TTS 音频缓存 | 不备份 |
| `memory-backup-<时间戳>.db` | 与 `memory.db` 同目录 | schema 迁移前快照 | 不备份（内部机制） |

版本三轴独立：App 版本（`CFBundleShortVersionString`，现 2.3.0）、
Schema 版本（`PRAGMA user_version`，现 3，迁移链在 `Schema.migrations`，
只增不改已发布迁移）、备份格式版本（`backup_format_version`，现 1）。

## 2. 通用约定

- 时间：DB 内一律 `REAL` Unix epoch 秒（`Date().timeIntervalSince1970`）；
  例外 `history.json` 的 `date` 是 Swift `Date` Codable 默认编码
  （自 2001-01-01 起秒数），跨文件搬运时禁止混读。
- ID：业务行主键多为 UUID 字符串；自然键另有唯一约束（§4 各表）。
  词条键 `term_id` 是派生字符串：词/短语为 `lemma|lang`，
  句/段为 `s:<sentence_hash>|<lang>`（`MemoryService.termID`），
  不是 UUID，跨设备同词同键——合并时可直接对齐。
- 布尔：DB 内 `INTEGER` 0/1；`user_preferences` 内字符串 `"1"`/`"0"`；
  UserDefaults 内原生 Bool。
- JSON-in-TEXT：`term_state.tags`、`memory_points.evidence_event_ids`、
  `memory_records.history`、`user_profile_snapshots` 的
  `domains/top_sources/hard_types/recent_topics`、
  `memory_points.summary`（候选时为 JSON 载荷）。读写方须容忍解析失败
  按空处理，禁止因一条坏 JSON 整表不可用。
- 空值语义：文本列普遍 `NOT NULL DEFAULT ''`，空字符串=未知/未采集，
  与 NULL（仅少数可空列）同义处理；聚合与合并不得把空当真实值传播。
- 外键：声明了 `REFERENCES` 且连接开启 `foreign_keys=ON`，但多数关系
  靠应用层维护（如 `behavior_events.term_id`、`term_state.form_id`
  无外键约束）；删除走应用层级联（§7），不依赖 `ON DELETE CASCADE`
  （schema 中无一处声明级联）。

## 3. 分层与权威性

| 层 | 内容 | 权威性 | 丢失后果 |
|---|---|---|---|
| L0 原始事实 | `behavior_events`（append-only） | **权威**，只追加、按 ID 去重 | 统计与记忆不可重建 |
| 用户资产 | `glossary`、`corrections`、`memory_records`、`memory_points`（含候选状态）、`domains`、`excluded_apps`、`review_schedule`、`word_learning_status`、`translation_history`（DB 内）、`history.json` | **权威**，用户行为/确认产生 | 用户调教成果丢失 |
| 词形五层 | `lexemes`→`word_forms`→`senses`（+`parts_of_speech`）、`word_form_relations`、`context_instances` | 权威（结构），ID 跨设备不一致、靠自然键对齐 | 事件的 form/sense 引用悬空（可置空） |
| 配置 | `user_preferences`、`meta`、UserDefaults 设置 | 权威（本机） | 回到默认设置 |
| L1 派生聚合 | `term_state`、`term_contexts`、`word_statistics` | **派生**，可由 L0 全量重算（`recomputeAllTerms`） | 重算即可 |
| 画像快照 | `user_profile_snapshots` | 预留空表，无读写代码 | 无 |
| 缓存 | `translation_cache`、`TTSCache/*.wav`、markdown 三文件 | 缓存/派生 | 重新生成（TTS 重合成收费） |
| 预留 | `client_quota`（MCP 额度，阶段三） | 预留空表，无读写代码 | 无 |
| 机密 | Keychain 三 Key | 权威但不进备份 | 用户重新填写 |

对应 `MEMORY_V2_DESIGN.md`：L0=`behavior_events`，L1=`term_state`/
`term_contexts`，L2=`memory_points`+`memory_records`，
L3 画像=`user_profile_snapshots`（未实现，画像现为实时查询）。

## 4. SQLite 表清单（Schema v3，共 24 表、15 索引）

迁移史：v1 建 18 表（含 `memory_candidates`）；v2 给 `behavior_events`
加 5 列+2 索引；v3 给 `behavior_events` 加 19 列+6 索引、建 7 表
（`term_state`/`term_contexts`/`memory_points`/`user_profile_snapshots`/
`review_schedule`/`excluded_apps`/`client_quota`），
`memory_candidates` 数据转入 `memory_points` 后删表。现存 24 表。

### 4.1 元数据与配置

- `meta(key PK, value)`：键值杂项。现用键：`glossary_version`、
  `memory_version`（单调递增，翻译缓存失效依据）、
  `legacy_history_imported`（`'1'`=旧历史已导入）。
- `user_preferences(key PK, value, source='user', updated_at)`：
  现用键：`memory_collect_enabled`、`memory_retrieval_enabled`
  （`"1"`/`"0"`，缺失=开）、`teach_domain`（当前领域名，缺失=通用）。
  注：Phase 1 设计稿中的上下文四开关（context_read/store/send、
  memory_distill）**未落地**，现行隐私开关只有采集/检索两独立开关
  +`excluded_apps`+剪贴板默认关。
- `excluded_apps(app_context PK, created_at)`：敏感 App 排除名单
  （bundle ID）；加入时删该 App 已采集事件并重算（隐私从严）。

### 4.2 词形五层

- `lexemes(id PK, lemma UNIQUE, created_at)`：词典原形（小写）。
- `word_forms(id PK, lexeme_id→lexemes, form, first_seen_at,
  last_seen_at, UNIQUE(lexeme_id, form))`：词形，test/testing 分开统计。
- `parts_of_speech(id PK, code UNIQUE, name)`：词性独立层，
  种子 11 行（`pos-empty`/`pos-noun`/…，ID 稳定跨设备一致）。
- `senses(id PK, form_id→word_forms, pos_id→parts_of_speech,
  sense_key, domain, gloss, UNIQUE(form_id,pos_id,sense_key,domain))`。
- `word_form_relations(form_id, related_form_id, relation,
  PK 三列)`：词形关联，双向各写一行，关联不合并统计。
- `context_instances(id PK, sense_id→senses 可空, history_id 可空,
  before_text, after_text, app_name, created_at)`：上下文实例，
  `history_id` 为弱引用（无外键，指向哪套历史未定版，合并时原样保留）。

### 4.3 L0 事件：`behavior_events`（33 列）

- 标识与时间：`id PK`（UUID）、`request_id`（唯一索引
  `idx_events_request`，非空时唯一，幂等键）、`session_id`、
  `window_id`、`occurred_at`（发生）、`recorded_at`（入库）。
- 分类：`type`（旧口径：`query_word/phrase/sentence/paragraph`、
  `play_original`、`play_translation`、`favorite`、`unfavorite`、
  `copy`、`correction`、`review_pass`、`review_fail` 等）、
  `action`（新口径：`translate`/`play_*`/`save`/`dismiss`/
  `copy_result`/`correct`/`review_*`）、`entry` 与 `source`
  （入口：selection/double_click/copy/screenshot/main_window/
  learning 等，两列并存、v3 由 entry 回填 source）、
  `category`（word/phrase/sentence/paragraph）、`trigger`
  （manual/auto 等）、`result`（success 等，旧事件仅可推导者回填）。
- 内容：`text`、`surface`（原样文本）、`lemma`（小写归一）、
  `term_id`、`form_id→word_forms 可空`、`sense_id→senses 可空`、
  `sentence_hash`、`context_text`（上下文原文，敏感）、
  `translation_text`、`engine`、`user_feedback`。
- 语言与来源：`source_lang`、`target_lang`、`lang`（=source_lang 回填）、
  `domain`、`source_app`、`app_context`（来源 App bundle ID，
  与 `source_app` 并存、v3 回填）。
- 朗读：`play_duration_ms`、`play_completed`、`play_threshold_met`
  （学习信号；统计口径为喇叭点击次数，原文/译文分开，
  完成信号不替代点击计数）。
- 索引：type/entry/category/source/action/term/app + 时间的组合索引
  共 10 个（含 request 唯一、sentence_hash、form_id）。
- 写入纪律：只在动作成功后写（翻译成功、朗读点击）；采集开关关或
  来源 App 在排除名单时不写；真实重复翻译不去重（每次新 UUID+
  新 request_id），同一请求重放才靠 request_id 去重。

### 4.4 L1 派生聚合（可重算，合并时不导入）

- `term_state(term_id PK, kind, lemma, lang, form_id 可空,
  exposure_count, translate_count, requery_count,
  play_original_click, play_original_completed,
  play_translation_click, play_translation_completed,
  auto_play_count, save_count, dismiss_count, correct_count,
  distinct_days, distinct_contexts, distinct_apps,
  first_seen_at, last_seen_at, avg_requery_interval_h,
  salience, difficulty, retention, confidence, tags JSON,
  updated_at)`：由 L0 按 term 聚合；分数与标签为弱信号候选，
  不判定用户能力。索引：`(lemma,lang)`、`last_seen_at`。
- `term_contexts(term_id, context_hash, app_context, domain,
  sense_id 可空, count, first_seen_at, last_seen_at,
  PK(term_id,context_hash))`。
- `word_statistics(form_id PK→word_forms, query_count,
  play_original_count, play_translation_count, expand_count,
  example_count, copy_count, correction_count,
  first_query_at, last_query_at, updated_at)`：旧聚合，
  与 `term_state` 并存（双轨，删除词条时两边都清）。

### 4.5 用户资产

- `translation_history(id PK, content_hash UNIQUE, original,
  translation, source_lang, target_lang, engine, favorite,
  created_at)`：**仅承接旧 `history.json` 一次性导入**，
  现行新历史不写此表（见 §5 双轨）。`content_hash`=
  SHA256(`original|translation|created_at`)。
- `domains(id PK, name UNIQUE, is_custom, enabled)`：领域，
  种子 9 个（general/通用、auto-ivi/汽车 IVI、auto-electronics/
  汽车电子、software/软件开发、medical/医学、legal/法律、
  finance/金融、academic/学术、daily/日常口语），启动时幂等播种。
  注意：`glossary.domain` 存的是领域**名**（通用存空串），不是 id。
- `glossary(id PK, term, translation, domain, note, priority,
  is_abbreviation, created_at, updated_at, UNIQUE(term,domain))`：
  术语默认译法；变更递增 `meta.glossary_version`。
- `corrections(id PK, original, wrong_translation,
  correct_translation, context, created_at)`：用户纠错，最高优先级；
  `context` 列现被借用存领域名（`teachCorrection` 传入），
  无内容唯一约束，取用按 `created_at` 最新一条。
- `memory_records(id PK, kind, content, trust_level, confidence,
  source_ref, history JSON, auto_update, use_count, created_at,
  last_used_at, updated_at)`：长期记忆，`trust_level` ∈
  `user_specified`/`user_confirmed`/`auto_inferred`，
  推断永不覆盖用户指定；变更递增 `meta.memory_version`。
  索引：`kind`。
- `memory_points(memory_id PK, term_id, type, summary,
  evidence_event_ids JSON, confidence, epistemic_status,
  trust_level, scope, domain_id, status, created_at,
  last_reviewed_at, next_review_at)`：L2 记忆点+待确认候选
  （`type='candidate:term_translation'` 等，`status` ∈
  pending/accepted/rejected，rejected=永久忽略同词条不再生成；
  `epistemic_status` ∈ system_inference/user_confirmed/
  user_rejected）。索引：`(term_id,status)`。
- `word_learning_status(form_id PK→word_forms, status, favorite,
  updated_by, updated_at)`：学习状态（unseen/first_seen/learning/
  mastered）与收藏状态；与 `history.json` 的 favorite 双轨。
- `review_schedule(term_id PK, algorithm='simple', next_review_at,
  stability, difficulty, review_count, fail_count, updated_at)`：
  复习计划，复习结果同时写 `review_pass/fail` 事件回 L0。

### 4.6 缓存与预留

- `translation_cache(cache_key PK, original, result, created_at,
  last_used_at)`：`cache_key`=SHA256(原文+源/目标语言+上下文+领域+
  glossary_version+memory_version+模式+Provider 配置，`\u{1F}` 分隔)；
  版本递增自然失效；采集关不写、检索关不读不写、原文 >500 字不缓存。
- `user_profile_snapshots(id PK, window, lang_level, domains JSON,
  style, speech_rate, top_sources JSON, hard_types JSON,
  recent_topics JSON, confidence, computed_at, expires_at)`：
  预留，无读写代码，画像现为实时查询。
- `client_quota(client_id, scope, daily_limit, used_today, reset_at,
  cost_cap_cny, PK(client_id,scope))`：MCP 额度预留，无读写代码。

## 5. 文件型数据

- `history.json`：`[HistoryRecord]`，字段 `id`(UUID)/`source`/
  `translation`/`engine`/`date`/`favorite`/`sourceLang`/`targetLang`/
  `count`（重复翻译计数）。语义：按 `source` 去重（新记录替换旧、
  count+1、保留收藏）、新在前、上限 500 条截断、全量原子写。
  **这是主窗口历史/收藏的活数据源**；DB `translation_history` 与
  `word_learning_status.favorite` 是并行旧轨，三者无同步。
  备份必须带 `history.json` 本体；统一三轨是独立课题（§8）。
- markdown 三文件：由 DB 派生（检索开关关时只写说明不导出词条），
  手工修改不回写；备份只出不进。
- `TTSCache`：文件名=SHA256(引擎|音色|语言|文本) 的 `.wav`，
  内存+落盘双层，落盘上限 300 个按修改时间淘汰；同文本同音色
  播同一份音频。缓存，不备份。

## 6. 设置与机密

### 6.1 UserDefaults（备份允许清单）

引擎/接口（`engine`/`apiBaseURL`/`model`/`engineEnabled_*`）、
语言行为（`autoDetect`/`fixedSource`/`fixedTarget`/
`autoTranslateOnSelect`/`dragSelectEnabled`/`doubleClickSelectEnabled`/
`showOriginal`/`popupShowExplanation`/`showPopButton`/
`recordSelectionHistory`/`clipboardWatch` 默认关/`clipboardFallback`）、
朗读（`autoSpeak`/`speechEngine`/`speechVoice_zh`/`speechVoice_en`/
`englishAccent` 默认美式/`deepSeekVoice`）、
通用（`launchAtLogin`/`showStatusBarName`/`autoCheckForUpdates`）、
快捷键（`hotkey_selection/input/screenshot/silentOCR`）、
Soul 六偏好（`soul_accuracy_first`/`soul_keep_terminology`/
`soul_show_alternatives`/`soul_formal_style`/`soul_explain_when_needed`/
`soul_use_memory`，仅注入 AI 引擎系统提示，Google/DeepL 不生效）。
完整清单与默认值见 `LOCAL_BACKUP_V1.md` §3.2；defaults 无时间戳，
合并只能本机优先。

### 6.2 不进备份的 defaults 键

`secretConfigured_apiKey/deepLKey/deepSeekTTSKey`（本机 Keychain
配置标记，导入后重算）、旧明文机密键 `apiKey`/`deepLKey`/
`deepSeekTTSKey`（迁移后应不存在，导出发现须警告）、
`permissionPrompted`、`updatePermissionPrompted_<version>`、
`clipboardPrivacyMigrationVersion`、`historyPanelWidthV2`。

### 6.3 Keychain 机密

service `com.pudding.wuganfanyi`，account ∈ `apiKey`（OpenAI 兼容）、
`deepLKey`、`deepSeekTTSKey`（专用 TTS Key，缺省且接口为 DeepSeek
时复用 `apiKey`）。写入只走 `SecretMigration.save`（回读验证、
失败回滚、绝不回退明文）；读取三态区分不存在与失败。
永不进备份、日志与导出文件。

### 6.4 系统侧状态（非 App 数据）

辅助功能/屏幕录制 TCC 授权、SMAppService 开机自启注册：
不随备份迁移，恢复后按设置值重新注册/引导授权。

## 7. 删除语义（现状，备份预期据此）

| 操作 | 清除范围 | 不清（注意） |
|---|---|---|
| 删除单个词条 `deleteTerm` | 该 term 的事件/L1/上下文/记忆点/复习计划/旧聚合/学习状态 + 全部翻译缓存 | `history.json` 中同词历史、glossary/corrections |
| 删除历史 `deleteHistory` | 全部事件 + DB `translation_history` | L1 聚合保留（匿名统计）、`history.json` 不动 |
| 删除全部记忆 `deleteAllMemory` | 13 表：事件/L1×2/记忆点/记忆记录/纠错/术语/DB 历史/旧聚合/学习状态/复习/缓存/上下文实例 | **`history.json`**、词形五层、domains、excluded_apps、user_preferences、meta、UserDefaults、Keychain |
| 加入排除名单 | 该 App 已采集事件删除并重算 | `history.json` 中该 App 来源历史（本就不记来源） |
| 清空历史（主窗口） | `history.json`（可保留收藏） | DB 事件与记忆不动 |

结论：当前没有任何单一操作能清掉全部用户数据；备份导出确认框
必须按类别列明条数（`LOCAL_BACKUP_V1.md` §5），不得让用户误以为
"删过记忆=备份是空的"。统一删除矩阵是独立课题，不在备份 V1 范围。

## 8. 已知缺口（同步/合并就绪度）

1. **无删除墓碑**：全模型无 `deleted_at`/tombstone，合并无法传播
   删除，只能靠覆盖模式；云同步设计稿的 tombstone 需 schema v4 新增。
2. **多数表无 `updated_at`**：`behavior_events`（有 occurred/recorded）、
   `corrections`、`memory_points`、`domains`、`excluded_apps` 等
   无法做 LWW，合并规则只能用内容键/信任序/并集（格式规范 §7.2）。
3. **无 `device_id`**：无法区分数据来源设备，云同步与多机合并
   都缺这一维。
4. **历史三轨**：`history.json` / DB `translation_history` /
   `word_learning_status.favorite` 无同步；云同步若以历史为对象，
   须先定版以哪轨为准（建议以 `history.json` 语义迁入 DB 后
   单轨化，属 schema v4 课题）。
5. **设置双轨且无时间戳**：UserDefaults 与 `user_preferences`
   并存，前者无 updated_at，云同步设置 LWW 需先给设置加时间戳层。
6. **`context_instances.history_id` 弱引用**指向未定版；
   `corrections.context` 借用存领域名，语义已漂移，v4 应正名。
7. 预留空表 `user_profile_snapshots`/`client_quota` 随备份原样
   搬运，合并时不导入（画像重算、额度本机状态）。

## 9. 不变量（实现与测试须守）

- L0 只追加：任何功能不得 UPDATE/DELETE 已写事件，例外仅
  删除词条/删除历史/排除名单三条用户主动删除路径。
- 派生可重算：删掉 `term_state`/`term_contexts`/`word_statistics`
  后由 L0 重算结果一致；备份合并后必须重算而非信任导入派生值。
- 信任序：auto_inferred/system_inference 永不覆盖
  user_specified/user_confirmed；rejected 候选永不复活。
- 隐私从严：采集关不写事件、检索关不注入不导出词条、排除名单
  命中不采集且删存量、剪贴板翻译默认关且前置门 fail-closed。
- 机密不出 Keychain：备份、日志、markdown、JSON 导出均不含 Key。
- 计数口径：翻译只记成功、朗读按喇叭点击（原文/译文分开）、
  真实重复不去重、同一请求重放靠 request_id 去重。
- 迁移纪律：迁移前完整性检查+空间预检+快照+快照校验，任一步
  失败中止；已发布迁移脚本永不修改。
