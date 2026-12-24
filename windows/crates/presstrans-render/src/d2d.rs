use std::ffi::OsStr;
use std::os::windows::ffi::OsStrExt;

use thiserror::Error;
use windows::core::PCWSTR;
use windows::Win32::Foundation::{COLORREF, HWND, POINT, RECT, SIZE};
use windows::Win32::Graphics::Direct2D::Common::{
    D2D1_ALPHA_MODE_PREMULTIPLIED, D2D1_COLOR_F, D2D1_PIXEL_FORMAT,
};
use windows::Win32::Graphics::Direct2D::{
    D2D1CreateFactory, ID2D1DCRenderTarget, ID2D1Factory1, D2D1_FACTORY_TYPE_SINGLE_THREADED,
    D2D1_RENDER_TARGET_PROPERTIES, D2D1_RENDER_TARGET_TYPE_DEFAULT,
};
use windows::Win32::Graphics::DirectWrite::{
    DWriteCreateFactory, IDWriteFactory, IDWriteTextFormat, IDWriteTextLayout,
    DWRITE_FACTORY_TYPE_SHARED, DWRITE_FONT_STRETCH_NORMAL, DWRITE_FONT_STYLE_NORMAL,
    DWRITE_FONT_WEIGHT, DWRITE_MEASURING_MODE, DWRITE_MEASURING_MODE_NATURAL, DWRITE_TEXT_METRICS,
};
use windows::Win32::Graphics::Dxgi::Common::DXGI_FORMAT_B8G8R8A8_UNORM;
use windows::Win32::Graphics::Gdi::{
    CreateCompatibleDC, CreateDIBSection, DeleteDC, DeleteObject, GetDC, ReleaseDC, SelectObject,
    AC_SRC_ALPHA, AC_SRC_OVER, BITMAPINFO, BITMAPINFOHEADER, BI_RGB, BLENDFUNCTION, DIB_RGB_COLORS,
    HDC,
};
use windows::Win32::UI::WindowsAndMessaging::{UpdateLayeredWindow, ULW_ALPHA};

#[derive(Debug, Error)]
pub enum RenderError {
    #[error("win32/d2d error: {0}")]
    Windows(#[from] windows::core::Error),
}

pub struct D2DResources {
    pub d2d_factory: ID2D1Factory1,
    pub dwrite_factory: IDWriteFactory,
}

impl D2DResources {
    pub fn new() -> Result<Self, RenderError> {
        unsafe {
            let d2d_factory: ID2D1Factory1 =
                D2D1CreateFactory(D2D1_FACTORY_TYPE_SINGLE_THREADED, None)?;
            let dwrite_factory: IDWriteFactory = DWriteCreateFactory(DWRITE_FACTORY_TYPE_SHARED)?;
            Ok(Self {
                d2d_factory,
                dwrite_factory,
            })
        }
    }

    pub fn create_text_format(
        &self,
        family: &str,
        size: f32,
        weight: DWRITE_FONT_WEIGHT,
    ) -> Result<IDWriteTextFormat, RenderError> {
        let mut wide_family: Vec<u16> = OsStr::new(family).encode_wide().collect();
        wide_family.push(0);
        let locale = [b'z' as u16, b'h' as u16, b'-' as u16, b'C' as u16, b'N' as u16, 0];
        unsafe {
            let fmt = self.dwrite_factory.CreateTextFormat(
                PCWSTR(wide_family.as_ptr()),
                None,
                weight,
                DWRITE_FONT_STYLE_NORMAL,
                DWRITE_FONT_STRETCH_NORMAL,
                size,
                PCWSTR(locale.as_ptr()),
            )?;
            Ok(fmt)
        }
    }

    pub fn create_text_layout(
        &self,
        text: &str,
        format: &IDWriteTextFormat,
        max_width: f32,
        max_height: f32,
    ) -> Result<IDWriteTextLayout, RenderError> {
        let wide: Vec<u16> = OsStr::new(text).encode_wide().collect();
        unsafe {
            let layout = self.dwrite_factory.CreateTextLayout(
                &wide,
                format,
                max_width.max(1.0),
                max_height.max(1.0),
            )?;
            Ok(layout)
        }
    }

    pub fn measure_text_height(
        &self,
        text: &str,
        max_width: f32,
        format: &IDWriteTextFormat,
    ) -> f64 {
        if text.is_empty() {
            return 0.0;
        }
        let Ok(layout) = self.create_text_layout(text, format, max_width, 4000.0) else {
            return 0.0;
        };
        let mut metrics = DWRITE_TEXT_METRICS::default();
        unsafe {
            if layout.GetMetrics(&mut metrics).is_ok() {
                (metrics.height as f64).ceil()
            } else {
                0.0
            }
        }
    }

    pub fn create_dc_render_target(&self) -> Result<ID2D1DCRenderTarget, RenderError> {
        self.create_dc_render_target_dpi(96.0)
    }

    pub fn create_dc_render_target_dpi(&self, dpi: f32) -> Result<ID2D1DCRenderTarget, RenderError> {
        let dpi = dpi.max(48.0);
        let props = D2D1_RENDER_TARGET_PROPERTIES {
            r#type: D2D1_RENDER_TARGET_TYPE_DEFAULT,
            pixelFormat: D2D1_PIXEL_FORMAT {
                format: DXGI_FORMAT_B8G8R8A8_UNORM,
                alphaMode: D2D1_ALPHA_MODE_PREMULTIPLIED,
            },
            dpiX: dpi,
            dpiY: dpi,
            ..Default::default()
        };
        unsafe { Ok(self.d2d_factory.CreateDCRenderTarget(&props)?) }
    }

    /// Renders with Direct2D into a 32-bit premultiplied BGRA DIB and commits atomically via `UpdateLayeredWindow`.
    #[allow(clippy::too_many_arguments)]
    pub fn update_layered_d2d<F>(
        &self,
        hwnd: HWND,
        x: i32,
        y: i32,
        width: i32,
        height: i32,
        alpha: u8,
        draw: F,
    ) -> Result<(), RenderError>
    where
        F: FnOnce(&ID2D1DCRenderTarget) -> Result<(), windows::core::Error>,
    {
        self.update_layered_d2d_dpi(hwnd, x, y, width, height, 96.0, alpha, draw)
    }

    /// Renders with Direct2D at an explicit DPI (96.0 = 100%) into a physical-pixel premultiplied BGRA DIB.
    #[allow(clippy::too_many_arguments)]
    pub fn update_layered_d2d_dpi<F>(
        &self,
        hwnd: HWND,
        x: i32,
        y: i32,
        width: i32,
        height: i32,
        dpi: f32,
        alpha: u8,
        draw: F,
    ) -> Result<(), RenderError>
    where
        F: FnOnce(&ID2D1DCRenderTarget) -> Result<(), windows::core::Error>,
    {
        if width < 1 || height < 1 {
            return Ok(());
        }
        unsafe {
            let screen_dc = GetDC(HWND::default());
            let mem_dc: HDC = CreateCompatibleDC(screen_dc);
            let bmi = BITMAPINFO {
                bmiHeader: BITMAPINFOHEADER {
                    biSize: std::mem::size_of::<BITMAPINFOHEADER>() as u32,
                    biWidth: width,
                    biHeight: -height,
                    biPlanes: 1,
                    biBitCount: 32,
                    biCompression: BI_RGB.0,
                    ..Default::default()
                },
                ..Default::default()
            };
            let mut bits: *mut core::ffi::c_void = std::ptr::null_mut();
            let hbmp = CreateDIBSection(mem_dc, &bmi, DIB_RGB_COLORS, &mut bits, None, 0)?;
            let old_obj = SelectObject(mem_dc, hbmp);

            let res = (|| -> Result<(), RenderError> {
                let target = self.create_dc_render_target_dpi(dpi)?;
                let rc = RECT {
                    left: 0,
                    top: 0,
                    right: width,
                    bottom: height,
                };
                target.BindDC(mem_dc, &rc)?;
                target.BeginDraw();
                target.Clear(Some(&D2D1_COLOR_F {
                    r: 0.0,
                    g: 0.0,
                    b: 0.0,
                    a: 0.0,
                }));
                let draw_res = draw(&target);
                let end_res = target.EndDraw(None, None);
                draw_res?;
                end_res?;

                let pt_dst = POINT { x, y };
                let pt_src = POINT { x: 0, y: 0 };
                let sz = SIZE {
                    cx: width,
                    cy: height,
                };
                let blend = BLENDFUNCTION {
                    BlendOp: AC_SRC_OVER as u8,
                    BlendFlags: 0,
                    SourceConstantAlpha: alpha,
                    AlphaFormat: AC_SRC_ALPHA as u8,
                };
                UpdateLayeredWindow(
                    hwnd,
                    screen_dc,
                    Some(&pt_dst),
                    Some(&sz),
                    mem_dc,
                    Some(&pt_src),
                    COLORREF(0),
                    Some(&blend),
                    ULW_ALPHA,
                )?;
                Ok(())
            })();

            SelectObject(mem_dc, old_obj);
            let _ = DeleteObject(hbmp);
            let _ = DeleteDC(mem_dc);
            ReleaseDC(HWND::default(), screen_dc);
            res
        }
    }

    /// Blits a premultiplied RGBA8 buffer directly to a layered window via `UpdateLayeredWindow`.
    pub fn update_layered_rgba(
        hwnd: HWND,
        x: i32,
        y: i32,
        width: i32,
        height: i32,
        rgba_premultiplied: &[u8],
        alpha: u8,
    ) -> Result<(), RenderError> {
        let expected = (width.max(0) as usize) * (height.max(0) as usize) * 4;
        if width < 1 || height < 1 || rgba_premultiplied.len() != expected {
            return Ok(());
        }
        unsafe {
            let screen_dc = GetDC(HWND::default());
            let mem_dc: HDC = CreateCompatibleDC(screen_dc);
            let bmi = BITMAPINFO {
                bmiHeader: BITMAPINFOHEADER {
                    biSize: std::mem::size_of::<BITMAPINFOHEADER>() as u32,
                    biWidth: width,
                    biHeight: -height,
                    biPlanes: 1,
                    biBitCount: 32,
                    biCompression: BI_RGB.0,
                    ..Default::default()
                },
                ..Default::default()
            };
            let mut bits: *mut core::ffi::c_void = std::ptr::null_mut();
            let hbmp = CreateDIBSection(mem_dc, &bmi, DIB_RGB_COLORS, &mut bits, None, 0)?;
            let old_obj = SelectObject(mem_dc, hbmp);

            if !bits.is_null() {
                let dst = std::slice::from_raw_parts_mut(bits as *mut u8, expected);
                for (src_px, dst_px) in rgba_premultiplied
                    .as_chunks::<4>()
                    .0
                    .iter()
                    .zip(dst.as_chunks_mut::<4>().0.iter_mut())
                {
                    dst_px[0] = src_px[2]; // B
                    dst_px[1] = src_px[1]; // G
                    dst_px[2] = src_px[0]; // R
                    dst_px[3] = src_px[3]; // A
                }
            }

            let pt_dst = POINT { x, y };
            let pt_src = POINT { x: 0, y: 0 };
            let sz = SIZE {
                cx: width,
                cy: height,
            };
            let blend = BLENDFUNCTION {
                BlendOp: AC_SRC_OVER as u8,
                BlendFlags: 0,
                SourceConstantAlpha: alpha,
                AlphaFormat: AC_SRC_ALPHA as u8,
            };
            let res = UpdateLayeredWindow(
                hwnd,
                screen_dc,
                Some(&pt_dst),
                Some(&sz),
                mem_dc,
                Some(&pt_src),
                COLORREF(0),
                Some(&blend),
                ULW_ALPHA,
            );

            SelectObject(mem_dc, old_obj);
            let _ = DeleteObject(hbmp);
            let _ = DeleteDC(mem_dc);
            ReleaseDC(HWND::default(), screen_dc);
            res?;
            Ok(())
        }
    }
}

pub fn d2d_color(r: f32, g: f32, b: f32, a: f32) -> D2D1_COLOR_F {
    D2D1_COLOR_F { r, g, b, a }
}

pub fn d2d_measuring_mode() -> DWRITE_MEASURING_MODE {
    DWRITE_MEASURING_MODE_NATURAL
}
