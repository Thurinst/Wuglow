//! Windows 公共小工具：COM/WinRT apartment 守卫、宽字符串、错误转换。
//! 仅 `cfg(windows)` 编译。

use super::{PlatformError, PlatformResult};
use windows::core::HRESULT;
use windows::Win32::System::Com::{CoInitializeEx, CoUninitialize, COINIT_MULTITHREADED};
use windows::Win32::System::WinRT::{RoInitialize, RoUninitialize, RO_INIT_MULTITHREADED};

/// RPC_E_CHANGED_MODE：当前线程已以另一种 apartment 初始化（如 Tauri
/// 主线程 STA）。此时不拥有初始化、也不反初始化，平台 API 在既有
/// apartment 内照常调用——这不是失败，不静默吞掉其他错误。
const RPC_E_CHANGED_MODE: HRESULT = HRESULT(0x8001_0106u32 as i32);

/// COM apartment 守卫：成功初始化（含 S_FALSE 的重复初始化）才在
/// Drop 时配平 `CoUninitialize`。
pub struct ComGuard {
    owned: bool,
}

impl ComGuard {
    pub fn new() -> PlatformResult<Self> {
        let hr = unsafe { CoInitializeEx(None, COINIT_MULTITHREADED) };
        if hr.is_ok() {
            Ok(Self { owned: true })
        } else if hr == RPC_E_CHANGED_MODE {
            Ok(Self { owned: false })
        } else {
            Err(PlatformError::internal(format!(
                "CoInitializeEx 失败：{hr:?}"
            )))
        }
    }
}

impl Drop for ComGuard {
    fn drop(&mut self) {
        if self.owned {
            unsafe { CoUninitialize() }
        }
    }
}

/// WinRT apartment 守卫，语义同 `ComGuard`。
pub struct RoGuard {
    owned: bool,
}

impl RoGuard {
    pub fn new() -> PlatformResult<Self> {
        match unsafe { RoInitialize(RO_INIT_MULTITHREADED) } {
            Ok(()) => Ok(Self { owned: true }),
            Err(e) if e.code() == RPC_E_CHANGED_MODE => Ok(Self { owned: false }),
            Err(e) => Err(PlatformError::internal(format!("RoInitialize 失败：{e}"))),
        }
    }
}

impl Drop for RoGuard {
    fn drop(&mut self) {
        if self.owned {
            unsafe { RoUninitialize() }
        }
    }
}

/// UTF-8 → NUL 结尾 UTF-16，供 PCWSTR/PWSTR 参数使用。
pub fn wide(s: &str) -> Vec<u16> {
    s.encode_utf16().chain(std::iter::once(0)).collect()
}

/// `windows::core::Error` → 平台错误，保留 HRESULT 便于真机定位。
pub fn map_err(context: &str) -> impl Fn(windows::core::Error) -> PlatformError + '_ {
    move |e| PlatformError::internal(format!("{context}：{e}（{:?}）", e.code()))
}
