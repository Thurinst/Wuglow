//! 朗读回退与音色目录（§4 OneCore 优先、SAPI 兜底；§6 TTS 路由；
//! 机主 2026-12-31 音色选择定版）。
//!
//! 统一音色列表结构（设置页下拉按 provider 分组）：
//! - `edge:*`     Edge TTS 美式/英式（+中文）内置目录，合成经共享
//!   核心 `wuglow-tts` EdgeProvider（§6.3 非官方端点，失败明示
//!   回退系统，不静默冒充）。
//! - `deepseek:*` DeepSeek 官方音色 stella/tide，合成经核心
//!   DeepSeekProvider；Key 只在 api_base 为 deepseek.com 时从
//!   Credential Manager 取（防把其他厂商 Key 发给 DeepSeek），
//!   无 Key/厂商不对明确报错（贝壳/白浪官方 API 未开放，不入列）。
//! - `system:*`   OneCore 枚举音色，合成已接通（返回 WAV 字节）；
//!   OneCore 不可用时 SAPI 原生发声兜底，结果明示 provider。
//! - `api:*`      新增 API 时自动识别的音色：保存 API 设置后由
//!   command 层探测（已知厂商目录 + OpenAI 兼容 `/audio/voices`），
//!   解析为同一结构存入设置，自动加入列表（`discover` 纯函数）。
//!   合成已接通：`api:<tag>:<voice>` 按设置映射（api_base +
//!   tts_model/识别到的语音模型）经核心 ApiTtsProvider 走 OpenAI
//!   兼容 `POST {base}/audio/speech`；Key 只在 tag 与当前 api_base
//!   厂商一致时从 Credential Manager 注入，不落明文、不串厂商；
//!   模型未识别/失败明确报错，前端明示回退系统语音。
//!
//! 美式/英式即选不同 voice（§6.1），不再单独做口音开关。

use super::{PlatformError, PlatformResult, SpeechOutcome, VoiceInfo};

fn entry(
    id: &str,
    name: &str,
    language: &str,
    gender: &str,
    provider: &str,
    source: &str,
    available: bool,
) -> VoiceInfo {
    VoiceInfo {
        id: id.to_string(),
        name: name.to_string(),
        language: language.to_string(),
        gender: gender.to_string(),
        provider: provider.to_string(),
        source: source.to_string(),
        available,
    }
}

/// 内置音色目录：Edge 美式/英式/中文 + DeepSeek 官方音色，合成
/// 通道已接共享核心（见模块头）。英式用现行目录 Hollie/Oliver
/// （2027-01-01 Mac p3o 实查 Edge voices list：en-GB 仅此两项，
/// 旧 Sonia/Ryan 已下架）；中文晓晓/云希同 Mac 定版顺序。
pub fn builtin_catalog() -> Vec<VoiceInfo> {
    vec![
        entry(
            "edge:en-US-AriaNeural",
            "Aria（美式女声）",
            "en-US",
            "female",
            "edge",
            "builtin",
            true,
        ),
        entry(
            "edge:en-US-GuyNeural",
            "Guy（美式男声）",
            "en-US",
            "male",
            "edge",
            "builtin",
            true,
        ),
        entry(
            "edge:en-GB-HollieNeural",
            "Hollie（英式女声）",
            "en-GB",
            "female",
            "edge",
            "builtin",
            true,
        ),
        entry(
            "edge:en-GB-OliverNeural",
            "Oliver（英式男声）",
            "en-GB",
            "male",
            "edge",
            "builtin",
            true,
        ),
        entry(
            "edge:zh-CN-XiaoxiaoNeural",
            "晓晓（中文女声）",
            "zh-CN",
            "female",
            "edge",
            "builtin",
            true,
        ),
        entry(
            "edge:zh-CN-YunxiNeural",
            "云希（中文男声）",
            "zh-CN",
            "male",
            "edge",
            "builtin",
            true,
        ),
        entry(
            "deepseek:stella",
            "海星 stella（女声）",
            "zh-CN",
            "female",
            "deepseek",
            "builtin",
            true,
        ),
        entry(
            "deepseek:tide",
            "暗潮 tide（男声）",
            "zh-CN",
            "male",
            "deepseek",
            "builtin",
            true,
        ),
    ]
}

/// 已知厂商 API 的音色目录：新增 API 时按 api_base 域名自动识别，
/// 无需用户手填。未知厂商走 `/audio/voices` 探测（command 层）。
pub fn known_provider_voices(api_base: &str) -> Vec<VoiceInfo> {
    let base = api_base.to_ascii_lowercase();
    if base.contains("deepseek.com") {
        return builtin_catalog()
            .into_iter()
            .filter(|v| v.provider == "deepseek")
            .map(|mut v| {
                v.source = "api_discovered".to_string();
                v
            })
            .collect();
    }
    if base.contains("openai.com") {
        // OpenAI 无音色列表接口，用官方声明目录（与 Mac p3o / 核心
        // OPENAI_DECLARED_VOICES 同一份 11 项）。
        return wuglow_tts::OPENAI_DECLARED_VOICES
            .iter()
            .map(|name| {
                entry(
                    &format!("api:openai:{name}"),
                    &format!("OpenAI {name}"),
                    "",
                    "",
                    "api",
                    "api_discovered",
                    true,
                )
            })
            .collect();
    }
    Vec::new()
}

/// 解析 OpenAI 兼容 `/audio/voices` 响应（纯函数可单测）。
/// 容忍三种常见形态：`{"data":[{id,name,language,gender}]}`、
/// `{"voices":[...]}`、顶层数组（对象或字符串）。解析不出返回空，
/// 不编造音色。
pub fn parse_discovered_voices(json: &serde_json::Value, provider_tag: &str) -> Vec<VoiceInfo> {
    let items: Vec<&serde_json::Value> = match json {
        serde_json::Value::Array(arr) => arr.iter().collect(),
        serde_json::Value::Object(map) => ["data", "voices", "items"]
            .iter()
            .find_map(|k| map.get(*k).and_then(|v| v.as_array()))
            .map(|arr| arr.iter().collect())
            .unwrap_or_default(),
        _ => Vec::new(),
    };
    let tag = sanitize_tag(provider_tag);
    items
        .into_iter()
        .filter_map(|item| match item {
            serde_json::Value::String(id) if !id.trim().is_empty() => Some(entry(
                &format!("api:{tag}:{}", id.trim()),
                id.trim(),
                "",
                "",
                "api",
                "api_discovered",
                true,
            )),
            serde_json::Value::Object(map) => {
                let id = map
                    .get("id")
                    .or_else(|| map.get("voice_id"))
                    .or_else(|| map.get("name"))
                    .and_then(|v| v.as_str())
                    .map(str::trim)
                    .filter(|s| !s.is_empty())?;
                let name = map
                    .get("name")
                    .or_else(|| map.get("display_name"))
                    .and_then(|v| v.as_str())
                    .unwrap_or(id);
                let language = map
                    .get("language")
                    .or_else(|| map.get("lang"))
                    .or_else(|| map.get("locale"))
                    .and_then(|v| v.as_str())
                    .unwrap_or("");
                let gender = map.get("gender").and_then(|v| v.as_str()).unwrap_or("");
                Some(entry(
                    &format!("api:{tag}:{id}"),
                    name,
                    language,
                    gender,
                    "api",
                    "api_discovered",
                    true,
                ))
            }
            _ => None,
        })
        .collect()
}

fn sanitize_tag(s: &str) -> String {
    let tag: String = s
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | '-') {
                c
            } else {
                '-'
            }
        })
        .collect();
    let tag = tag.trim_matches('-').to_string();
    if tag.is_empty() {
        "custom".to_string()
    } else {
        tag
    }
}

/// 从 api_base 提取厂商 tag，供 `api:<tag>:<voice>` ID。走核心设置
/// 模型同一映射（`api.openai.com` -> "openai"，不是域名首段 "api"），
/// 与 core/native-host 的 endpoint 绑定口径一致。
pub fn provider_tag_from_base(api_base: &str) -> String {
    wuglow_settings::vendor_tag_from_base(api_base)
}

/// 合并音色列表：内置 + 系统枚举 + API 识别，按 id 去重
/// （先到先得，API 识别的 DeepSeek 与内置同 id 时保留内置条目，
/// 但把 source 升级为 api_discovered 以示已识别到该 API）。
pub fn merge_catalog(system: Vec<VoiceInfo>, discovered: Vec<VoiceInfo>) -> Vec<VoiceInfo> {
    let mut out = builtin_catalog();
    for mut voice in discovered {
        // 旧版存下的 api:* 条目 available=false（当时合成未接通）；
        // 通道已接通，合并时升级，避免列表仍标「预留」。
        if voice.provider == "api" {
            voice.available = true;
        }
        if let Some(existing) = out.iter_mut().find(|v| v.id == voice.id) {
            existing.source = "api_discovered".to_string();
        } else {
            out.push(voice);
        }
    }
    for voice in system {
        if !out.iter().any(|v| v.id == voice.id) {
            out.push(voice);
        }
    }
    out
}

/// 语言前缀匹配（`en` 匹配 `en-US`，`zh` 匹配 `zh-CN`/`zh-Hans`）。
pub fn language_matches(voice_language: &str, want: &str) -> bool {
    let v = voice_language.to_ascii_lowercase();
    let w = want.to_ascii_lowercase();
    v == w || v.starts_with(&format!("{w}-")) || w.starts_with(&format!("{v}-"))
}

/// 系统音色列表（OneCore 枚举）。非 Windows 返回空列表，
/// 前端据此只显示内置/API 预留条目并提示。
#[cfg(windows)]
pub fn system_voices() -> PlatformResult<Vec<VoiceInfo>> {
    imp::system_voices()
}
#[cfg(not(windows))]
pub fn system_voices() -> PlatformResult<Vec<VoiceInfo>> {
    Ok(Vec::new())
}

/// 完整音色目录（内置 + 系统 + 传入的 API 识别条目）。
pub fn voice_catalog(discovered: Vec<VoiceInfo>) -> PlatformResult<Vec<VoiceInfo>> {
    Ok(merge_catalog(system_voices()?, discovered))
}

/// 结构化音色 ID 路由（纯函数）：返回 (provider, 裸 voice_id)。
/// `api:*` 的裸 ID 为 `<tag>:<voice>`（旧版无 tag 时为裸 voice）。
pub fn route_voice(voice_id: &str) -> Option<(&'static str, &str)> {
    for prefix in ["edge", "deepseek", "system", "api"] {
        if let Some(rest) = voice_id
            .strip_prefix(prefix)
            .and_then(|r| r.strip_prefix(':'))
        {
            if !rest.is_empty() {
                return Some((prefix, rest));
            }
        }
    }
    None
}

/// 经共享核心合成 Edge/DeepSeek 音色，返回音频字节（前端播放）。
/// DeepSeek Key 门控：仅当 `api_base` 指向 deepseek.com 时才从
/// Credential Manager 取 `api_key`，避免把其他厂商的 Key 发给
/// DeepSeek；厂商不对/无 Key 明确报错，由前端明示回退系统语音。
fn synthesize_core(
    provider: &str,
    voice: &str,
    text: &str,
    language: Option<&str>,
    rate: Option<f64>,
    api_base: Option<&str>,
    model: Option<&str>,
    tts_model: Option<&str>,
) -> PlatformResult<SpeechOutcome> {
    use base64::Engine;
    use wuglow_tts::{
        ApiTtsProvider, AudioOutput, DeepSeekProvider, EdgeProvider, SpeakRequest, TtsProvider,
    };
    use wuglow_types::{Lang, ProviderId, SecretString};

    let lang = Lang::new(language.unwrap_or("en-US"));
    let mut req = SpeakRequest::new(text, lang);
    req.voice_id = Some(voice.to_string());
    if let Some(r) = rate {
        req.rate = r as f32;
    }
    let (provider_id, output) = match provider {
        "edge" => {
            req.voice_provider = Some(ProviderId::Edge);
            let out = EdgeProvider.synthesize(&req).map_err(|e| {
                PlatformError::unavailable(format!(
                    "Edge 朗读失败（非官方端点可能限流或变更）：{e}"
                ))
            })?;
            ("edge", out)
        }
        "deepseek" => {
            let base_ok = api_base
                .map(|b| b.to_ascii_lowercase().contains("deepseek.com"))
                .unwrap_or(false);
            if !base_ok {
                return Err(PlatformError::unavailable(
                    "DeepSeek 音色需先在翻译服务里填 DeepSeek API 地址与 Key（当前 API 地址不是 DeepSeek，未取用已存 Key）",
                ));
            }
            let key = super::secrets::get("api_key")?.filter(|k| !k.trim().is_empty());
            let Some(key) = key else {
                return Err(PlatformError::unavailable(
                    "DeepSeek 音色未配置 API Key，请在翻译服务里保存 Key",
                ));
            };
            req.voice_provider = Some(ProviderId::Deepseek);
            let out = DeepSeekProvider::new(Some(SecretString::new(key)))
                .synthesize(&req)
                .map_err(|e| PlatformError::unavailable(format!("DeepSeek 朗读失败：{e}")))?;
            ("deepseek", out)
        }
        "api" => {
            // 设置映射（核心 ApiEndpoint）：base + 语音模型 + Key 槽位。
            // 先验厂商绑定与模型，再取 Key——tag 与当前 api_base 不符
            // 或模型未识别时不取用已存 Key、不发请求，明示原因。
            let base = api_base.map(str::trim).filter(|b| !b.is_empty());
            let Some(base) = base else {
                return Err(PlatformError::unavailable(format!(
                    "音色 api:{voice} 需先在翻译服务里保存 API 地址与 Key（当前未填 API 地址）"
                )));
            };
            let (tag, bare_voice) = match voice.split_once(':') {
                Some((tag, v)) if !v.trim().is_empty() => (tag.to_string(), v.to_string()),
                _ => (provider_tag_from_base(base), voice.to_string()),
            };
            // 旧版 tag 提取把 api.* 域名都记成 "api"；单端点壳里视为
            // 当前端点的遗留条目，重新保存 API 后会以正确 tag 识别。
            let base_tag = provider_tag_from_base(base);
            if tag != base_tag && tag != "api" {
                return Err(PlatformError::unavailable(format!(
                    "音色 api:{voice} 属于厂商 {tag}，当前 API 地址是 {base}（厂商 {base_tag}），未取用已存 Key、未发送请求；请切回该厂商 API 或重新识别音色"
                )));
            }
            let endpoint = wuglow_settings::ApiEndpoint {
                id: base_tag.clone(),
                display_name: base_tag.clone(),
                base_url: base.to_string(),
                model: model.map(String::from),
                tts_model: tts_model.map(String::from),
                secret_ref: Some("api_key".to_string()),
                discover_tts_voices: true,
            };
            let Some(speech_model) = endpoint.resolved_tts_model() else {
                return Err(PlatformError::unavailable(format!(
                    "未识别到 {base_tag} 的语音模型（保存 API 时未从模型列表识别到语音模型），未编造模型、未取用已存 Key；请在翻译服务里填写语音模型"
                )));
            };
            let key =
                super::secrets::get(&endpoint.secret_slot())?.filter(|k| !k.trim().is_empty());
            let Some(key) = key else {
                return Err(PlatformError::unavailable(
                    "API 音色未配置 API Key，请在翻译服务里保存 Key",
                ));
            };
            req.voice_provider = Some(ProviderId::Api);
            req.voice_id = Some(format!("{base_tag}:{bare_voice}"));
            let out = ApiTtsProvider::new(
                base_tag,
                endpoint.display_name.clone(),
                base.to_string(),
                Some(speech_model),
                Some(SecretString::new(key)),
            )
            .synthesize(&req)
            .map_err(|e| PlatformError::unavailable(format!("API 朗读失败：{e}")))?;
            ("api", out)
        }
        _ => unreachable!("route_voice only yields edge/deepseek/api here"),
    };
    match output {
        AudioOutput::Bytes {
            mime,
            bytes,
            voice_id,
        } => Ok(SpeechOutcome {
            provider: provider_id.to_string(),
            voice_name: Some(voice_id.clone()),
            // 核心 api:* 输出已带 <tag>:<voice>，拼前缀即完整选择 ID。
            voice_id: Some(format!("{provider_id}:{voice_id}")),
            mime: Some(mime),
            audio_base64: Some(base64::engine::general_purpose::STANDARD.encode(bytes)),
            spoken_natively: false,
        }),
        AudioOutput::NativeUtterance { .. } => Err(PlatformError::unavailable(
            "核心 TTS 返回原生发声指令，本壳无对应播放器",
        )),
    }
}

/// 合成朗读。`voice_id` 为结构化 ID（见模块头）：`edge:*` /
/// `deepseek:*` / `api:*` 经共享核心合成（跨平台，api 走 OpenAI
/// 兼容 /audio/speech）；`system:*` 或裸 OneCore ID 走 OneCore，
/// 失败 SAPI 兜底。`model`/`tts_model` 为设置里的翻译模型与语音
/// 模型（语音模型可由保存 API 时从模型列表自动识别填入）。
pub fn synthesize(
    text: &str,
    language: Option<&str>,
    voice_id: Option<&str>,
    rate: Option<f64>,
    api_base: Option<&str>,
    model: Option<&str>,
    tts_model: Option<&str>,
) -> PlatformResult<SpeechOutcome> {
    if text.trim().is_empty() {
        return Err(PlatformError::invalid("朗读文本为空"));
    }
    if let Some(id) = voice_id {
        if let Some((provider @ ("edge" | "deepseek" | "api"), voice)) = route_voice(id) {
            return synthesize_core(
                provider, voice, text, language, rate, api_base, model, tts_model,
            );
        }
    }
    #[cfg(windows)]
    {
        imp::synthesize(text, language, voice_id, rate)
    }
    #[cfg(not(windows))]
    {
        let _ = (language, voice_id, rate);
        Err(PlatformError::unsupported("OneCore 朗读"))
    }
}

#[cfg(windows)]
mod imp {
    use super::super::win::{map_err, wide, ComGuard, RoGuard};
    use super::super::{PlatformError, PlatformResult, SpeechOutcome, VoiceInfo};
    use super::{entry, language_matches};
    use base64::Engine;
    use windows::core::{Interface, HSTRING, PCWSTR};
    use windows::Media::SpeechSynthesis::{SpeechSynthesizer, VoiceGender, VoiceInformation};
    use windows::Storage::Streams::{DataReader, IInputStream};
    use windows::Win32::System::Com::{CoCreateInstance, CLSCTX_ALL};

    fn voice_info(v: &VoiceInformation) -> Option<VoiceInfo> {
        let id = v.Id().ok()?.to_string();
        let name = v
            .DisplayName()
            .map(|s| s.to_string())
            .unwrap_or_else(|_| id.clone());
        let language = v.Language().map(|s| s.to_string()).unwrap_or_default();
        let gender = match v.Gender() {
            Ok(VoiceGender::Female) => "female",
            Ok(VoiceGender::Male) => "male",
            _ => "",
        };
        Some(entry(
            &format!("system:{id}"),
            &name,
            &language,
            gender,
            "system",
            "system_enumerated",
            true,
        ))
    }

    pub fn system_voices() -> PlatformResult<Vec<VoiceInfo>> {
        let _ro = RoGuard::new()?;
        let all = SpeechSynthesizer::AllVoices().map_err(map_err("SpeechSynthesizer.AllVoices"))?;
        Ok(all.into_iter().filter_map(|v| voice_info(&v)).collect())
    }

    pub fn synthesize(
        text: &str,
        language: Option<&str>,
        voice_id: Option<&str>,
        rate: Option<f64>,
    ) -> PlatformResult<SpeechOutcome> {
        match synthesize_onecore(text, language, voice_id, rate) {
            Ok(outcome) => Ok(outcome),
            Err(onecore_err) => {
                // SAPI 兜底（§4）：成功则明示 provider=sapi；
                // 两者都失败时把两个原因都报出来，不静默。
                speak_sapi(text, rate)
                    .map(|()| SpeechOutcome {
                        provider: "sapi".to_string(),
                        voice_id: None,
                        voice_name: None,
                        mime: None,
                        audio_base64: None,
                        spoken_natively: true,
                    })
                    .map_err(|sapi_err| {
                        PlatformError::unavailable(format!(
                            "OneCore 朗读失败（{}）；SAPI 兜底也失败（{}）",
                            onecore_err.message, sapi_err.message
                        ))
                    })
            }
        }
    }

    fn synthesize_onecore(
        text: &str,
        language: Option<&str>,
        voice_id: Option<&str>,
        rate: Option<f64>,
    ) -> PlatformResult<SpeechOutcome> {
        let _ro = RoGuard::new()?;
        let synth = SpeechSynthesizer::new().map_err(map_err("SpeechSynthesizer"))?;

        // 选音色：结构化 ID 去前缀精确匹配 > 语言前缀匹配 > 系统默认。
        let want_id = voice_id.map(|id| id.strip_prefix("system:").unwrap_or(id));
        let all: Vec<VoiceInformation> = SpeechSynthesizer::AllVoices()
            .map_err(map_err("AllVoices"))?
            .into_iter()
            .collect();
        let chosen = want_id
            .and_then(|want| {
                all.iter()
                    .find(|v| v.Id().map(|i| i.to_string() == want).unwrap_or(false))
            })
            .or_else(|| {
                language.and_then(|lang| {
                    all.iter().find(|v| {
                        v.Language()
                            .map(|l| language_matches(&l.to_string(), lang))
                            .unwrap_or(false)
                    })
                })
            })
            .cloned();
        let (chosen_id, chosen_name) = match &chosen {
            Some(voice) => {
                synth.SetVoice(voice).map_err(map_err("SetVoice"))?;
                (
                    voice.Id().map(|i| format!("system:{}", i.to_string())).ok(),
                    voice.DisplayName().map(|n| n.to_string()).ok(),
                )
            }
            None => (None, None),
        };

        if let Some(rate) = rate {
            if let Ok(options) = synth.Options() {
                let _ = options.SetSpeakingRate(rate.clamp(0.5, 2.0));
            }
        }

        let stream = synth
            .SynthesizeTextToStreamAsync(&HSTRING::from(text))
            .map_err(map_err("SynthesizeTextToStreamAsync"))?
            .get()
            .map_err(map_err("SynthesizeTextToStreamAsync 等待"))?;
        let size = stream
            .Size()
            .map_err(map_err("SpeechSynthesisStream.Size"))?;
        let mime = stream
            .ContentType()
            .map(|c| c.to_string())
            .unwrap_or_else(|_| "audio/x-wav".to_string());
        let input: IInputStream = stream.cast().map_err(map_err("IInputStream"))?;
        let reader = DataReader::CreateDataReader(&input).map_err(map_err("DataReader"))?;
        reader
            .LoadAsync(size as u32)
            .map_err(map_err("DataReader.LoadAsync"))?
            .get()
            .map_err(map_err("DataReader.LoadAsync 等待"))?;
        let mut bytes = vec![0u8; size as usize];
        reader
            .ReadBytes(&mut bytes)
            .map_err(map_err("DataReader.ReadBytes"))?;
        if bytes.is_empty() {
            return Err(PlatformError::unavailable("OneCore 合成返回空音频"));
        }
        Ok(SpeechOutcome {
            provider: "onecore".to_string(),
            voice_id: chosen_id,
            voice_name: chosen_name,
            mime: Some(mime),
            audio_base64: Some(base64::engine::general_purpose::STANDARD.encode(&bytes)),
            spoken_natively: false,
        })
    }

    /// SAPI 原生发声兜底。同步 Speak 阻塞当前（spawn_blocking）线程
    /// 直到读完；停止控制对 SAPI 路径不生效（OneCore 路径前端停
    /// Audio 元素），如实标注于 README 验证边界。
    fn speak_sapi(text: &str, rate: Option<f64>) -> PlatformResult<()> {
        use windows::Win32::Media::Speech::{ISpVoice, SpVoice};
        let _com = ComGuard::new()?;
        let voice: ISpVoice = unsafe { CoCreateInstance(&SpVoice, None, CLSCTX_ALL) }
            .map_err(map_err("创建 SAPI SpVoice"))?;
        if let Some(rate) = rate {
            // SAPI rate 范围 -10..=10，1.0 倍速映射为 0。
            let sapi_rate = ((rate.clamp(0.5, 2.0) - 1.0) * 10.0).round() as i32;
            let _ = unsafe { voice.SetRate(sapi_rate.clamp(-10, 10)) };
        }
        let wide_text = wide(text);
        unsafe { voice.Speak(PCWSTR(wide_text.as_ptr()), 0, None) }
            .map_err(map_err("SAPI Speak"))?;
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn builtin_catalog_has_edge_us_uk_and_deepseek() {
        let cat = builtin_catalog();
        assert!(cat.iter().any(|v| v.id == "edge:en-US-AriaNeural"));
        // 英式现行目录 Hollie/Oliver（Sonia/Ryan 已下架，Mac p3o 实查）。
        assert!(cat.iter().any(|v| v.id == "edge:en-GB-HollieNeural"));
        assert!(cat.iter().any(|v| v.id == "edge:en-GB-OliverNeural"));
        assert!(!cat
            .iter()
            .any(|v| v.id.contains("Sonia") || v.id.contains("Ryan")));
        assert!(cat.iter().any(|v| v.id == "edge:zh-CN-YunxiNeural"));
        assert!(cat.iter().any(|v| v.id == "deepseek:stella"));
        assert!(cat.iter().any(|v| v.id == "deepseek:tide"));
        // 合成通道已接共享核心，内置音色不再是预留。
        assert!(cat.iter().all(|v| v.available));
    }

    #[test]
    fn route_voice_parsing() {
        assert_eq!(
            route_voice("edge:en-GB-HollieNeural"),
            Some(("edge", "en-GB-HollieNeural"))
        );
        assert_eq!(route_voice("deepseek:stella"), Some(("deepseek", "stella")));
        assert_eq!(route_voice("api:acme:v1"), Some(("api", "acme:v1")));
        assert_eq!(route_voice("edge:"), None);
        assert_eq!(route_voice("bare-onecore-id"), None);
    }

    #[test]
    fn deepseek_voice_gated_on_api_base_no_key_leak() {
        // api_base 不是 DeepSeek：明确报错且不取已存 Key（无网络调用）。
        let err = synthesize(
            "hello",
            Some("en-US"),
            Some("deepseek:stella"),
            None,
            Some("https://api.openai.com/v1"),
            None,
            None,
        )
        .unwrap_err();
        assert!(err.message.contains("未取用已存 Key"), "{}", err.message);
    }

    #[test]
    fn api_voice_gating_no_key_leak_no_invented_model() {
        // 未填 API 地址：明示，不发请求。
        let err =
            synthesize("hello", None, Some("api:acme:v1"), None, None, None, None).unwrap_err();
        assert!(err.message.contains("未填 API 地址"), "{}", err.message);
        // tag 与当前 api_base 厂商不符：不取 Key、不串厂商。
        let err = synthesize(
            "hello",
            None,
            Some("api:acme:v1"),
            None,
            Some("https://api.openai.com/v1"),
            None,
            None,
        )
        .unwrap_err();
        assert!(err.message.contains("未取用已存 Key"), "{}", err.message);
        // 厂商对但语音模型未识别（未知厂商 + 聊天模型）：不编造模型。
        let err = synthesize(
            "hello",
            None,
            Some("api:acme:v1"),
            None,
            Some("https://tts.acme.io/v1"),
            Some("acme-chat"),
            None,
        )
        .unwrap_err();
        assert!(err.message.contains("未识别到"), "{}", err.message);
        assert!(err.message.contains("未编造模型"), "{}", err.message);
    }

    #[test]
    fn known_provider_recognizes_deepseek_and_openai() {
        let ds = known_provider_voices("https://api.deepseek.com/v1");
        assert_eq!(ds.len(), 2);
        assert!(ds.iter().all(|v| v.source == "api_discovered"));
        let openai = known_provider_voices("https://api.openai.com/v1");
        assert_eq!(openai.len(), 11);
        assert!(openai.iter().all(|v| v.available));
        assert!(known_provider_voices("https://example.com/v1").is_empty());
    }

    #[test]
    fn parse_discovered_voices_shapes() {
        let v = serde_json::json!({"data":[{"id":"v1","name":"Voice 1","language":"en-US","gender":"female"},"v2"]});
        let out = parse_discovered_voices(&v, "acme");
        assert_eq!(out.len(), 2);
        assert_eq!(out[0].id, "api:acme:v1");
        assert_eq!(out[1].id, "api:acme:v2");
        assert!(out.iter().all(|v| v.available));
        assert!(parse_discovered_voices(&serde_json::json!({"nope":1}), "acme").is_empty());
    }

    #[test]
    fn merge_dedupes_and_marks_discovered() {
        let discovered = known_provider_voices("https://api.deepseek.com/v1");
        let merged = merge_catalog(Vec::new(), discovered);
        let stella: Vec<_> = merged
            .iter()
            .filter(|v| v.id == "deepseek:stella")
            .collect();
        assert_eq!(stella.len(), 1);
        assert_eq!(stella[0].source, "api_discovered");
    }

    #[test]
    fn language_prefix_match() {
        assert!(language_matches("en-US", "en"));
        assert!(language_matches("zh-Hans", "zh"));
        assert!(!language_matches("en-GB", "zh"));
    }

    #[test]
    fn provider_tag_extraction() {
        // 厂商 tag 不是域名首段：api.*/tts.* 前缀要去掉。
        assert_eq!(
            provider_tag_from_base("https://api.deepseek.com/v1"),
            "deepseek"
        );
        assert_eq!(
            provider_tag_from_base("https://api.openai.com/v1"),
            "openai"
        );
        assert_eq!(provider_tag_from_base("https://tts.acme.io"), "acme");
    }

    #[test]
    fn merge_upgrades_legacy_api_available() {
        let mut legacy = parse_discovered_voices(&serde_json::json!([{"id":"v1"}]), "acme");
        legacy[0].available = false;
        let merged = merge_catalog(Vec::new(), legacy);
        let v = merged.iter().find(|v| v.id == "api:acme:v1").unwrap();
        assert!(v.available, "旧存 api:* 条目合并时升级为已接通");
    }
}
