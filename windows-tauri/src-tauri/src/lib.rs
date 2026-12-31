use serde::Deserialize;
use tauri::{Emitter, Manager};
use tauri_plugin_clipboard_manager::ClipboardExt;
use tauri_plugin_global_shortcut::{Code, GlobalShortcutExt, Modifiers, Shortcut, ShortcutState};

#[derive(Deserialize)]
struct TranslateReq {
    text: String,
    target: String,
    engine: String,
    #[serde(default)]
    api_key: String,
    #[serde(default)]
    api_base: String,
    #[serde(default)]
    model: String,
}

fn google(req: &TranslateReq) -> Result<String, String> {
    let url = format!(
        "https://translate.googleapis.com/translate_a/single?client=gtx&sl=auto&tl={}&dt=t&q={}",
        req.target,
        urlencoding(&req.text)
    );
    let v: serde_json::Value = ureq::get(&url)
        .call()
        .map_err(|e| e.to_string())?
        .into_json()
        .map_err(|e| e.to_string())?;
    let mut out = String::new();
    if let Some(parts) = v.get(0).and_then(|x| x.as_array()) {
        for p in parts {
            if let Some(s) = p.get(0).and_then(|x| x.as_str()) {
                out.push_str(s);
            }
        }
    }
    if out.is_empty() { Err("Google 翻译无结果".into()) } else { Ok(out) }
}

fn deepl(req: &TranslateReq) -> Result<String, String> {
    if req.api_key.trim().is_empty() { return Err("请先在设置填写 DeepL Key".into()); }
    let lang = match req.target.as_str() {
        "zh" => "ZH", "en" => "EN-US", "ja" => "JA", "ko" => "KO",
        "fr" => "FR", "de" => "DE", "es" => "ES", "ru" => "RU", _ => "EN-US",
    };
    let v: serde_json::Value = ureq::post("https://api-free.deepl.com/v2/translate")
        .set("Authorization", &format!("DeepL-Auth-Key {}", req.api_key.trim()))
        .send_json(serde_json::json!({"text":[req.text],"target_lang":lang}))
        .map_err(|e| e.to_string())?
        .into_json().map_err(|e| e.to_string())?;
    v["translations"][0]["text"].as_str().map(|s| s.to_string())
        .ok_or_else(|| "DeepL 无结果".to_string())
}

fn ai(req: &TranslateReq) -> Result<String, String> {
    if req.api_key.trim().is_empty() { return Err("请先在设置填写 AI Key".into()); }
    let base = if req.api_base.trim().is_empty() { "https://api.deepseek.com/v1" } else { req.api_base.trim().trim_end_matches('/') };
    let model = if req.model.trim().is_empty() { "deepseek-chat" } else { req.model.trim() };
    let name = match req.target.as_str() {
        "zh" => "中文", "en" => "English", "ja" => "日本語", "ko" => "한국어",
        "fr" => "français", "de" => "Deutsch", "es" => "español", "ru" => "русский", _ => "English",
    };
    let v: serde_json::Value = ureq::post(&format!("{base}/chat/completions"))
        .set("Authorization", &format!("Bearer {}", req.api_key.trim()))
        .send_json(serde_json::json!({
            "model": model,
            "messages": [
                {"role":"system","content":format!("Translate the user text into {name}. Output only the translation. Keep abbreviations and proper nouns as-is.")},
                {"role":"user","content":req.text}
            ]
        }))
        .map_err(|e| e.to_string())?
        .into_json().map_err(|e| e.to_string())?;
    v["choices"][0]["message"]["content"].as_str().map(|s| s.trim().to_string())
        .ok_or_else(|| "AI 无结果".to_string())
}

fn urlencoding(s: &str) -> String {
    let mut out = String::new();
    for b in s.bytes() {
        match b {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'~' => out.push(b as char),
            _ => out.push_str(&format!("%{b:02X}")),
        }
    }
    out
}

#[tauri::command]
async fn translate(req: TranslateReq) -> Result<String, String> {
    tauri::async_runtime::spawn_blocking(move || match req.engine.as_str() {
        "deepl" => deepl(&req),
        "ai" => ai(&req),
        _ => google(&req),
    })
    .await
    .map_err(|e| e.to_string())?
}

/// 截图 OCR：前端粘贴/拖入图片 base64，落临时文件后调用 Windows 自带 OCR（PowerShell WinRT）。
#[tauri::command]
async fn ocr_image(base64_png: String) -> Result<String, String> {
    tauri::async_runtime::spawn_blocking(move || {
        use base64::Engine;
        let raw = base64_png.split(',').last().unwrap_or(&base64_png);
        let bytes = base64::engine::general_purpose::STANDARD.decode(raw).map_err(|e| e.to_string())?;
        let path = std::env::temp_dir().join("wuglow-ocr.png");
        std::fs::write(&path, bytes).map_err(|e| e.to_string())?;
        let script = format!(r#"
Add-Type -AssemblyName System.Runtime.WindowsRuntime
$null = [Windows.Storage.StorageFile,Windows.Storage,ContentType=WindowsRuntime]
$null = [Windows.Graphics.Imaging.BitmapDecoder,Windows.Graphics.Imaging,ContentType=WindowsRuntime]
$null = [Windows.Media.Ocr.OcrEngine,Windows.Media.Ocr,ContentType=WindowsRuntime]
function Await($task, $type) {{
  $m = [System.WindowsRuntimeSystemExtensions].GetMethods() | Where-Object {{ $_.Name -eq 'AsTask' -and $_.GetParameters().Count -eq 1 -and $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncOperation`1' }} | Select-Object -First 1
  $t = $m.MakeGenericMethod($type).Invoke($null, @($task))
  $t.Wait(-1) | Out-Null
  $t.Result
}}
$file = Await ([Windows.Storage.StorageFile]::GetFileFromPathAsync('{}')) ([Windows.Storage.StorageFile])
$stream = Await ($file.OpenAsync([Windows.Storage.FileAccessMode]::Read)) ([Windows.Storage.Streams.IRandomAccessStream])
$decoder = Await ([Windows.Graphics.Imaging.BitmapDecoder]::CreateAsync($stream)) ([Windows.Graphics.Imaging.BitmapDecoder])
$bitmap = Await ($decoder.GetSoftwareBitmapAsync()) ([Windows.Graphics.Imaging.SoftwareBitmap])
$engine = [Windows.Media.Ocr.OcrEngine]::TryCreateFromUserProfileLanguages()
if (-not $engine) {{ throw 'Windows OCR 语言包未安装' }}
$result = Await ($engine.RecognizeAsync($bitmap)) ([Windows.Media.Ocr.OcrResult])
$result.Text
"#, path.display());
        let out = std::process::Command::new("powershell")
            .args(["-NoProfile", "-ExecutionPolicy", "Bypass", "-Command", &script])
            .output().map_err(|e| e.to_string())?;
        let text = String::from_utf8_lossy(&out.stdout).trim().to_string();
        if text.is_empty() {
            Err(format!("OCR 无结果：{}", String::from_utf8_lossy(&out.stderr).trim()))
        } else { Ok(text) }
    })
    .await
    .map_err(|e| e.to_string())?
}

#[tauri::command]
fn read_clipboard(app: tauri::AppHandle) -> Result<String, String> {
    app.clipboard().read_text().map_err(|e| e.to_string())
}

pub fn run() {
    tauri::Builder::default()
        .plugin(tauri_plugin_clipboard_manager::init())
        .plugin(
            tauri_plugin_global_shortcut::Builder::new()
                .with_handler(|app, shortcut, event| {
                    if event.state() != ShortcutState::Pressed { return; }
                    let key = format!("{:?}", shortcut.key);
                    if key.contains('D') {
                        if let Ok(text) = app.clipboard().read_text() {
                            if let Some(w) = app.get_webview_window("popup") {
                                let _ = w.show();
                                let _ = w.set_focus();
                                let _ = w.emit("popup-text", text);
                            }
                        }
                    } else if key.contains('A') {
                        if let Some(w) = app.get_webview_window("main") {
                            let _ = w.show();
                            let _ = w.set_focus();
                        }
                    } else if key.contains('S') {
                        if let Some(w) = app.get_webview_window("main") {
                            let _ = w.show();
                            let _ = w.set_focus();
                            let _ = w.emit("goto", "ocr");
                        }
                    }
                })
                .build(),
        )
        .setup(|app| {
            let gs = app.global_shortcut();
            for code in [Code::KeyD, Code::KeyA, Code::KeyS] {
                let _ = gs.register(Shortcut::new(Some(Modifiers::ALT), code));
            }
            Ok(())
        })
        .invoke_handler(tauri::generate_handler![translate, ocr_image, read_clipboard])
        .run(tauri::generate_context!())
        .expect("error while running Wuglow");
}
