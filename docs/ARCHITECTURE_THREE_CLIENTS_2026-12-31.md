# 三端架构设计：一个 Rust 核心，三个壳（2026-12-31）

状态：**设计稿，待机主确认后写代码**。本轮只出文档，不写 UI、不改现有三端代码。
依据：机主 2026-12-31 架构指令；现状以仓库代码为准
（`docs/DATA_MODEL.md`、`docs/MEMORY_V2_DESIGN.md`、`docs/cloud-sync/openapi.yaml`）。

## 0. 现状如实（迁移起点，不是目标态）

| 端 | 现状 | 与目标的差距 |
|---|---|---|
| macOS | Swift + AppKit 原生 App（`mac-无感翻译/`，2.3.0 未发布），SQLite Schema v3、24 表，划词 AX、截图 Vision OCR、朗读 AVSpeechSynthesizer + DeepSeek TTS（stella/tide） | 不是 Tauri；业务逻辑全在 Swift，无 Rust 核心 |
| Windows | Tauri 2 骨架已起（`windows-tauri/`，Cargo 包 `wuglow-windows`），另有旧 Python 版 2.1.0 | 业务逻辑未接共享核心；UI Automation/截图/朗读未落地 |
| 浏览器扩展 | MV3 1.1.0（`browser-无感翻译/`，Chrome/Edge 同包），划词/全文双语/三引擎/本地历史收藏统计 | 独立产品：不写桌面 L0、无 native messaging、权限偏宽（`https://*/*` + `<all_urls>` content script） |
| MCP | 本地只读 stdio 脚本 `tools/wuglow-mcp.py`（3 工具，直读 SQLite/MD） | 非核心内服务；无 scope/审计；远程未做 |
| 云同步 | 后端本地实现 + OpenAPI 16 接口，生产未部署（机主定保留） | 客户端为 Swift `CloudSyncClient.swift`，未抽核心 |

**结论先行**：目标架构成立，但 macOS 不是"换个壳"——是把已验证的
Swift 业务层逐步下沉到 Rust 核心的**绞杀者迁移**（§8）。在核心建成前，
Mac 继续 Swift 发版节奏，不停摆重写；Windows 先行消费核心，扩展先接
native messaging 写 L0。这三件事可并行，互不阻塞。

## 1. 总体结构

```
                ┌─────────────────────────────────────────────┐
                │        wuglow-core (Rust workspace)          │
                │  translate │ memory L0/L1/L2 │ tts │ sync    │
                │  settings  │ mcp              │ privacy      │
                └──────▲──────────────▲──────────────▲────────┘
              FFI/进程内 │     Tauri command │   Native Messaging
                ┌──────┴──────┐ ┌──────┴──────┐ ┌──────┴──────┐
                │ macOS 壳     │ │ Windows 壳   │ │ 浏览器扩展    │
                │ Swift AppKit │ │ Tauri       │ │ MV3         │
                │ (现行)→Tauri? │ │             │ │             │
                └─────────────┘ └─────────────┘ └─────────────┘
```

原则：

1. **核心不依赖 UI、不依赖平台 API**。平台能力全部经 trait 注入（§3）。
2. **扩展不直接跑 Rust 核心**（MV3 无常驻进程、WASM 体积与 CSP 限制）；
   扩展是"事件生产者 + 轻翻译客户端"，记忆写入经 native messaging
   交桌面 App 的核心。纯函数子集（语言识别、事件构造、设置模型校验）
   可编译为 WASM 供扩展复用，属可选优化，不是前置条件。
3. **一份数据模型**：沿用现 Schema v3 语义（L0 `behavior_events` 权威、
   L1 派生可重算、L2 `memory_points`、L3 画像快照），核心接管后
   schema 版本只增不改已发布迁移。备份格式与云同步共用同一模型
   （`DATA_MODEL.md` 已定版，不另起炉灶）。
4. **TTS 跨端统一 Edge TTS**（§6），系统 TTS 回退，DeepSeek 仅通用回退。
5. **MCP 只挂桌面核心/云端网关**，扩展不暴露 MCP。

## 2. 共享核心 crate 边界

Cargo workspace（建议目录 `core/`，与现有三端目录并列）：

| crate | 职责 | 依赖 | 不做什么 |
|---|---|---|---|
| `wuglow-types` | 领域类型：`Event`、`TermId`、`Lang`、`EngineId`、`VoiceId`、错误枚举、ID 生成（UUIDv7） | serde | 无 IO、无平台 |
| `wuglow-settings` | 设置模型 + 校验 + 版本迁移；三端同一 JSON schema；敏感名单 `excluded_apps` 三套（§7.3） | types | 不读注册表/UserDefaults（壳负责存取） |
| `wuglow-translate` | 翻译调度：语言识别、引擎路由（Google/AI/DeepL）、记忆注入（强/弱约束、缓存键含 `memory_version`）、术语替换、结果校验 | types, memory(只读接口), settings | 不持有 API Key 明文落盘；Key 由壳经 `SecretStore` 注入 |
| `wuglow-memory` | L0 追加（幂等）、L1 聚合（增量+全量重算）、L2 提炼/候选、L3 画像、检索排序、删除级联、MD 派生导出 | types, settings, rusqlite | 不做 UI 呈现；推断只产候选不自动生效 |
| `wuglow-tts` | TTS 抽象与路由（§6）：Edge/系统/DeepSeek 三 provider、缓存键与失效、单飞闸门语义 | types, settings | 不直接播放音频（壳播放，核心给音频字节/流） |
| `wuglow-sync` | 云同步客户端：邮箱认证状态机、历史/设置同步、outbox、cursor、tombstone、冲突（LWW+服务端时间） | types, memory, settings | 不决定部署平台；context_text 永不上传 |
| `wuglow-mcp` | MCP server 逻辑：resources/tools、五 scope 鉴权、审计、限流；stdio 与 Streamable HTTP 双传输共用 | memory, translate | 不暴露全量历史/原始上下文/Key |
| `wuglow-privacy` | 敏感名单匹配、采集拦截判定、脱敏、六开关矩阵判定 | types, settings | 不采集本身 |
| `wuglow-core` | 门面：组装上述 crate，对壳暴露稳定 API（Tauri command / FFI / native host 共用同一组方法） | 全部 | 不含平台代码 |

边界规则：

- crate 间只经公开 trait/类型通信；`memory` 不反向依赖 `translate`
  （注入由 `translate` 拉取只读检索接口）。
- 所有跨端共享的枚举（`source`、`action`、`category`、引擎、音色）
  在 `wuglow-types` 单点定义，Swift/TS 侧由代码生成或手写镜像+契约测试，
  禁止三端各写一份字符串常量（现 `source`/`entry` 两列并存就是前车之鉴）。
- 核心 API 全部 `async` + 可取消（`CancellationToken`），错误统一
  `CoreError { code, message, retryable }`，与云同步统一错误格式对齐。
- 核心不写日志原文：审计与日志只记 ID/计数/哈希（沿用现行口径）。

### 2.1 核心对外 API（门面，节选）

```rust
pub trait Core {
    async fn translate(&self, req: TranslateRequest) -> Result<TranslateResult>;
    async fn record_event(&self, ev: EventDraft) -> Result<EventId>; // L0 幂等追加
    async fn lookup_term(&self, q: TermQuery) -> Result<TermDetail>;
    async fn speak(&self, req: SpeakRequest) -> Result<AudioStream>; // §6
    fn settings(&self) -> SettingsSnapshot;
    async fn update_settings(&self, patch: SettingsPatch) -> Result<()>;
    async fn sync_now(&self) -> Result<SyncReport>;
    async fn export_backup(&self, ...) -> Result<BackupManifest>;
}
```

`TranslateRequest` 必带：`text, source_lang?, target_lang, entry, source,
device_id, client, app_context, idempotency_key`。翻译成功才写 L0
（沿用统计口径：成功记一次、朗读记喇叭点击、真实重复不去重）。


## 3. 平台适配层接口（trait）

核心只认 trait，壳负责实现。每个 trait 标注失败语义：**失败必须可感知、
不静默降级冒充成功**（沿用朗读回退明示、翻译来源明示的现行口径）。

```rust
pub trait SelectionProvider {           // 划词取文本
    async fn current_selection(&self) -> Result<Option<Selection>>;
    // Selection { text, app_context, bounds? }；无选区 Ok(None)，无权限 Err(PermissionDenied)
}
pub trait ScreenCapture {               // 截图
    async fn capture_region(&self, region: Region) -> Result<ImageBytes>;
    async fn capture_full(&self, display: DisplayId) -> Result<ImageBytes>;
}
pub trait OcrEngine {                   // 本地 OCR
    async fn recognize(&self, img: &ImageBytes, langs: &[Lang]) -> Result<OcrResult>;
}
pub trait AudioPlayer {                 // 播放核心给的音频
    async fn play(&self, audio: AudioStream, gate: GateId) -> Result<PlayOutcome>;
    fn stop(&self, gate: GateId);
}
pub trait SecretStore {                 // Keychain / Credential Manager
    async fn get(&self, key: &str) -> Result<Option<SecretString>>;
    async fn set(&self, key: &str, v: SecretString) -> Result<()>;
    async fn delete(&self, key: &str) -> Result<()>;
}
pub trait HotkeyRegistrar { /* 全局快捷键注册/注销，冲突返回 Err */ }
pub trait Clipboard { /* 只在用户触发时读；核心禁止自动轮询剪贴板 */ }
pub trait AppContextProvider { /* 前台 App 标识：bundle id / exe 名 / 域名 */ }
```

平台实现对照：

| trait | macOS | Windows | 扩展 |
|---|---|---|---|
| Selection | AXUIElement `kAXSelectedTextAttribute`，失败回退用户触发的 ⌘C 核对（现行） | UI Automation `TextPattern.GetSelection()`，失败回退用户触发 Ctrl+C | `window.getSelection()`（content script） |
| Capture | ScreenCaptureKit（现行截图遮罩自绘，单会话/Esc/超时 P0 规则不变） | Windows.Graphics.Capture / Snipping 区域 | `chrome.tabs.captureVisibleTab` 仅当前 tab |
| OCR | Vision `VNRecognizeTextRequest` 本地 | Windows.Media.Ocr 本地 | Tesseract.js/WASM 本地（可选，体积大）或交桌面 |
| Audio | AVAudioPlayer/AVSpeechSynthesizer | SAPI/OneCore + WASAPI 播放 | Web Speech API 或交桌面统一 TTS |
| Secret | Keychain（service `com.pudding.wuganfanyi`） | Credential Manager | 不存 Key 明文于 sync storage；经 native messaging 用桌面登录态 |
| Hotkey | Carbon RegisterEventHotKey（现行） | RegisterHotKey / Tauri global-shortcut | `commands`（Alt+T/Alt+Q 现行） |

P0 红线跨端一致：全局热键/遮罩/焦点类交互必须单会话互斥、Esc/紧急取消
永远可用、超时自毁；软件可翻译失败，绝不能让用户失去电脑控制权。

## 4. Windows 系统接口选型

| 能力 | 选型 | 理由/坑 |
|---|---|---|
| 框架 | Tauri 2（已起骨架）+ WebView2 | 包小；WebView2 运行时 Win10/11 多数自带，安装包带 bootstrapper 兜底 |
| 划词 | UI Automation（`windows` crate, `IUIAutomation` + TextPattern） | 覆盖 Office/浏览器/多数原生控件；部分 App（游戏、部分 Electron）取不到 → 用户触发 Ctrl+C 回退，**不自动读剪贴板** |
| 截图 | Windows.Graphics.Capture（WinRT）+ 自绘区域选择遮罩 | Snipping API 无公开编程接口给第三方做区域截取；Graphics Capture 需处理多显示器/DPI 缩放坐标 |
| OCR | Windows.Media.Ocr（本地） | 语言包依赖系统已装 OCR 语言；缺失时明示并引导安装，不云端兜底传图 |
| 朗读回退 | OneCore 语音（`Windows.Media.SpeechSynthesis`）优先，SAPI 兜底 | OneCore 有 en-US/en-GB 自然音色；SAPI 音色老旧仅兜底 |
| 密钥 | Credential Manager（`CredRead/CredWrite`） | 与 Keychain 对位；token/Key 不落明文文件 |
| 开机自启 | 注册表 Run 键 / 任务计划 | 设置项控制，默认关 |
| 更新 | Tauri updater + 签名 | 需代码签名证书（付费项，发布前决策）；未签名 SmartScreen 警告如实告知 |
| 安装包 | MSI/NSIS（Tauri bundler） | CI windows runner 构建；真机验证不可省 |

## 5. 浏览器扩展：manifest 权限与 native messaging 协议

### 5.1 权限清单（目标态，收窄现 1.1.0）

现 1.1.0：`permissions: storage/activeTab/contextMenus`，
`host_permissions: translate.googleapis.com, api-free.deepl.com,
api.deepl.com, https://*/*`，content script `<all_urls>`。
问题：`https://*/*` 过宽，上架审核与用户信任都扣分。

目标：

```jsonc
{
  "manifest_version": 3,
  "permissions": [
    "storage",          // 本地设置/离线队列
    "activeTab",        // 用户触发时访问当前 tab
    "contextMenus",     // 右键翻译
    "nativeMessaging",  // 连桌面 App 写 L0（新增）
    "scripting"         // 按需注入，替代 <all_urls> 常驻 content script
  ],
  "host_permissions": [
    "https://translate.googleapis.com/*",
    "https://api-free.deepl.com/*",
    "https://api.deepl.com/*"
    // 删除 https://*/*；AI 自定义 endpoint 走 optional_host_permissions 按需申请
  ],
  "optional_host_permissions": ["https://*/*"],
  "commands": { "toggle-translate": {"suggested_key": {"default": "Alt+T"}},
                "translate-selection": {"suggested_key": {"default": "Alt+Q"}} }
}
```

取舍说明：全文沉浸式翻译需要读页面 DOM——用 `activeTab`+`scripting`
在用户点图标/快捷键时注入，代价是不能"打开页面自动翻译"；
若要自动翻译，须保留 `<all_urls>` 并在上架说明里论证。**默认选前者**
（权限最小化），自动翻译做成用户主动开启的 optional 权限。

### 5.2 Native Messaging 协议

- Host 名：`com.wuglow.desktop`；桌面 App 安装时注册 host manifest
  （macOS: `~/Library/Application Support/Google/Chrome/NativeMessagingHosts/`，
  Edge 对应目录；Windows: 注册表 `HKCU\Software\Google\Chrome\NativeMessagingHosts\com.wuglow.desktop`）。
  Host 程序即核心的 `wuglow-native-host` 二进制（stdio，4 字节小端长度前缀 + UTF-8 JSON，单消息 ≤1MB）。
- 安全：host manifest `allowed_origins` 只列自家扩展 ID；host 校验
  消息 schema、限流（60/min）、不执行任何消息内指令字符串；
  扩展不传 API Key/密码，登录态只传"已登录用户 ID + device_id"由桌面校验。
- 桌面未运行/未安装：扩展降级为本地模式（本地历史/统计照常），
  事件进离线队列（`storage.local`，上限 1000 条，FIFO），连上后补发；
  UI 明示"未连接桌面 App，记忆暂存本地"，不假装已同步。

消息信封（请求/响应同构）：

```jsonc
{ "v": 1, "id": "uuid", "type": "event.record", "ts": 1735689600,
  "device_id": "uuid", "client": "browser_extension",
  "payload": { /* 按 type */ } }
// 响应：{ "v":1, "id":"同请求", "ok": true, "result": {...} }
// 错误：{ "v":1, "id":"同请求", "ok": false,
//         "error": {"code":"unauthorized|invalid_argument|rate_limited|internal",
//                   "message":"...", "retryable": false} }
```

消息类型 v1：

| type | 方向 | payload 要点 |
|---|---|---|
| `hello` | 扩展→桌面 | 扩展版本、浏览器、device_id；桌面回核心版本、登录用户、能力集 |
| `event.record` | 扩展→桌面 | L0 事件草稿：`idempotency_key, action, source="browser_extension", entry(selection/double_click/copy/context_menu/full_page), surface, lemma?, lang, target_lang, translation_text, engine, app_context(域名), context_text?`（默认不带，敏感域名不带） |
| `translate.request` | 扩展→桌面 | 可选：让桌面核心翻译（带记忆注入）；桌面不在则扩展直连引擎 |
| `tts.speak` | 扩展→桌面 | 可选：统一音色朗读；回 `accepted`，音频在桌面播放 |
| `settings.get` | 扩展→桌面 | 拉共享设置（目标语言、音色、敏感域名名单） |
| `sync.state` | 双向 | 登录态/最近同步状态变化通知 |

`app_context` 扩展侧只传**域名**（如 `github.com`），不传完整 URL
路径/查询串（防 token 泄漏进记忆库）。

## 6. TTS 抽象（Edge TTS 统一）

### 6.1 路由定版

```
英文朗读：Edge TTS（en-US / en-GB 音色）→ 系统 TTS → DeepSeek（不标口音）
中文朗读：Edge TTS（zh-CN 音色）→ 系统 TTS → DeepSeek
其他语言：Edge TTS 对应 locale → 系统 TTS → DeepSeek
```

- 三端音色列表与设置项一致：设置存 `voice_id`（如 `en-US-AriaNeural`、
  `en-GB-SoniaNeural`、`zh-CN-XiaoxiaoNeural`），美式/英式即选不同
  voice，不再单独做口音开关（机主 2026-12-30 已删口音选项，此为其
  跨端正解）。
- 实际引擎必须明示（现行口径）：回退发生时 UI 显示实际来源，
  不静默切换；缓存键含 provider+voice+lang+文本哈希，旧缓存失效不删文件。
- 单飞闸门、点击即重读、短词句末标点防吞尾音（p3l 修复）为核心
  `wuglow-tts` 统一语义，三端共用，不各写一套。

### 6.2 接口

```rust
pub trait TtsProvider {
    fn id(&self) -> ProviderId;               // edge | system | deepseek
    async fn voices(&self, lang: &Lang) -> Result<Vec<VoiceInfo>>;
    async fn synthesize(&self, req: &SpeakRequest) -> Result<AudioStream>;
    // SpeakRequest { text, lang, voice_id, rate, idempotency_key }
    // AudioStream { mime, bytes/stream, duration_hint }
}
pub struct TtsRouter { /* 按 §6.1 顺序尝试，记录实际 provider 供 UI 明示 */ }
```

系统 TTS 在 macOS/Windows 是"直接发声"而非产音频字节：抽象层允许
provider 返回 `AudioStream::NativeUtterance`，由壳的 `AudioPlayer`
执行；Edge/DeepSeek 返回音频字节，壳播放。三端播放完成/点击计数
口径一致（记喇叭点击，completed 仅学习信号）。

### 6.3 Edge TTS 风险如实（实施前必须知情）

- Edge TTS 无官方公开 API，现行接入走 Edge 浏览器朗读的非官方
  WebSocket 端点（`speech.platform.bing.com`，需模拟 Edge 客户端
  token/UA）。**可用但非官方承诺**：端点可能变更/限流/封禁；
  商业化分发有服务条款风险。
- 对策：① provider 可插拔，端点失效自动回退系统 TTS 并明示；
  ② 音频缓存降低请求量；③ 商业化前评估 Azure Speech 官方 API
  （同音色体系、按量付费）作为正式通道，接口不变只换 provider 实现；
  ④ 不把 Edge TTS 写成"官方支持"对外宣传。
- 扩展侧：可直连 Edge TTS（fetch/WebSocket）或经 native messaging
  交桌面；默认交桌面保证音色一致，桌面不在时扩展直连。

## 7. 多端记忆与同步口径

1. **L0 多端产生**：每端事件 UUIDv7 + `idempotency_key`（逻辑请求级，
   防重试重复写；真实重复操作不去重）。云同步 upsert 按
   `(user_id, idempotency_key)` 唯一；L1 聚合按 `user_id` 统一重算，
   各端不维护私有 L1 事实——本地 L1 只是缓存，冲突以 L0 重算为准。
2. **MCP 只挂桌面/云端**：扩展事件先进 L0 再被 MCP 读；MCP 五 scope
   与审计沿用 `MEMORY_V2_DESIGN.md` §12，不因三端放宽。
3. **敏感名单分端**：`excluded_apps` 统一表加 `platform` 列：
   macOS bundle id、Windows exe 名、浏览器域名三套分别维护；
   命中即采集端拦截（不写 L0、不上传、不注入），加入名单删该来源
   已采集事件并重算（现行隐私从严口径）。
4. **划词语义差异**：macOS AX、Windows UIA、扩展 DOM selection；
   失败回退剪贴板**必须用户触发**，三端一致，禁止自动读剪贴板。
5. **OCR 本地优先**：Vision / Windows.Media.Ocr / WASM；
   整页截图不传云端；识别文本按所选翻译引擎发送，敏感来源不采。
6. **登录态**：同一云同步账号，`device_id` 区分来源；扩展复用桌面
   登录态（native messaging hello 校验），无桌面时扩展可独立登录
   同一账号。未验证邮箱不能同步（403 口径不变）。
7. **context_text**：默认不外传、不进云同步、不进备份明文（现行）；
   扩展侧默认不采集上下文。

## 8. macOS 迁移路径（如实分期）

Mac 现 Swift AppKit 是已验证资产（P0 安全、弹窗、记忆全链），
**不推倒重写、不迁 Tauri UI**（机主架构图里 macOS 写 Tauri，
与现行原生 UI 的取舍在此明示，请机主确认是否真要换壳）：

| 期 | 做什么 | 风险/收益 |
|---|---|---|
| M0（现行） | Swift App 独立演进；核心先在 Windows 落地验证 | 零风险；双份逻辑暂时并存 |
| M1 | 核心以静态库经 FFI（UniFFI 生成 Swift 绑定）进 Mac，先接**纯逻辑**：设置模型、TTS 路由/缓存键、事件构造、语言识别 | 低风险；Swift UI 不动，逻辑开始单源 |
| M2 | 记忆 L0/L1/L2、翻译调度、云同步客户端下沉核心；Swift 只剩 UI+平台 trait 实现（AX/截图/OCR/Keychain/播放） | 中风险：SQLite 同库双写过渡期须单写者原则（核心接管写，Swift 只读旧路径关闭） |
| M3 | MCP server 由核心提供（替换 Python 脚本）；native host 由核心二进制提供 | 低风险 |
| M4（可选） | 评估 Mac UI 是否迁 Tauri 与 Windows 共用前端 | 高风险高成本：现 AppKit UI 已按 Demo 打磨多轮，迁 Tauri 等于重做视觉验收；**默认不做**，除非机主明确要求 |

数据库接管红线：核心与 Swift 共用同一 `memory.db` 时，
schema 迁移只由一方执行、WAL+busy_timeout、迁移前备份校验
（沿用 `MEMORY_V2_DESIGN.md` §3.6）；接管失败可回退 Swift 旧路径，
不丢用户数据、不清历史。

## 9. 实施顺序（机主已授权直接做）

1. `core/` workspace：types/settings/memory/tts/translate/sync/mcp 骨架+单测，
   Edge TTS provider（非官方端点，§6.3 对策齐备）。
2. Windows Tauri 壳接核心：主窗口翻译/历史/统计/设置/朗读先行，
   UIA 划词、Graphics Capture+OCR、Credential Manager 随后。
3. 扩展：权限收窄、native messaging 客户端+离线队列、事件写 L0；
   桌面 native host 注册（Mac 先行，Windows 随壳）。
4. Mac M1 FFI 接入纯逻辑；M2 记忆/翻译下沉。
5. 三端契约测试：同一事件/设置/音色 JSON 在三端往返一致；
   CI 分平台构建（macos/windows runner + 扩展打包校验）。

未决/外部阻塞（如实）：云同步生产部署（机主定保留）、Windows 代码签名
证书（付费）、Edge TTS 商业条款（§6.3）、扩展上架审核（权限收窄后
仍需隐私政策页）。以上不阻塞本地开发与真机验证。

### 6.4 音色选择与 API 音色自动识别（机主 2026-12-31 补充）

音色选择列表统一含：Edge 美式（en-US-*）、Edge 英式（en-GB-*）、
Edge 中文（zh-CN-*）、DeepSeek（stella/tide，官方仅此二）、系统音色。
用户新增 API（DeepSeek/Azure Speech/OpenAI 兼容 TTS 等）时，核心调
该 provider 的 `voices()` 自动识别其音色并加入列表，标注来源 provider；
识别失败/接口无音色列表时明示"该 API 未提供音色列表"，只列已知音色，
不编造。音色列表缓存带 provider+账号指纹，Key 更换后重新识别。
