//! 划词取文本（§3 SelectionProvider / §4 UI Automation）。
//!
//! 路径：`IUIAutomation::GetFocusedElement` → TextPattern →
//! `GetSelection` → 首个 TextRange 全文。覆盖 Office/浏览器/多数原生
//! 控件；取不到（无焦点元素、无 TextPattern、选区为空）返回
//! `Ok(None)`，由 command 层按用户触发语义回退到剪贴板（用户先
//! Ctrl+C 再按快捷键），本模块绝不自动读剪贴板。
//!
//! 调用时机注意：必须在弹窗抢焦点之前调用，否则焦点元素变成自家
//! WebView。快捷键 handler 先取词、再 show 弹窗（见 lib.rs）。

use super::{PlatformResult, Selection};

#[cfg(windows)]
pub fn current_selection() -> PlatformResult<Option<Selection>> {
    imp::current_selection()
}

#[cfg(not(windows))]
pub fn current_selection() -> PlatformResult<Option<Selection>> {
    Err(super::PlatformError::unsupported("UI Automation 划词"))
}

#[cfg(windows)]
mod imp {
    use super::super::win::{map_err, ComGuard};
    use super::super::{PlatformResult, Rect, Selection};
    use windows::core::PWSTR;
    use windows::Win32::Foundation::CloseHandle;
    use windows::Win32::System::Com::{CoCreateInstance, CLSCTX_INPROC_SERVER};
    use windows::Win32::System::Threading::{
        OpenProcess, QueryFullProcessImageNameW, PROCESS_NAME_WIN32,
        PROCESS_QUERY_LIMITED_INFORMATION,
    };
    use windows::Win32::UI::Accessibility::{
        CUIAutomation, IUIAutomation, IUIAutomationElement, IUIAutomationTextPattern,
        UIA_TextPatternId,
    };

    pub fn current_selection() -> PlatformResult<Option<Selection>> {
        let _com = ComGuard::new()?;
        let automation: IUIAutomation =
            unsafe { CoCreateInstance(&CUIAutomation, None, CLSCTX_INPROC_SERVER) }
                .map_err(map_err("创建 IUIAutomation"))?;

        let focused = match unsafe { automation.GetFocusedElement() } {
            Ok(el) => el,
            // 无焦点元素不是错误，是“当前无选区”。
            Err(_) => return Ok(None),
        };

        // 无 TextPattern（游戏、部分 Electron/自绘控件）→ 无选区，
        // 交 command 层走用户触发的 Ctrl+C 回退，不在此冒充成功。
        let pattern: IUIAutomationTextPattern =
            match unsafe { focused.GetCurrentPatternAs(UIA_TextPatternId) } {
                Ok(p) => p,
                Err(_) => return Ok(None),
            };

        let ranges =
            unsafe { pattern.GetSelection() }.map_err(map_err("TextPattern.GetSelection"))?;
        let count = unsafe { ranges.Length() }.map_err(map_err("TextRangeArray.Length"))?;
        if count <= 0 {
            return Ok(None);
        }
        let range =
            unsafe { ranges.GetElement(0) }.map_err(map_err("TextRangeArray.GetElement"))?;
        // -1 = 取选区全文。
        let text = unsafe { range.GetText(-1) }
            .map_err(map_err("TextRange.GetText"))?
            .to_string();
        if text.trim().is_empty() {
            return Ok(None);
        }

        Ok(Some(Selection {
            text,
            app_context: process_exe_name(&focused),
            bounds: element_bounds(&focused),
            source: "ui_automation".to_string(),
        }))
    }

    fn element_bounds(el: &IUIAutomationElement) -> Option<Rect> {
        let r = unsafe { el.CurrentBoundingRectangle() }.ok()?;
        let (width, height) = (r.right - r.left, r.bottom - r.top);
        if width <= 0 || height <= 0 {
            return None;
        }
        Some(Rect {
            x: r.left,
            y: r.top,
            width,
            height,
        })
    }

    /// 焦点元素所属进程的 exe 文件名（如 `chrome.exe`），供敏感名单
    /// （§7.3 Windows exe 名）与 app_context 使用。取不到返回 None，
    /// 不因上下文缺失丢弃已取到的选区文本。
    fn process_exe_name(el: &IUIAutomationElement) -> Option<String> {
        let pid = unsafe { el.CurrentProcessId() }.ok()?;
        if pid <= 0 {
            return None;
        }
        let handle =
            unsafe { OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, pid as u32) }.ok()?;
        let mut buf = vec![0u16; 1024];
        let mut size = buf.len() as u32;
        let result = unsafe {
            QueryFullProcessImageNameW(
                handle,
                PROCESS_NAME_WIN32,
                PWSTR(buf.as_mut_ptr()),
                &mut size,
            )
        };
        let _ = unsafe { CloseHandle(handle) };
        result.ok()?;
        let path = String::from_utf16_lossy(&buf[..size as usize]);
        let name = path.rsplit(['\\', '/']).next().unwrap_or(&path).to_string();
        if name.is_empty() {
            None
        } else {
            Some(name)
        }
    }
}
