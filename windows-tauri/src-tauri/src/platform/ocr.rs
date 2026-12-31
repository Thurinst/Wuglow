//! 本地 OCR（§3 OcrEngine / §4 Windows.Media.Ocr）。
//!
//! 原生 WinRT 调用，替代骨架期的 PowerShell 子进程方案。语言包依赖
//! 系统已装 OCR 语言：缺失时明确报错并引导安装，不云端兜底传图
//! （§4/§7.5 整页截图不传云端）。
//!
//! `language` 为 BCP-47 tag（如 `zh-Hans`、`en-US`），`None` 用用户
//! 配置语言自动创建。实际识别语言在结果中明示。

use super::{OcrOutcome, PlatformResult, RawImage};

#[cfg(windows)]
pub fn recognize_png(png_bytes: &[u8], language: Option<&str>) -> PlatformResult<OcrOutcome> {
    imp::recognize_png(png_bytes, language)
}
#[cfg(not(windows))]
pub fn recognize_png(_png_bytes: &[u8], _language: Option<&str>) -> PlatformResult<OcrOutcome> {
    Err(super::PlatformError::unsupported("Windows.Media.Ocr"))
}

/// 直接识别捕获帧 BGRA（截图→OCR 不绕 PNG 编解码）。
/// 超过引擎 MaxImageDimension 时先等比缩小再识别。
#[cfg(windows)]
pub fn recognize_bgra(img: &RawImage, language: Option<&str>) -> PlatformResult<OcrOutcome> {
    imp::recognize_bgra(img, language)
}
#[cfg(not(windows))]
pub fn recognize_bgra(_img: &RawImage, _language: Option<&str>) -> PlatformResult<OcrOutcome> {
    Err(super::PlatformError::unsupported("Windows.Media.Ocr"))
}

/// 系统已装 OCR 语言 tag 列表，供设置页选择与缺失引导。
#[cfg(windows)]
pub fn available_languages() -> PlatformResult<Vec<String>> {
    imp::available_languages()
}
#[cfg(not(windows))]
pub fn available_languages() -> PlatformResult<Vec<String>> {
    Err(super::PlatformError::unsupported("Windows.Media.Ocr"))
}

#[cfg(windows)]
mod imp {
    use super::super::capture::downscale_to_fit;
    use super::super::win::{map_err, RoGuard};
    use super::super::{OcrOutcome, PlatformError, PlatformResult, RawImage};
    use windows::core::HSTRING;
    use windows::Globalization::Language;
    use windows::Graphics::Imaging::{BitmapDecoder, BitmapPixelFormat, SoftwareBitmap};
    use windows::Media::Ocr::OcrEngine;
    use windows::Security::Cryptography::CryptographicBuffer;
    use windows::Storage::Streams::{DataWriter, InMemoryRandomAccessStream};

    fn create_engine(language: Option<&str>) -> PlatformResult<OcrEngine> {
        let engine = match language {
            Some(tag) if !tag.trim().is_empty() => {
                let lang = Language::CreateLanguage(&HSTRING::from(tag.trim()))
                    .map_err(map_err("Language.CreateLanguage"))?;
                OcrEngine::TryCreateFromLanguage(&lang)
            }
            _ => OcrEngine::TryCreateFromUserProfileLanguages(),
        }
        .map_err(map_err("OcrEngine.TryCreate"))?;
        // TryCreate* 在语言包缺失时返回 null（windows crate 以 Err 呈现
        // 或空对象），统一转成可感知错误并给出安装引导，不云端兜底。
        Ok(engine)
    }

    fn engine_or_guide(language: Option<&str>) -> PlatformResult<OcrEngine> {
        create_engine(language).map_err(|e| {
            PlatformError::unavailable(format!(
                "Windows OCR 引擎不可用（{}）：请在系统设置→时间和语言→语言和区域中安装对应语言包（含文本识别）后重试",
                e.message
            ))
        })
    }

    fn recognize_bitmap(
        bitmap: &SoftwareBitmap,
        language: Option<&str>,
    ) -> PlatformResult<OcrOutcome> {
        let engine = engine_or_guide(language)?;
        let bitmap = if bitmap
            .BitmapPixelFormat()
            .map_err(map_err("BitmapPixelFormat"))?
            != BitmapPixelFormat::Bgra8
        {
            SoftwareBitmap::Convert(bitmap, BitmapPixelFormat::Bgra8)
                .map_err(map_err("SoftwareBitmap.Convert(Bgra8)"))?
        } else {
            bitmap.clone()
        };
        let result = engine
            .RecognizeAsync(&bitmap)
            .map_err(map_err("OcrEngine.RecognizeAsync"))?
            .get()
            .map_err(map_err("OcrEngine.RecognizeAsync 等待"))?;
        let text = result
            .Text()
            .map_err(map_err("OcrResult.Text"))?
            .to_string();
        let mut lines = Vec::new();
        if let Ok(ocr_lines) = result.Lines() {
            for line in ocr_lines {
                if let Ok(t) = line.Text() {
                    lines.push(t.to_string());
                }
            }
        }
        let language = engine
            .RecognizerLanguage()
            .and_then(|l| l.LanguageTag())
            .map(|t| t.to_string())
            .ok();
        if text.trim().is_empty() {
            return Err(PlatformError::unavailable("OCR 未识别到文字"));
        }
        Ok(OcrOutcome {
            text,
            lines,
            language,
        })
    }

    pub fn recognize_png(png_bytes: &[u8], language: Option<&str>) -> PlatformResult<OcrOutcome> {
        if png_bytes.is_empty() {
            return Err(PlatformError::invalid("图片数据为空"));
        }
        let _ro = RoGuard::new()?;
        let stream =
            InMemoryRandomAccessStream::new().map_err(map_err("InMemoryRandomAccessStream"))?;
        let output = stream
            .GetOutputStreamAt(0)
            .map_err(map_err("GetOutputStreamAt"))?;
        let writer = DataWriter::CreateDataWriter(&output).map_err(map_err("DataWriter"))?;
        writer
            .WriteBytes(png_bytes)
            .map_err(map_err("DataWriter.WriteBytes"))?;
        writer
            .StoreAsync()
            .map_err(map_err("DataWriter.StoreAsync"))?
            .get()
            .map_err(map_err("DataWriter.StoreAsync 等待"))?;
        writer
            .FlushAsync()
            .map_err(map_err("DataWriter.FlushAsync"))?
            .get()
            .map_err(map_err("DataWriter.FlushAsync 等待"))?;
        let _ = writer.DetachStream();
        stream.Seek(0).map_err(map_err("Stream.Seek"))?;

        let decoder = BitmapDecoder::CreateAsync(&stream)
            .map_err(map_err("BitmapDecoder.CreateAsync"))?
            .get()
            .map_err(map_err("BitmapDecoder.CreateAsync 等待"))?;
        let bitmap = decoder
            .GetSoftwareBitmapAsync()
            .map_err(map_err("GetSoftwareBitmapAsync"))?
            .get()
            .map_err(map_err("GetSoftwareBitmapAsync 等待"))?;

        let max_dim = OcrEngine::MaxImageDimension().unwrap_or(2600);
        let (w, h) = (
            bitmap.PixelWidth().unwrap_or(0),
            bitmap.PixelHeight().unwrap_or(0),
        );
        if w > max_dim as i32 || h > max_dim as i32 {
            return Err(PlatformError::invalid(format!(
                "图片 {w}x{h} 超过 Windows OCR 最大边长 {max_dim}，请裁剪或缩小后重试"
            )));
        }
        recognize_bitmap(&bitmap, language)
    }

    pub fn recognize_bgra(img: &RawImage, language: Option<&str>) -> PlatformResult<OcrOutcome> {
        img.validate()?;
        let _ro = RoGuard::new()?;
        let max_dim = OcrEngine::MaxImageDimension().unwrap_or(2600);
        let img = downscale_to_fit(img, max_dim)?;
        let buffer = CryptographicBuffer::CreateFromByteArray(&img.bgra)
            .map_err(map_err("CryptographicBuffer.CreateFromByteArray"))?;
        let bitmap = SoftwareBitmap::CreateCopyFromBuffer(
            &buffer,
            BitmapPixelFormat::Bgra8,
            img.width as i32,
            img.height as i32,
        )
        .map_err(map_err("SoftwareBitmap.CreateCopyFromBuffer"))?;
        recognize_bitmap(&bitmap, language)
    }

    pub fn available_languages() -> PlatformResult<Vec<String>> {
        let _ro = RoGuard::new()?;
        let langs = OcrEngine::AvailableRecognizerLanguages()
            .map_err(map_err("AvailableRecognizerLanguages"))?;
        let mut out = Vec::new();
        for lang in langs {
            if let Ok(tag) = lang.LanguageTag() {
                out.push(tag.to_string());
            }
        }
        Ok(out)
    }
}
