# wuglow-core — Rust 共享核心

按 `docs/ARCHITECTURE_THREE_CLIENTS_2026-12-31.md` §2/§6/§5.2 实施的
workspace 骨架。核心不依赖 UI、不依赖平台 API；平台能力由壳注入
（系统音色枚举、SecretStore、播放、划词/截图/OCR）。

| crate | 职责 |
|---|---|
| `wuglow-types` | 领域类型单点定义：Event/Action/Entry/Source、Lang、EngineId、ProviderId、CoreError、UUIDv7、CancellationToken、SecretString |
| `wuglow-settings` | 设置模型+校验+迁移；统一音色选择 `(voice_provider, voice_id)`；`excluded_apps` 三平台名单；隐私开关；用户添加的 API endpoint |
| `wuglow-memory` | SQLite L0 `behavior_events` 幂等追加 + L1 `term_state` 增量/全量重算、术语表、统计、删除级联；`context_text` 不进读接口 |
| `wuglow-tts` | Edge TTS（非官方 WS，§6.3 风险与对策见 `edge.rs`）/ 系统 / DeepSeek / 用户 API 四 provider；统一音色列表与发现机制；router 明示回退+缓存+单飞闸门 |
| `wuglow-translate` | 语言识别、同语种翻转、Google/AI/DeepL 路由明示回退、术语强约束注入、缓存键含 `memory_version` |
| `wuglow-sync` | 云同步客户端骨架：邮箱认证状态机、outbox、history batch/cursor/tombstone、设置同步；未配置服务器不发数据，`context_text` 永不上传 |
| `wuglow-mcp` | MCP 只读 tools 逻辑：五 scope、审计（不记原文）、60/min 限流；传输无关 |
| `wuglow-native-host` | 二进制 `com.wuglow.desktop`：stdio 4 字节小端长度前缀 JSON，`hello`/`event.record`/`settings.get`，60/min 限流，`app_context` 只收裸域名 |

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
- `wuglow-privacy` / `wuglow-core` 门面 crate 未建：隐私判定暂在
  settings（名单）+ native-host（采集拦截）；门面待 Windows 壳接入时组装。
- L2 提炼/L3 画像、MD 导出、备份未做（memory 只到 L0/L1 基础）。
- native-host 的 `translate.request`/`tts.speak`/`sync.state` 返回
  `unsupported` 明示，未假装实现；`hello.logged_in_user` 为 null。

## 构建与测试

```sh
cargo test            # 全部 crate 单测（无网络依赖，provider 用 fake）
cargo build -p wuglow-native-host
./target/debug/wuglow-native-host --db /path/to/memory.db
```
