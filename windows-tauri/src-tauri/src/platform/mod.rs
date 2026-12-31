//! Windows 平台适配层（docs/ARCHITECTURE_THREE_CLIENTS_2026-12-31.md §3/§4）。
//!
//! 核心只认 trait、壳负责实现——共享核心 crate 尚未接入本壳之前，本模块以
//! 与 §3 trait 同语义的同步函数提供平台能力（Tauri command 层用
//! `spawn_blocking` 包成异步，COM/WinRT 调用不占 UI 线程）：
//!
//! | §3 trait          | 本模块                              | Windows 实现 |
//! |-------------------|-------------------------------------|--------------|
//! | SelectionProvider | `selection::current_selection`      | UI Automation TextPattern |
//! | ScreenCapture     | `capture::capture_full/region`      | Windows.Graphics.Capture |
//! | OcrEngine         | `ocr::recognize_png/bgra`           | Windows.Media.Ocr |
//! | SecretStore       | `secrets::get/set/delete`           | Credential Manager |
//! | AudioPlayer/TTS回退| `speech::synthesize/voices`        | OneCore 优先、SAPI 兜底 |
//!
//! 失败语义（§3）：失败必须可感知、不静默降级冒充成功。无选区是
//! `Ok(None)`，无权限/不支持/缺语言包是带 code 的 `PlatformError`；
//! 朗读回退时结果里明示实际 provider。剪贴板只在用户触发（快捷键/
//! 按钮）时由 command 层读取，本模块禁止自动轮询剪贴板。
//!
//! 非 Windows 平台：每个子模块提供可编译 stub，统一返回
//! `unsupported_platform`，使本 crate 在 Linux/macOS 上可 `cargo check`
//! 且前端能明确区分“平台不支持”与“调用失败”。

pub mod capture;
pub mod ocr;
pub mod secrets;
pub mod selection;
pub mod speech;

#[cfg(windows)]
pub(crate) mod win;

use serde::Serialize;
use std::fmt;

/// 平台层错误：`code` 供前端/核心分支判断，`message` 供用户可见提示。
#[derive(Debug, Clone, Serialize)]
pub struct PlatformError {
    pub code: String,
    pub message: String,
}

impl PlatformError {
    pub fn new(code: &str, message: impl Into<String>) -> Self {
        Self {
            code: code.to_string(),
            message: message.into(),
        }
    }
    pub fn unsupported(what: &str) -> Self {
        Self::new(
            "unsupported_platform",
            format!("{what} 仅 Windows 可用，当前平台为 stub"),
        )
    }
    pub fn invalid(message: impl Into<String>) -> Self {
        Self::new("invalid_argument", message)
    }
    pub fn unavailable(message: impl Into<String>) -> Self {
        Self::new("unavailable", message)
    }
    pub fn internal(message: impl Into<String>) -> Self {
        Self::new("internal", message)
    }
}

impl fmt::Display for PlatformError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "[{}] {}", self.code, self.message)
    }
}

impl std::error::Error for PlatformError {}

pub type PlatformResult<T> = Result<T, PlatformError>;

/// 物理像素矩形（虚拟屏幕坐标系，多显示器时可为负）。
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, serde::Deserialize)]
pub struct Rect {
    pub x: i32,
    pub y: i32,
    pub width: i32,
    pub height: i32,
}

impl Rect {
    pub fn validate(&self) -> PlatformResult<()> {
        if self.width <= 0 || self.height <= 0 {
            return Err(PlatformError::invalid(format!(
                "区域宽高必须为正：{}x{}",
                self.width, self.height
            )));
        }
        // 防御异常大区域导致巨额分配（单边上限 16384 物理像素）。
        if self.width > 16384 || self.height > 16384 {
            return Err(PlatformError::invalid(format!(
                "区域过大：{}x{}（单边上限 16384）",
                self.width, self.height
            )));
        }
        Ok(())
    }
}

/// 划词结果（§3 `Selection`）。`source` 明示来源，不冒充：
/// `ui_automation` 或 command 层回退的 `clipboard`。
#[derive(Debug, Clone, Serialize)]
pub struct Selection {
    pub text: String,
    /// 前台 App 标识（Windows 为 exe 文件名，如 `chrome.exe`）。
    pub app_context: Option<String>,
    pub bounds: Option<Rect>,
    pub source: String,
}

/// 原始 BGRA 图像（Graphics Capture 帧格式 B8G8R8A8），不直接序列化给前端。
#[derive(Debug, Clone)]
pub struct RawImage {
    pub width: u32,
    pub height: u32,
    /// 每像素 4 字节 BGRA，行紧密排列（无 stride padding），alpha 已置 255。
    pub bgra: Vec<u8>,
}

impl RawImage {
    pub fn validate(&self) -> PlatformResult<()> {
        let expect = (self.width as usize)
            .checked_mul(self.height as usize)
            .and_then(|n| n.checked_mul(4))
            .ok_or_else(|| PlatformError::invalid("图像尺寸溢出"))?;
        if self.width == 0 || self.height == 0 || self.bgra.len() != expect {
            return Err(PlatformError::invalid(format!(
                "图像数据不完整：{}x{} 期望 {expect} 字节，实际 {}",
                self.width,
                self.height,
                self.bgra.len()
            )));
        }
        Ok(())
    }
}

/// OCR 结果（§3 `OcrResult` 的壳侧形态）。
#[derive(Debug, Clone, Serialize)]
pub struct OcrOutcome {
    pub text: String,
    pub lines: Vec<String>,
    /// 实际使用的识别语言 tag（如 `zh-Hans` / `en-US`），明示不冒充。
    pub language: Option<String>,
}

/// 朗读音色条目。统一列表结构（机主 2026-12-31 音色选择定版）：
/// Edge 美式/英式 + DeepSeek + 系统 + 新增 API 自动识别的音色，
/// 全部以同一结构进设置页下拉，按 `provider` 分组。
///
/// `id` 为结构化 ID：`edge:en-US-AriaNeural`、`deepseek:stella`、
/// `system:<OneCore VoiceInformation.Id>`、`api:<provider>:<voice>`，
/// 设置里只存这个 ID，路由按前缀分发。
#[derive(Debug, Clone, Serialize, serde::Deserialize)]
pub struct VoiceInfo {
    pub id: String,
    pub name: String,
    pub language: String,
    pub gender: String,
    /// `edge` | `deepseek` | `system` | `api`（API 自动识别）。
    pub provider: String,
    /// `builtin`（Edge/DeepSeek 内置目录）| `system_enumerated`
    /// （OneCore 枚举）| `api_discovered`（新增 API 时自动识别）。
    pub source: String,
    /// 该 provider 的合成通道在本壳是否已接通。预留条目为 false，
    /// 选中时明确提示并回退系统语音，不静默冒充（§3/§6.1）。
    pub available: bool,
}

/// 朗读结果：OneCore 返回 WAV 字节由前端播放（§6 AudioStream 字节形态）；
/// SAPI 兜底为原生发声（§6 NativeUtterance），`audio_base64` 为空、
/// `spoken_natively=true`。`provider` 明示实际引擎，不静默切换。
#[derive(Debug, Clone, Serialize)]
pub struct SpeechOutcome {
    pub provider: String,
    pub voice_id: Option<String>,
    pub voice_name: Option<String>,
    pub mime: Option<String>,
    pub audio_base64: Option<String>,
    pub spoken_natively: bool,
}

/// 平台能力自报，供前端决定入口显隐与失败提示措辞。
#[derive(Debug, Clone, Serialize)]
pub struct Capabilities {
    pub os: String,
    pub selection: bool,
    pub capture: bool,
    pub ocr: bool,
    pub secrets: bool,
    pub speech: bool,
}

pub fn capabilities() -> Capabilities {
    Capabilities {
        os: std::env::consts::OS.to_string(),
        selection: cfg!(windows),
        capture: cfg!(windows),
        ocr: cfg!(windows),
        secrets: cfg!(windows),
        speech: cfg!(windows),
    }
}
