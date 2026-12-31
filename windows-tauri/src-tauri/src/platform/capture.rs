//! 截图（§3 ScreenCapture / §4 Windows.Graphics.Capture）。
//!
//! - `capture_full(monitor_index)`：整块显示器。`None` = 主显示器；
//!   索引按显示器左上角坐标排序（左→右、上→下），与
//!   `list_monitors` 返回顺序一致。
//! - `capture_region(rect)`：虚拟屏幕物理像素坐标的区域。区域必须
//!   完整落在单块显示器内，跨屏区域明确报错、不静默裁剪（§4 多
//!   显示器/DPI 坑：坐标一律物理像素，调用方负责 DPI 换算）。
//! - 区域选择遮罩 UI 不在本模块：遮罩属壳 UI 且受 P0 单会话/Esc/
//!   超时红线约束，须真机验收后接入；本模块只提供捕获原语。
//!
//! 帧格式 B8G8R8A8，alpha 统一置 255（捕获帧 alpha 可能为 0）。
//! PNG 编码为跨平台纯函数，可在非 Windows 上单测。

use super::{PlatformError, PlatformResult, RawImage, Rect};
use serde::Serialize;

#[derive(Debug, Clone, Serialize)]
pub struct MonitorInfo {
    pub index: usize,
    pub bounds: Rect,
    pub primary: bool,
}

#[cfg(windows)]
pub fn list_monitors() -> PlatformResult<Vec<MonitorInfo>> {
    imp::list_monitors()
}
#[cfg(not(windows))]
pub fn list_monitors() -> PlatformResult<Vec<MonitorInfo>> {
    Err(PlatformError::unsupported("Graphics Capture 截图"))
}

#[cfg(windows)]
pub fn capture_full(monitor_index: Option<usize>) -> PlatformResult<RawImage> {
    imp::capture_full(monitor_index)
}
#[cfg(not(windows))]
pub fn capture_full(_monitor_index: Option<usize>) -> PlatformResult<RawImage> {
    Err(PlatformError::unsupported("Graphics Capture 截图"))
}

#[cfg(windows)]
pub fn capture_region(region: Rect) -> PlatformResult<RawImage> {
    region.validate()?;
    imp::capture_region(region)
}
#[cfg(not(windows))]
pub fn capture_region(region: Rect) -> PlatformResult<RawImage> {
    region.validate()?;
    Err(PlatformError::unsupported("Graphics Capture 截图"))
}

/// BGRA → RGBA（PNG 编码前置），alpha 置 255。
pub fn bgra_to_rgba(img: &RawImage) -> PlatformResult<Vec<u8>> {
    img.validate()?;
    let mut out = Vec::with_capacity(img.bgra.len());
    for px in img.bgra.chunks_exact(4) {
        out.extend_from_slice(&[px[2], px[1], px[0], 255]);
    }
    Ok(out)
}

/// 编码为 PNG 字节（跨平台）。
pub fn encode_png(img: &RawImage) -> PlatformResult<Vec<u8>> {
    let rgba = bgra_to_rgba(img)?;
    let mut buf = Vec::new();
    {
        let mut encoder = png::Encoder::new(&mut buf, img.width, img.height);
        encoder.set_color(png::ColorType::Rgba);
        encoder.set_depth(png::BitDepth::Eight);
        let mut writer = encoder
            .write_header()
            .map_err(|e| PlatformError::internal(format!("PNG 编码失败：{e}")))?;
        writer
            .write_image_data(&rgba)
            .map_err(|e| PlatformError::internal(format!("PNG 编码失败：{e}")))?;
    }
    Ok(buf)
}

/// 从整图裁剪子区域（偏移相对整图左上角），纯函数可单测。
pub fn crop(
    img: &RawImage,
    offset_x: u32,
    offset_y: u32,
    width: u32,
    height: u32,
) -> PlatformResult<RawImage> {
    img.validate()?;
    if width == 0
        || height == 0
        || offset_x.checked_add(width).map_or(true, |r| r > img.width)
        || offset_y
            .checked_add(height)
            .map_or(true, |b| b > img.height)
    {
        return Err(PlatformError::invalid(format!(
            "裁剪区域 ({offset_x},{offset_y}) {width}x{height} 超出图像 {}x{}",
            img.width, img.height
        )));
    }
    let stride = img.width as usize * 4;
    let row_bytes = width as usize * 4;
    let mut bgra = Vec::with_capacity(row_bytes * height as usize);
    for row in 0..height as usize {
        let start = (offset_y as usize + row) * stride + offset_x as usize * 4;
        bgra.extend_from_slice(&img.bgra[start..start + row_bytes]);
    }
    Ok(RawImage {
        width,
        height,
        bgra,
    })
}

/// 超过 `max_dimension` 时等比最近邻缩小（OCR 引擎有最大边长限制，
/// 如 Windows.Media.Ocr 的 MaxImageDimension），未超限原样返回。
pub fn downscale_to_fit(img: &RawImage, max_dimension: u32) -> PlatformResult<RawImage> {
    img.validate()?;
    if max_dimension == 0 {
        return Err(PlatformError::invalid("max_dimension 不能为 0"));
    }
    let longest = img.width.max(img.height);
    if longest <= max_dimension {
        return Ok(img.clone());
    }
    let scale = max_dimension as f64 / longest as f64;
    let width = ((img.width as f64 * scale).floor() as u32).max(1);
    let height = ((img.height as f64 * scale).floor() as u32).max(1);
    let mut bgra = Vec::with_capacity(width as usize * height as usize * 4);
    for y in 0..height {
        let src_y = (y as u64 * img.height as u64 / height as u64) as usize;
        for x in 0..width {
            let src_x = (x as u64 * img.width as u64 / width as u64) as usize;
            let i = (src_y * img.width as usize + src_x) * 4;
            bgra.extend_from_slice(&img.bgra[i..i + 4]);
        }
    }
    Ok(RawImage {
        width,
        height,
        bgra,
    })
}

#[cfg(windows)]
mod imp {
    use super::super::win::{map_err, RoGuard};
    use super::super::{PlatformError, PlatformResult, RawImage, Rect};
    use super::{crop, MonitorInfo};
    use std::time::{Duration, Instant};
    use windows::core::{factory, Interface};
    use windows::Graphics::Capture::{Direct3D11CaptureFramePool, GraphicsCaptureItem};
    use windows::Graphics::DirectX::Direct3D11::IDirect3DDevice;
    use windows::Graphics::DirectX::DirectXPixelFormat;
    use windows::Win32::Foundation::{BOOL, HMODULE, LPARAM, POINT, RECT};
    use windows::Win32::Graphics::Direct3D::D3D_DRIVER_TYPE_HARDWARE;
    use windows::Win32::Graphics::Direct3D11::{
        D3D11CreateDevice, ID3D11Device, ID3D11DeviceContext, ID3D11Texture2D,
        D3D11_CPU_ACCESS_READ, D3D11_CREATE_DEVICE_BGRA_SUPPORT, D3D11_MAPPED_SUBRESOURCE,
        D3D11_MAP_READ, D3D11_SDK_VERSION, D3D11_TEXTURE2D_DESC, D3D11_USAGE_STAGING,
    };
    use windows::Win32::Graphics::Dxgi::IDXGIDevice;
    use windows::Win32::Graphics::Gdi::{
        EnumDisplayMonitors, GetMonitorInfoW, MonitorFromPoint, HDC, HMONITOR, MONITORINFO,
        MONITOR_DEFAULTTONEAREST,
    };
    use windows::Win32::System::WinRT::Direct3D11::{
        CreateDirect3D11DeviceFromDXGIDevice, IDirect3DDxgiInterfaceAccess,
    };
    use windows::Win32::System::WinRT::Graphics::Capture::IGraphicsCaptureItemInterop;

    struct Monitor {
        handle: HMONITOR,
        bounds: Rect,
        primary: bool,
    }

    unsafe extern "system" fn enum_proc(
        monitor: HMONITOR,
        _hdc: HDC,
        _rect: *mut RECT,
        data: LPARAM,
    ) -> BOOL {
        let list = &mut *(data.0 as *mut Vec<Monitor>);
        let mut info = MONITORINFO {
            cbSize: std::mem::size_of::<MONITORINFO>() as u32,
            ..Default::default()
        };
        if GetMonitorInfoW(monitor, &mut info).as_bool() {
            let r = info.rcMonitor;
            list.push(Monitor {
                handle: monitor,
                bounds: Rect {
                    x: r.left,
                    y: r.top,
                    width: r.right - r.left,
                    height: r.bottom - r.top,
                },
                // MONITORINFOF_PRIMARY = 1
                primary: info.dwFlags & 1 != 0,
            });
        }
        BOOL(1)
    }

    fn monitors() -> PlatformResult<Vec<Monitor>> {
        let mut list: Vec<Monitor> = Vec::new();
        let ok = unsafe {
            EnumDisplayMonitors(
                None,
                None,
                Some(enum_proc),
                LPARAM(&mut list as *mut Vec<Monitor> as isize),
            )
        };
        if !ok.as_bool() || list.is_empty() {
            return Err(PlatformError::unavailable("未枚举到显示器"));
        }
        list.sort_by_key(|m| (m.bounds.x, m.bounds.y));
        Ok(list)
    }

    pub fn list_monitors() -> PlatformResult<Vec<MonitorInfo>> {
        Ok(monitors()?
            .iter()
            .enumerate()
            .map(|(index, m)| MonitorInfo {
                index,
                bounds: m.bounds,
                primary: m.primary,
            })
            .collect())
    }

    pub fn capture_full(monitor_index: Option<usize>) -> PlatformResult<RawImage> {
        let list = monitors()?;
        let monitor = match monitor_index {
            Some(i) => list.get(i).ok_or_else(|| {
                PlatformError::invalid(format!("显示器索引 {i} 不存在（共 {} 块）", list.len()))
            })?,
            None => list.iter().find(|m| m.primary).unwrap_or(&list[0]),
        };
        capture_monitor(monitor.handle)
    }

    pub fn capture_region(region: Rect) -> PlatformResult<RawImage> {
        let handle = unsafe {
            MonitorFromPoint(
                POINT {
                    x: region.x,
                    y: region.y,
                },
                MONITOR_DEFAULTTONEAREST,
            )
        };
        let list = monitors()?;
        let monitor = list
            .iter()
            .find(|m| m.handle == handle)
            .ok_or_else(|| PlatformError::unavailable("区域所在显示器未找到"))?;
        let b = monitor.bounds;
        let inside = region.x >= b.x
            && region.y >= b.y
            && region.x + region.width <= b.x + b.width
            && region.y + region.height <= b.y + b.height;
        if !inside {
            return Err(PlatformError::invalid(format!(
                "区域 ({},{}) {}x{} 跨显示器或超出屏幕，不做静默裁剪",
                region.x, region.y, region.width, region.height
            )));
        }
        let full = capture_monitor(monitor.handle)?;
        crop(
            &full,
            (region.x - b.x) as u32,
            (region.y - b.y) as u32,
            region.width as u32,
            region.height as u32,
        )
    }

    fn capture_monitor(handle: HMONITOR) -> PlatformResult<RawImage> {
        let _ro = RoGuard::new()?;

        let interop = factory::<GraphicsCaptureItem, IGraphicsCaptureItemInterop>()
            .map_err(map_err("GraphicsCaptureItem interop"))?;
        let item: GraphicsCaptureItem =
            unsafe { interop.CreateForMonitor(handle) }.map_err(map_err("CreateForMonitor"))?;

        let (device, context) = create_d3d11_device()?;
        let dxgi: IDXGIDevice = device.cast().map_err(map_err("IDXGIDevice"))?;
        let inspectable = unsafe { CreateDirect3D11DeviceFromDXGIDevice(&dxgi) }
            .map_err(map_err("CreateDirect3D11DeviceFromDXGIDevice"))?;
        let direct3d: IDirect3DDevice = inspectable.cast().map_err(map_err("IDirect3DDevice"))?;

        let size = item.Size().map_err(map_err("GraphicsCaptureItem.Size"))?;
        let pool = Direct3D11CaptureFramePool::CreateFreeThreaded(
            &direct3d,
            DirectXPixelFormat::B8G8R8A8UIntNormalized,
            2,
            size,
        )
        .map_err(map_err("CreateFreeThreaded"))?;
        let session = pool
            .CreateCaptureSession(&item)
            .map_err(map_err("CreateCaptureSession"))?;
        // 光标/边框开关在旧版 Windows 上可能不支持；失败不影响捕获
        // 本身，但如实忽略而非冒充已关闭（截图可能带光标/黄框）。
        let _ = session.SetIsCursorCaptureEnabled(false);
        let _ = session.SetIsBorderRequired(false);
        session.StartCapture().map_err(map_err("StartCapture"))?;

        // 等首帧，超时明确报错（P0：不无限等待）。
        let deadline = Instant::now() + Duration::from_secs(3);
        let frame = loop {
            match pool.TryGetNextFrame() {
                Ok(frame) => break frame,
                Err(_) if Instant::now() < deadline => {
                    std::thread::sleep(Duration::from_millis(16));
                }
                Err(e) => {
                    let _ = session.Close();
                    let _ = pool.Close();
                    return Err(PlatformError::unavailable(format!(
                        "Graphics Capture 3 秒内无帧：{e}"
                    )));
                }
            }
        };

        let result = read_frame(&device, &context, &frame);
        let _ = frame.Close();
        let _ = session.Close();
        let _ = pool.Close();
        result
    }

    fn create_d3d11_device() -> PlatformResult<(ID3D11Device, ID3D11DeviceContext)> {
        let mut device: Option<ID3D11Device> = None;
        let mut context: Option<ID3D11DeviceContext> = None;
        unsafe {
            D3D11CreateDevice(
                None,
                D3D_DRIVER_TYPE_HARDWARE,
                HMODULE::default(),
                D3D11_CREATE_DEVICE_BGRA_SUPPORT,
                None,
                D3D11_SDK_VERSION,
                Some(&mut device),
                None,
                Some(&mut context),
            )
        }
        .map_err(map_err("D3D11CreateDevice"))?;
        match (device, context) {
            (Some(d), Some(c)) => Ok((d, c)),
            _ => Err(PlatformError::unavailable("D3D11 设备创建无返回")),
        }
    }

    fn read_frame(
        device: &ID3D11Device,
        context: &ID3D11DeviceContext,
        frame: &windows::Graphics::Capture::Direct3D11CaptureFrame,
    ) -> PlatformResult<RawImage> {
        let surface = frame.Surface().map_err(map_err("CaptureFrame.Surface"))?;
        let access: IDirect3DDxgiInterfaceAccess = surface
            .cast()
            .map_err(map_err("IDirect3DDxgiInterfaceAccess"))?;
        let texture: ID3D11Texture2D =
            unsafe { access.GetInterface() }.map_err(map_err("GetInterface<ID3D11Texture2D>"))?;

        let mut desc = D3D11_TEXTURE2D_DESC::default();
        unsafe { texture.GetDesc(&mut desc) };
        let (width, height) = (desc.Width, desc.Height);

        let staging_desc = D3D11_TEXTURE2D_DESC {
            Usage: D3D11_USAGE_STAGING,
            BindFlags: 0,
            CPUAccessFlags: D3D11_CPU_ACCESS_READ.0 as u32,
            MiscFlags: 0,
            ..desc
        };
        let mut staging: Option<ID3D11Texture2D> = None;
        unsafe { device.CreateTexture2D(&staging_desc, None, Some(&mut staging)) }
            .map_err(map_err("CreateTexture2D(staging)"))?;
        let staging = staging.ok_or_else(|| PlatformError::unavailable("staging 纹理无返回"))?;

        unsafe { context.CopyResource(&staging, &texture) };

        let mut mapped = D3D11_MAPPED_SUBRESOURCE::default();
        unsafe { context.Map(&staging, 0, D3D11_MAP_READ, 0, Some(&mut mapped)) }
            .map_err(map_err("Map(staging)"))?;

        let row_bytes = width as usize * 4;
        let mut bgra = Vec::with_capacity(row_bytes * height as usize);
        for row in 0..height as usize {
            let src = unsafe {
                std::slice::from_raw_parts(
                    (mapped.pData as *const u8).add(row * mapped.RowPitch as usize),
                    row_bytes,
                )
            };
            bgra.extend_from_slice(src);
        }
        unsafe { context.Unmap(&staging, 0) };

        // 捕获帧 alpha 可能为 0，统一置不透明。
        for px in bgra.chunks_exact_mut(4) {
            px[3] = 255;
        }
        let img = RawImage {
            width,
            height,
            bgra,
        };
        img.validate()?;
        Ok(img)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn img2x2() -> RawImage {
        // BGRA: 红、绿 / 蓝、白
        RawImage {
            width: 2,
            height: 2,
            bgra: vec![
                0, 0, 255, 0, 0, 255, 0, 0, //
                255, 0, 0, 0, 255, 255, 255, 0,
            ],
        }
    }

    #[test]
    fn bgra_to_rgba_swaps_and_opaque() {
        let rgba = bgra_to_rgba(&img2x2()).unwrap();
        assert_eq!(&rgba[0..4], &[255, 0, 0, 255]);
        assert_eq!(&rgba[8..12], &[0, 0, 255, 255]);
    }

    #[test]
    fn encode_png_has_signature() {
        let png = encode_png(&img2x2()).unwrap();
        assert_eq!(&png[0..8], b"\x89PNG\r\n\x1a\n");
    }

    #[test]
    fn crop_extracts_subrect() {
        let out = crop(&img2x2(), 1, 1, 1, 1).unwrap();
        assert_eq!(out.bgra, vec![255, 255, 255, 0]);
        assert!(crop(&img2x2(), 1, 1, 2, 1).is_err());
    }

    #[test]
    fn downscale_only_when_needed() {
        let same = downscale_to_fit(&img2x2(), 2600).unwrap();
        assert_eq!((same.width, same.height), (2, 2));
        let small = downscale_to_fit(&img2x2(), 1).unwrap();
        assert_eq!((small.width, small.height), (1, 1));
    }
}
