# wuglow-core — Rust 共享核心

按 `docs/ARCHITECTURE_THREE_CLIENTS_2026-12-31.md` §2/§6/§5.2 实施的
workspace 骨架。核心不依赖 UI、不依赖平台 API；平台能力由壳注入
（系统音色枚举、SecretStore、播放、划词/截图/OCR）。

| crate | 职责 |
|---|---|
| `wuglow-types` | 领域类型单点定义：Event/Action/Entry/Source、Lang、EngineId、ProviderId、CoreError、UUIDv7、CancellationToken、SecretString |
| `wuglow-privacy` | 隐私判定纯函数：敏感名单分端（macOS bundle id / Windows exe 名 / 浏览器域名+子域，三套不混）、`excluded_apps` 归一化/校验、六开关矩阵、采集门 `decide_collection`、context 剥离、裸域名守卫、邮箱脱敏；`Platform`/`ExcludedApp`/`PrivacySwitches` 定义在此，settings 再导出兼容旧路径 |
| `wuglow-settings` | 设置模型+校验+迁移；统一音色选择 `(voice_provider, voice_id)`；`excluded_apps` 三平台名单（判定走 `wuglow-privacy`）；隐私开关；用户添加的 API endpoint |
| `wuglow-memory` | SQLite L0 `behavior_events` 幂等追加 + L1 `term_state` 增量/全量重算 + L2 `memory_points` 提炼（关键事件、弱信号标注、确定性 ID 幂等、候选/已掌握不受影响）+ L3 `user_profile_snapshots` 窗口画像（置信度≤0.85、7 天过期）、术语表、统计、删除级联；`context_text` 不进读接口 |
| `wuglow-tts` | Edge TTS（非官方 WS，§6.3 风险与对策见 `edge.rs`）/ 系统 / DeepSeek / 用户 API 四 provider；统一音色列表与发现机制；router 明示回退+缓存+单飞闸门 |
| `wuglow-translate` | 语言识别、同语种翻转、Google/AI/DeepL 路由明示回退、术语强约束注入、缓存键含 `memory_version` |
| `wuglow-sync` | 云同步客户端骨架：邮箱认证状态机、outbox、history batch/cursor/tombstone、设置同步；未配置服务器不发数据，`context_text` 永不上传；`local_state()` 本地状态快照（未配置/开关关/未登录/未验证/待推送计数/ready，无网络、不假装云端已同步） |
| `wuglow-backup` | 本地备份导出/导入/回滚：与 Mac `LocalBackup` 同一格式（ZIP/manifest/SHA256SUMS、settings 允许清单、history 合并、markdown 只读派生层）；三模式（覆盖/合并/选择性）、校验零写入、回滚点保留 3 个；机密不进备份，`context_text`/`device_id` 快照剥离且导入强制置空；Mac 24 表库可校验但核心暂不能恢复该类别（选择性导入历史/设置可用） |
| `wuglow-mcp` | MCP 只读 tools 逻辑：五 scope、审计（不记原文）、60/min 限流；传输无关 |
| `wuglow-core` | 门面：组装 memory/tts/translate/sync/settings/privacy（+mcp 再导出）统一入口 `WuglowCore`（translate 成功才记 L0、record_event 隐私门、speak、settings 更新、sync_state/push_sync）；native-host 已改走门面，Tauri/FFI 共用同一组方法 |
| `wuglow-native-host` | 二进制 `com.wuglow.desktop`：stdio 4 字节小端长度前缀 JSON，`hello`/`event.record`/`settings.get`/`translate.request`/`tts.speak`/`sync.state`，60/min 限流，`app_context` 只收裸域名；经 `wuglow-core` 门面执行，翻译成功记 L0（同采集/排除门），TTS 回 `audio_base64` 或 `native_utterance` 并明示实际 provider/回退，Key 只经环境变量注入、不收扩展传 Key；`sync.state` 回本地快照（邮箱脱敏、`cloud_state_known:false`） |

## 音色选择（统一列表）

列表 = Edge 美式/英式/中文等 + DeepSeek（stella/tide，官方无列表接口，
声明式目录、不标口音）+ 系统音色（壳枚举注入）+ 用户添加 API 的音色。
添加 API 时自动发现：`GET {base}/audio/voices` → `GET {base}/voices`；
Edge 走其 voices/list 端点。发现失败在 `VoiceCatalog.failures` 明示，
不编造音色（Edge 失败时显示内置常用音色并标注 `Curated`+错误原因）。
美式/英式即选不同 Edge voice，无单独口音开关。回退发生时
`SpeakOutcome.actual_provider/actual_voice_id/fell_back` 明示实际来源。

## 与设计稿的差异（如实）

- 同步（阻塞）trait 而非 §2.1 的 async 门面：骨架阶段避免引入 tokio，
  壳在自己的线程/`spawn_blocking` 调用；`CancellationToken` 已备。
- `wuglow-privacy` 依赖方向与 §2 表格相反（settings → privacy 而非
  privacy → settings）：设置文档内嵌 `Platform`/`ExcludedApp`/
  `PrivacySwitches`，定义放 privacy、settings 再导出，避免循环依赖，
  JSON 形状与旧 Rust 路径不变。门面 `update_settings` 对引擎/provider
  顺序的改动下次构造才生效（引擎对象由壳注入 Key 后持有），隐私门/
  同步端点即时生效；`push_sync` 只推 outbox，拉取应用未包装。
- 备份已做（2027-01-02，`wuglow-backup`，对齐 BACKUP_FORMAT_SPEC v1
  与 Mac LocalBackup 同格式）。与规格/Mac 的差异：core 库 schema 尚未
  接管 Mac 24 表，Mac 备份的 database 类别核心只校验不恢复（历史/设置/
  markdown 跨端互通）；导出快照剥离 `context_text`/`device_id`（Mac
  原样带走，架构 §7.7 要求不进备份明文）；磁盘空间预检需壳传入可用
  空间（core 无法跨平台查询）；settings 由壳传入/落盘（core 无
  UserDefaults）。MD 导出已做
  （2027-01-02，`markdown.rs` 镜像 Mac 三文件，日期 UTC）。
  L2/L3 已做（镜像 Mac p3n 语义；跨天按 UTC 日，Mac 按本地日，
  边界可差一天；L2 确定性 ID 已与 Mac 对齐为
  `l2:`+SHA256(term_id|type) 前 24 位，旧格式开库自动迁移）。
- native-host 的 `sync.state` 已真实现本地状态（未配置/开关关/未登录/
  未验证/待同步计数/本地历史数），但不查云端：云同步生产部署保留
  未接，payload 明示 `cloud_state_known:false`/`cloud_query_performed:
  false`，outbox 为进程内队列不持久化；`hello.logged_in_user` 登录时
  回脱敏邮箱、未登录 null。TTS 音频回
  扩展播放（host 无播放器），与 §5.2「桌面播放」草图有别，待桌面壳
  内嵌 host 后改。

## 构建与测试

```sh
cargo test            # 全部 crate 单测（无网络依赖，provider 用 fake）
cargo build -p wuglow-native-host
./target/debug/wuglow-native-host --db /path/to/memory.db
```
