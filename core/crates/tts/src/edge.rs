//! Edge TTS provider over the **unofficial** Edge read-aloud WebSocket
//! endpoint (§6.3). This is not an official Microsoft API: the endpoint may
//! change, rate-limit or block; commercial distribution carries ToS risk.
//! Mitigations wired here: provider is pluggable, failure surfaces to the
//! router which falls back to system TTS *with the actual provider shown*,
//! and synthesized audio is cached by the router to cut request volume.
//! Before commercial release, evaluate Azure Speech (same voice family)
//! as the official channel — only this module would change.

use crate::sha256::sha256_hex;
use crate::{AudioOutput, SpeakRequest, TtsProvider, VoiceDiscovery, VoiceInfo, VoiceSource};
use serde::Deserialize;
use wuglow_types::{now_unix_secs, uuid_v7, CoreError, Lang, ProviderId, Result};

/// Public client token embedded in Edge; required by the endpoint.
const TRUSTED_CLIENT_TOKEN: &str = "6A5AA1D4EAFF4E9FB37E23D68491D6F4";
const CHROMIUM_VERSION: &str = "130.0.2849.68";
const WS_BASE: &str = "wss://speech.platform.bing.com/consumer/speech/synthesize/readaloud/edge/v1";
const VOICES_URL: &str =
    "https://speech.platform.bing.com/consumer/speech/synthesize/readaloud/voices/list";

/// Sec-MS-GEC: SHA256 of (Windows file-time ticks rounded down to 5 min,
/// concatenated with the trusted client token), uppercase hex.
pub fn sec_ms_gec(unix_secs: i64) -> String {
    // Seconds between 1601-01-01 and 1970-01-01.
    let win_secs = unix_secs + 11_644_473_600;
    let rounded = win_secs - (win_secs % 300);
    let ticks = rounded * 10_000_000;
    sha256_hex(format!("{ticks}{TRUSTED_CLIENT_TOKEN}").as_bytes()).to_uppercase()
}

pub fn escape_xml(s: &str) -> String {
    s.replace('&', "&amp;")
        .replace('<', "&lt;")
        .replace('>', "&gt;")
        .replace('"', "&quot;")
        .replace('\'', "&apos;")
}

/// Default Edge voice per language (§6.1): US/UK English and zh-CN are the
/// first-class entries in the unified voice list.
pub fn default_voice_for(lang: &Lang) -> &'static str {
    match lang.as_str() {
        "en-GB" => "en-GB-SoniaNeural",
        "zh-CN" | "zh" => "zh-CN-XiaoxiaoNeural",
        "ja" | "ja-JP" => "ja-JP-NanamiNeural",
        "ko" | "ko-KR" => "ko-KR-SunHiNeural",
        "fr" | "fr-FR" => "fr-FR-DeniseNeural",
        "de" | "de-DE" => "de-DE-KatjaNeural",
        "es" | "es-ES" => "es-ES-ElviraNeural",
        "ru" | "ru-RU" => "ru-RU-SvetlanaNeural",
        _ => "en-US-AriaNeural",
    }
}

pub fn build_ssml(text: &str, voice_id: &str, rate: f32) -> String {
    let locale = voice_id
        .split('-')
        .take(2)
        .collect::<Vec<_>>()
        .join("-");
    let rate_pct = ((rate - 1.0) * 100.0).round() as i32;
    let rate_str = if rate_pct >= 0 {
        format!("+{rate_pct}%")
    } else {
        format!("{rate_pct}%")
    };
    format!(
        "<speak version='1.0' xmlns='http://www.w3.org/2001/10/synthesis' xml:lang='{locale}'>\
         <voice name='{voice_id}'><prosody rate='{rate_str}'>{}</prosody></voice></speak>",
        escape_xml(text)
    )
}

fn ws_url() -> String {
    format!(
        "{WS_BASE}?TrustedClientToken={TRUSTED_CLIENT_TOKEN}\
         &Sec-MS-GEC={}&Sec-MS-GEC-Version=1-{CHROMIUM_VERSION}&ConnectionId={}",
        sec_ms_gec(now_unix_secs()),
        uuid_v7().replace('-', "")
    )
}

/// Parse one binary WS frame: 2-byte BE header length, ASCII headers,
/// then audio bytes. Returns audio only for `Path:audio` frames.
pub fn parse_audio_frame(frame: &[u8]) -> Option<&[u8]> {
    if frame.len() < 2 {
        return None;
    }
    let header_len = u16::from_be_bytes([frame[0], frame[1]]) as usize;
    if frame.len() < 2 + header_len {
        return None;
    }
    let headers = std::str::from_utf8(&frame[2..2 + header_len]).ok()?;
    if headers.lines().any(|l| l.trim().eq_ignore_ascii_case("Path:audio")) {
        Some(&frame[2 + header_len..])
    } else {
        None
    }
}

#[derive(Deserialize)]
struct EdgeVoiceJson {
    #[serde(rename = "ShortName")]
    short_name: String,
    #[serde(rename = "Locale")]
    locale: Option<String>,
    #[serde(rename = "Gender")]
    gender: Option<String>,
    #[serde(rename = "FriendlyName")]
    friendly_name: Option<String>,
}

/// Curated first-class voices, used only when live discovery fails — and
/// then flagged `Curated` with the discovery error surfaced, never passed
/// off as freshly discovered.
fn curated_voices() -> Vec<VoiceInfo> {
    [
        ("en-US-AriaNeural", "Aria (美式女声)", "en-US", "Female"),
        ("en-US-GuyNeural", "Guy (美式男声)", "en-US", "Male"),
        ("en-GB-SoniaNeural", "Sonia (英式女声)", "en-GB", "Female"),
        ("en-GB-RyanNeural", "Ryan (英式男声)", "en-GB", "Male"),
        ("zh-CN-XiaoxiaoNeural", "晓晓 (中文女声)", "zh-CN", "Female"),
        ("zh-CN-YunxiNeural", "云希 (中文男声)", "zh-CN", "Male"),
    ]
    .iter()
    .map(|(id, name, locale, gender)| VoiceInfo {
        provider: ProviderId::Edge,
        voice_id: (*id).into(),
        display_name: (*name).into(),
        locale: Some(Lang::new(*locale)),
        gender: Some((*gender).into()),
        source: VoiceSource::Curated,
    })
    .collect()
}

pub struct EdgeProvider;

impl EdgeProvider {
    fn fetch_voices(&self) -> Result<Vec<VoiceInfo>> {
        let url = format!(
            "{VOICES_URL}?trustedclienttoken={TRUSTED_CLIENT_TOKEN}\
             &Sec-MS-GEC={}&Sec-MS-GEC-Version=1-{CHROMIUM_VERSION}",
            sec_ms_gec(now_unix_secs())
        );
        let resp = ureq::get(&url)
            .set("User-Agent", "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 Chrome/130.0.0.0 Safari/537.36 Edg/130.0.0.0")
            .timeout(std::time::Duration::from_secs(10))
            .call()
            .map_err(|e| CoreError::network(format!("edge voices list: {e}")))?;
        let list: Vec<EdgeVoiceJson> = resp
            .into_json()
            .map_err(|e| CoreError::network(format!("edge voices parse: {e}")))?;
        Ok(list
            .into_iter()
            .map(|v| VoiceInfo {
                provider: ProviderId::Edge,
                display_name: v.friendly_name.clone().unwrap_or_else(|| v.short_name.clone()),
                voice_id: v.short_name,
                locale: v.locale.map(Lang::new),
                gender: v.gender,
                source: VoiceSource::Discovered,
            })
            .collect())
    }
}

impl TtsProvider for EdgeProvider {
    fn id(&self) -> ProviderId {
        ProviderId::Edge
    }

    fn discover_voices(&self) -> VoiceDiscovery {
        match self.fetch_voices() {
            Ok(voices) if !voices.is_empty() => VoiceDiscovery {
                provider: ProviderId::Edge,
                voices,
                error: None,
            },
            Ok(_) => VoiceDiscovery {
                provider: ProviderId::Edge,
                voices: curated_voices(),
                error: Some("Edge 音色列表返回为空，已显示内置常用音色".into()),
            },
            Err(e) => VoiceDiscovery {
                provider: ProviderId::Edge,
                voices: curated_voices(),
                error: Some(format!("Edge 音色发现失败（{e}），已显示内置常用音色")),
            },
        }
    }

    fn synthesize(&self, req: &SpeakRequest) -> Result<AudioOutput> {
        let voice = req
            .voice_id
            .clone()
            .unwrap_or_else(|| default_voice_for(&req.lang).to_string());
        let (mut socket, _) = tungstenite::connect(ws_url())
            .map_err(|e| CoreError::network(format!("edge tts connect: {e}")))?;
        let ts = format!("{}Z", now_unix_secs());
        let config = format!(
            "X-Timestamp:{ts}\r\nContent-Type:application/json; charset=utf-8\r\nPath:speech.config\r\n\r\n\
             {{\"context\":{{\"synthesis\":{{\"audio\":{{\"metadataoptions\":{{\"sentenceBoundaryEnabled\":\"false\",\"wordBoundaryEnabled\":\"false\"}},\"outputFormat\":\"audio-24khz-48kbitrate-mono-mp3\"}}}}}}}}"
        );
        socket
            .send(tungstenite::Message::Text(config))
            .map_err(|e| CoreError::network(format!("edge tts config: {e}")))?;
        let ssml = format!(
            "X-RequestId:{}\r\nContent-Type:application/ssml+xml\r\nX-Timestamp:{ts}\r\nPath:ssml\r\n\r\n{}",
            uuid_v7().replace('-', ""),
            build_ssml(&req.prepared_text(), &voice, req.rate)
        );
        socket
            .send(tungstenite::Message::Text(ssml))
            .map_err(|e| CoreError::network(format!("edge tts ssml: {e}")))?;

        let mut audio = Vec::new();
        loop {
            match socket.read() {
                Ok(tungstenite::Message::Binary(frame)) => {
                    if let Some(bytes) = parse_audio_frame(&frame) {
                        audio.extend_from_slice(bytes);
                    }
                }
                Ok(tungstenite::Message::Text(text)) => {
                    if text.contains("Path:turn.end") {
                        break;
                    }
                }
                Ok(tungstenite::Message::Close(_)) => break,
                Ok(_) => {}
                Err(e) => {
                    return Err(CoreError::network(format!("edge tts read: {e}")));
                }
            }
        }
        let _ = socket.close(None);
        if audio.is_empty() {
            return Err(CoreError::engine_unavailable(
                "edge tts returned no audio (unofficial endpoint may have changed)",
            ));
        }
        Ok(AudioOutput::Bytes {
            mime: "audio/mpeg".into(),
            bytes: audio,
            voice_id: voice,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sec_ms_gec_is_stable_within_5min_window() {
        assert_eq!(sec_ms_gec(1_735_689_600), sec_ms_gec(1_735_689_600 + 60));
        assert_eq!(sec_ms_gec(1_735_689_600).len(), 64);
        assert_ne!(sec_ms_gec(1_735_689_600), sec_ms_gec(1_735_689_600 + 300));
    }

    #[test]
    fn ssml_escapes_and_rates() {
        let s = build_ssml("a<b & c", "en-GB-SoniaNeural", 1.25);
        assert!(s.contains("xml:lang='en-GB'"));
        assert!(s.contains("a&lt;b &amp; c"));
        assert!(s.contains("rate='+25%'"));
    }

    #[test]
    fn audio_frame_parsing() {
        let headers = b"Path:audio\r\nContent-Type:audio/mpeg\r\n";
        let mut frame = (headers.len() as u16).to_be_bytes().to_vec();
        frame.extend_from_slice(headers);
        frame.extend_from_slice(b"MP3DATA");
        assert_eq!(parse_audio_frame(&frame), Some(b"MP3DATA".as_slice()));
        let headers2 = b"Path:audio.metadata\r\n";
        let mut frame2 = (headers2.len() as u16).to_be_bytes().to_vec();
        frame2.extend_from_slice(headers2);
        frame2.extend_from_slice(b"{}");
        assert_eq!(parse_audio_frame(&frame2), None);
    }

    #[test]
    fn default_voices_cover_us_uk_zh() {
        assert_eq!(default_voice_for(&Lang::en_us()), "en-US-AriaNeural");
        assert_eq!(default_voice_for(&Lang::en_gb()), "en-GB-SoniaNeural");
        assert_eq!(default_voice_for(&Lang::zh_cn()), "zh-CN-XiaoxiaoNeural");
    }
}
