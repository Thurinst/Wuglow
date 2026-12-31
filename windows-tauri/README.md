# Wuglow Windows（Tauri + Rust）

与 Mac 版对齐的 Windows App：主窗口多语言翻译（自动识别源语言，目标中/英/日/韩/法/德/西/俄，
同语言自动翻转）、历史/收藏/搜索、使用统计、系统语音朗读（音色可选）、
翻译服务设置（Google / AI OpenAI 兼容 / DeepL，Key 只存本机）、
划词弹窗（任意应用复制后 Alt+D）、截图 OCR（Win+Shift+S 后粘贴，Windows 自带 OCR）、
Alt+A 主窗口、Alt+S 截图页。

构建：GitHub Actions `Windows Tauri Build`（windows-latest）产出 msi + nsis exe artifact。
本地开发：`npm install && npx tauri dev`（需 Rust 工具链）。
