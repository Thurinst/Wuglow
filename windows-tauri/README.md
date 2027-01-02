# Wuglow Windows（Tauri + Rust）

与 Mac 版对齐的 Windows App：主窗口多语言翻译（自动识别源语言，目标中/英/日/韩/法/德/西/俄，
同语言自动翻转）、历史/收藏/搜索、使用统计、翻译服务设置（Google / AI OpenAI 兼容 / DeepL）。

## Windows 平台层（src-tauri/src/platform/）

按 `docs/ARCHITECTURE_THREE_CLIENTS_2026-12-31.md` §3/§4 实施，
`cfg(windows)` 隔离，非 Windows 平台为可编译 stub（统一返回
`unsupported_platform`）。失败可感知、不静默降级冒充成功。

| 能力 | 实现 | Tauri commands |
|---|---|---|
| 划词 | UI Automation TextPattern（焦点元素选区+exe 上下文），取不到回退用户已复制的剪贴板并明示来源 | `get_selection`；Alt+D 先取词再弹窗 |
| 截图 | Windows.Graphics.Capture（整屏/区域，物理像素，跨屏区域明确报错） | `list_monitors`、`capture_screen`、`capture_region` |
| OCR | Windows.Media.Ocr 原生 WinRT（替代 PowerShell 方案），语言包缺失明示引导、不云端传图 | `ocr_image`、`ocr_image_detail`、`capture_screen_ocr`、`ocr_languages` |
| 密钥 | Credential Manager（`Wuglow/<key>`），Key 不落明文/localStorage，旧明文 Key 自动迁移；`get` 不暴露给前端，翻译时 Rust 内部注入 | `secret_set`、`secret_delete`、`secret_exists` |
| 朗读 | OneCore 合成 WAV 字节前端播放，失败 SAPI 原生发声兜底，结果明示实际 provider | `speech_synthesize`、`voice_catalog`、`discover_api_voices` |

快捷键：Alt+D 划词弹窗、Alt+A 主窗口、Alt+S 截图页。
截图页「全屏截图识别」先隐藏主窗口再 Graphics Capture + 本地 OCR。

### 音色选择（统一列表结构）

设置页音色下拉按 provider 分组，设置只存结构化 ID：

- `edge:en-US-*` / `edge:en-GB-*` / `edge:zh-CN-*`：Edge 美式/英式/中文内置目录，
  合成经共享核心 `wuglow-tts` EdgeProvider（2027-01-02 接入；非官方端点，
  失败明示回退系统语音；英式 Hollie/Oliver，Sonia/Ryan 已下架）
- `deepseek:stella` / `deepseek:tide`：DeepSeek 官方音色，经核心 DeepSeekProvider
  合成；仅 api_base 指向 deepseek.com 时取 Credential Manager 的 `api_key`
  （防其他厂商 Key 误发），无 Key 明示报错（贝壳/白浪未开放不入列）
- `system:<OneCore Id>`：系统音色枚举，合成已接通
- `api:<厂商>:<voice>`：**新增 API 保存后自动识别**——已知厂商（DeepSeek/OpenAI）按域名
  给目录，未知厂商探测 OpenAI 兼容 `/audio/voices`，再看 `/models` 语音模型；
  识别到的音色元数据存入设置并自动加入列表（不存 Key）

## 构建

GitHub Actions `Windows Tauri Build`（windows-latest）产出 msi + nsis exe artifact。
本地开发：`npm install && npx tauri dev`（需 Rust 工具链）。

## 验证边界

- 平台模块在 Linux 上以 stub 形态通过单测（纯函数：PNG/裁剪/缩放/音色目录与识别解析等），
  并通过 `cargo check --target x86_64-pc-windows-msvc`（只查类型/签名，不链接不运行）。
- UIA 取词覆盖率、Graphics Capture 多屏/DPI、OCR 语言包、Credential Manager、
  OneCore/SAPI 实际发声均须 Windows 真机验收，CI 构建通过不等于真机可用。
- 区域选择遮罩 UI 未接入（受 P0 单会话/Esc/超时红线约束，须真机验收后做）；
  `capture_region` 原语已就绪。SAPI 兜底为同步发声，停止控制不生效。
