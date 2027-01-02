//! Wuglow Windows 壳入口：翻译引擎 + 平台层 Tauri commands。
//! 平台能力实现见 `platform/`（ARCHITECTURE_THREE_CLIENTS §3/§4），
//! 本文件只做 command 暴露、spawn_blocking 包装与快捷键接线。

pub mod platform;

use platform::{Capabilities, OcrOutcome, Rect, Selection, SpeechOutcome, VoiceInfo};
use serde::{Deserialize, Serialize};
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
    if out.is_empty() {
        Err("Google 翻译无结果".into())
    } else {
        Ok(out)
    }
}

fn deepl(req: &TranslateReq) -> Result<String, String> {
    if req.api_key.trim().is_empty() {
        return Err("请先在设置填写 DeepL Key".into());
    }
    let lang = match req.target.as_str() {
        "zh" => "ZH",
        "en" => "EN-US",
        "ja" => "JA",
        "ko" => "KO",
        "fr" => "FR",
        "de" => "DE",
        "es" => "ES",
        "ru" => "RU",
        _ => "EN-US",
    };
    let v: serde_json::Value = ureq::post("https://api-free.deepl.com/v2/translate")
        .set(
            "Authorization",
            &format!("DeepL-Auth-Key {}", req.api_key.trim()),
        )
        .send_json(serde_json::json!({"text":[req.text],"target_lang":lang}))
        .map_err(|e| e.to_string())?
        .into_json()
        .map_err(|e| e.to_string())?;
    v["translations"][0]["text"]
        .as_str()
        .map(|s| s.to_string())
        .ok_or_else(|| "DeepL 无结果".to_string())
}

fn ai(req: &TranslateReq) -> Result<String, String> {
    if req.api_key.trim().is_empty() {
        return Err("请先在设置填写 AI Key".into());
    }
    let base = if req.api_base.trim().is_empty() {
        "https://api.deepseek.com/v1"
    } else {
        req.api_base.trim().trim_end_matches('/')
    };
    let model = if req.model.trim().is_empty() {
        "deepseek-chat"
    } else {
        req.model.trim()
    };
    let name = match req.target.as_str() {
        "zh" => "中文",
        "en" => "English",
        "ja" => "日本語",
        "ko" => "한국어",
        "fr" => "français",
        "de" => "Deutsch",
        "es" => "español",
        "ru" => "русский",
        _ => "English",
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
    v["choices"][0]["message"]["content"]
        .as_str()
        .map(|s| s.trim().to_string())
        .ok_or_else(|| "AI 无结果".to_string())
}

fn urlencoding(s: &str) -> String {
    let mut out = String::new();
    for b in s.bytes() {
        match b {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'~' => {
                out.push(b as char)
            }
            _ => out.push_str(&format!("%{b:02X}")),
        }
    }
    out
}

#[tauri::command]
async fn translate(mut req: TranslateReq) -> Result<String, String> {
    blocking(move || {
        // Key 优先用前端传入（兼容旧版）；为空时从 Credential Manager
        // 注入（§3 SecretStore：Key 不落明文、前端不持有）。
        if req.api_key.trim().is_empty() && req.engine != "google" {
            if let Ok(Some(key)) = platform::secrets::get("api_key") {
                req.api_key = key;
            }
        }
        match req.engine.as_str() {
            "deepl" => deepl(&req),
            "ai" => ai(&req),
            _ => google(&req),
        }
    })
    .await
}

/// 在阻塞线程池执行平台/COM/网络调用，不占 UI 线程（P0 红线）。
async fn blocking<T, F>(f: F) -> Result<T, String>
where
    T: Send + 'static,
    F: FnOnce() -> Result<T, String> + Send + 'static,
{
    tauri::async_runtime::spawn_blocking(f)
        .await
        .map_err(|e| e.to_string())?
}

fn perr<T>(r: platform::PlatformResult<T>) -> Result<T, String> {
    r.map_err(|e| e.to_string())
}

// ---------- 平台能力自报 ----------

#[tauri::command]
fn platform_capabilities() -> Capabilities {
    platform::capabilities()
}

// ---------- 划词（UI Automation，用户触发剪贴板回退） ----------

#[tauri::command]
async fn get_selection(
    app: tauri::AppHandle,
    allow_clipboard_fallback: Option<bool>,
) -> Result<Option<Selection>, String> {
    let selection = blocking(|| perr(platform::selection::current_selection())).await?;
    if selection.is_some() {
        return Ok(selection);
    }
    // 回退只在用户触发（快捷键/按钮）且调用方显式允许时读剪贴板，
    // 来源明示 clipboard，不冒充 UIA 取词（§3/§7.4）。
    if allow_clipboard_fallback.unwrap_or(false) {
        if let Ok(text) = app.clipboard().read_text() {
            if !text.trim().is_empty() {
                return Ok(Some(Selection {
                    text,
                    app_context: None,
                    bounds: None,
                    source: "clipboard".to_string(),
                }));
            }
        }
    }
    Ok(None)
}

// ---------- 截图（Graphics Capture） ----------

#[derive(Serialize)]
struct CaptureOutcome {
    png_base64: String,
    width: u32,
    height: u32,
}

fn capture_outcome(img: platform::RawImage) -> Result<CaptureOutcome, String> {
    use base64::Engine;
    let png = perr(platform::capture::encode_png(&img))?;
    Ok(CaptureOutcome {
        png_base64: base64::engine::general_purpose::STANDARD.encode(png),
        width: img.width,
        height: img.height,
    })
}

#[tauri::command]
async fn list_monitors() -> Result<Vec<platform::capture::MonitorInfo>, String> {
    blocking(|| perr(platform::capture::list_monitors())).await
}

#[tauri::command]
async fn capture_screen(monitor_index: Option<usize>) -> Result<CaptureOutcome, String> {
    blocking(move || capture_outcome(perr(platform::capture::capture_full(monitor_index))?)).await
}

/// 区域为虚拟屏幕物理像素坐标，须完整落在单块显示器内。
#[tauri::command]
async fn capture_region(region: Rect) -> Result<CaptureOutcome, String> {
    blocking(move || capture_outcome(perr(platform::capture::capture_region(region))?)).await
}

// ---------- OCR（Windows.Media.Ocr 原生 WinRT） ----------

/// 前端粘贴/拖入图片 base64 → 本地 OCR。返回纯文本保持旧前端契约；
/// 需要行/语言明细时用 `ocr_image_detail`。
#[tauri::command]
async fn ocr_image(base64_png: String, language: Option<String>) -> Result<String, String> {
    Ok(ocr_image_detail(base64_png, language).await?.text)
}

#[tauri::command]
async fn ocr_image_detail(
    base64_png: String,
    language: Option<String>,
) -> Result<OcrOutcome, String> {
    blocking(move || {
        use base64::Engine;
        let raw = base64_png.split(',').last().unwrap_or(&base64_png);
        let bytes = base64::engine::general_purpose::STANDARD
            .decode(raw)
            .map_err(|e| format!("图片 base64 解码失败：{e}"))?;
        perr(platform::ocr::recognize_png(&bytes, language.as_deref()))
    })
    .await
}

#[derive(Serialize)]
struct CaptureOcrOutcome {
    text: String,
    lines: Vec<String>,
    language: Option<String>,
    png_base64: String,
    width: u32,
    height: u32,
}

/// 全屏截图 + 本地 OCR 一步完成（帧 BGRA 直达 OCR，不绕 PNG；
/// PNG 仅供前端预览）。前端调用前应先隐藏主窗口避免拍到自己。
#[tauri::command]
async fn capture_screen_ocr(
    monitor_index: Option<usize>,
    language: Option<String>,
) -> Result<CaptureOcrOutcome, String> {
    blocking(move || {
        let img = perr(platform::capture::capture_full(monitor_index))?;
        let ocr = perr(platform::ocr::recognize_bgra(&img, language.as_deref()))?;
        let shot = capture_outcome(img)?;
        Ok(CaptureOcrOutcome {
            text: ocr.text,
            lines: ocr.lines,
            language: ocr.language,
            png_base64: shot.png_base64,
            width: shot.width,
            height: shot.height,
        })
    })
    .await
}

#[tauri::command]
async fn ocr_languages() -> Result<Vec<String>, String> {
    blocking(|| perr(platform::ocr::available_languages())).await
}

// ---------- 密钥（Credential Manager；get 不暴露给前端） ----------

#[tauri::command]
async fn secret_set(key: String, value: String) -> Result<(), String> {
    blocking(move || perr(platform::secrets::set(&key, &value))).await
}

#[tauri::command]
async fn secret_delete(key: String) -> Result<(), String> {
    blocking(move || perr(platform::secrets::delete(&key))).await
}

#[tauri::command]
async fn secret_exists(key: String) -> Result<bool, String> {
    blocking(move || perr(platform::secrets::exists(&key))).await
}

// ---------- 音色目录与朗读（Edge/DeepSeek 预留 + 系统 + API 识别） ----------

/// 统一音色列表：内置 Edge 美式/英式 + DeepSeek + OneCore 系统枚举
/// + 前端存下的 API 自动识别条目（discovered），按 id 去重合并。
#[tauri::command]
async fn voice_catalog(discovered: Option<Vec<VoiceInfo>>) -> Result<Vec<VoiceInfo>, String> {
    blocking(move || {
        perr(platform::speech::voice_catalog(
            discovered.unwrap_or_default(),
        ))
    })
    .await
}

#[derive(Serialize)]
struct DiscoverOutcome {
    voices: Vec<VoiceInfo>,
    note: String,
    /// 从 /models 识别到的语音模型（供前端填入设置 ttsModel）；
    /// 模型不是音色，不再把模型名冒充音色条目。
    tts_model: Option<String>,
}

/// 新增 API 时自动识别音色并加入列表：
/// 1) 已知厂商（DeepSeek/OpenAI）按域名直接给出目录；
/// 2) 未知厂商探测 OpenAI 兼容 `GET {base}/audio/voices`、`/voices`；
/// 3) 仍无音色则看 `/models` 里是否有语音模型，有则作为 tts_model
///    返回供设置保存（模型不是音色，不冒充音色条目）。
/// 识别不到返回空 + 说明，不编造音色。Key 只用于本次探测请求头：
/// 前端刚输入的优先，否则壳从 Credential Manager 注入已存 Key；
/// 不落盘、不回传前端（存 Key 走 secret_set）。
#[tauri::command]
async fn discover_api_voices(
    api_base: String,
    api_key: Option<String>,
) -> Result<DiscoverOutcome, String> {
    blocking(move || {
        let base = if api_base.trim().is_empty() {
            "https://api.deepseek.com/v1".to_string()
        } else {
            api_base.trim().trim_end_matches('/').to_string()
        };
        let known = platform::speech::known_provider_voices(&base);
        if !known.is_empty() {
            return Ok(DiscoverOutcome {
                note: format!("已识别厂商音色 {} 个", known.len()),
                voices: known,
                tts_model: None,
            });
        }
        let tag = platform::speech::provider_tag_from_base(&base);
        let key = match api_key.filter(|k| !k.trim().is_empty()) {
            Some(k) => k,
            None => platform::secrets::get("api_key")
                .ok()
                .flatten()
                .unwrap_or_default(),
        };
        let get_json = |url: &str| -> Option<serde_json::Value> {
            let mut req = ureq::get(url);
            if !key.trim().is_empty() {
                req = req.set("Authorization", &format!("Bearer {}", key.trim()));
            }
            req.call().ok()?.into_json().ok()
        };
        for url in [
            format!("{base}/audio/voices"),
            format!("{base}/voices"),
            format!("{base}/v1/audio/voices"),
            format!("{base}/v1/voices"),
        ] {
            if let Some(json) = get_json(&url) {
                let voices = platform::speech::parse_discovered_voices(&json, &tag);
                if !voices.is_empty() {
                    return Ok(DiscoverOutcome {
                        note: format!("从 {url} 识别到音色 {} 个", voices.len()),
                        voices,
                        tts_model: None,
                    });
                }
            }
        }
        for url in [format!("{base}/models"), format!("{base}/v1/models")] {
            if let Some(json) = get_json(&url) {
                let tts_models: Vec<String> = json
                    .get("data")
                    .and_then(|d| d.as_array())
                    .map(|arr| {
                        arr.iter()
                            .filter_map(|m| m.get("id").and_then(|i| i.as_str()))
                            .filter(|id| {
                                let id = id.to_ascii_lowercase();
                                id.contains("tts") || id.contains("speech")
                            })
                            .map(String::from)
                            .collect()
                    })
                    .unwrap_or_default();
                if let Some(first) = tts_models.first() {
                    return Ok(DiscoverOutcome {
                        note: format!(
                            "未从该 API 识别到音色列表（无 /audio/voices）；识别到语音模型 {}（共 {} 个），已填入语音模型，音色需手动确认该厂商 voice_id",
                            first,
                            tts_models.len()
                        ),
                        voices: Vec::new(),
                        tts_model: Some(first.clone()),
                    });
                }
            }
        }
        Ok(DiscoverOutcome {
            voices: Vec::new(),
            note: "未从该 API 识别到音色（无 /audio/voices 且模型列表无语音模型），未编造音色".to_string(),
            tts_model: None,
        })
    })
    .await
}

/// 朗读：edge:/deepseek:/api: 经共享核心合成（DeepSeek 仅当
/// api_base 指向 deepseek.com 时取已存 Key；api: 按 tag 绑定当前
/// api_base + 语音模型映射走 /audio/speech）；system:* 走 OneCore
/// （WAV 字节前端播放），失败 SAPI 兜底。失败明确报错，前端明示
/// 回退系统语音并显示实际 provider。
#[tauri::command]
async fn speech_synthesize(
    text: String,
    language: Option<String>,
    voice_id: Option<String>,
    rate: Option<f64>,
    api_base: Option<String>,
    model: Option<String>,
    tts_model: Option<String>,
) -> Result<SpeechOutcome, String> {
    blocking(move || {
        perr(platform::speech::synthesize(
            &text,
            language.as_deref(),
            voice_id.as_deref(),
            rate,
            api_base.as_deref(),
            model.as_deref(),
            tts_model.as_deref(),
        ))
    })
    .await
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
                    if event.state() != ShortcutState::Pressed {
                        return;
                    }
                    match shortcut.key {
                        Code::KeyD => {
                            // 先取词（焦点还在来源 App）再 show 弹窗；
                            // UIA 取不到才回退用户已复制的剪贴板内容。
                            let app = app.clone();
                            std::thread::spawn(move || {
                                let selection = platform::selection::current_selection()
                                    .ok()
                                    .flatten()
                                    .or_else(|| {
                                        app.clipboard()
                                            .read_text()
                                            .ok()
                                            .filter(|t| !t.trim().is_empty())
                                            .map(|text| Selection {
                                                text,
                                                app_context: None,
                                                bounds: None,
                                                source: "clipboard".to_string(),
                                            })
                                    });
                                if let (Some(selection), Some(w)) =
                                    (selection, app.get_webview_window("popup"))
                                {
                                    let _ = w.show();
                                    let _ = w.set_focus();
                                    let _ = w.emit("popup-text", selection);
                                }
                            });
                        }
                        Code::KeyA => {
                            if let Some(w) = app.get_webview_window("main") {
                                let _ = w.show();
                                let _ = w.set_focus();
                            }
                        }
                        Code::KeyS => {
                            if let Some(w) = app.get_webview_window("main") {
                                let _ = w.show();
                                let _ = w.set_focus();
                                let _ = w.emit("goto", "ocr");
                            }
                        }
                        _ => {}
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
        .invoke_handler(tauri::generate_handler![
            translate,
            platform_capabilities,
            get_selection,
            list_monitors,
            capture_screen,
            capture_region,
            ocr_image,
            ocr_image_detail,
            capture_screen_ocr,
            ocr_languages,
            secret_set,
            secret_delete,
            secret_exists,
            voice_catalog,
            discover_api_voices,
            speech_synthesize,
            read_clipboard
        ])
        .run(tauri::generate_context!())
        .expect("error while running Wuglow");
}
