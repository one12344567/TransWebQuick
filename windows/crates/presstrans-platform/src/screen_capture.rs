use presstrans_core::{Rect, RgbaImage};
use windows::Win32::Foundation::HWND;
use windows::Win32::Graphics::Gdi::{
    BitBlt, CreateCompatibleDC, CreateDIBSection, DeleteDC, DeleteObject, GetDC, ReleaseDC,
    SelectObject, BITMAPINFO, BITMAPINFOHEADER, BI_RGB, CAPTUREBLT, DIB_RGB_COLORS, SRCCOPY,
};

/// Captures an exact virtual-desktop physical-pixel rectangle via GDI `BitBlt`.
/// Works across multi-monitor setups including negative coordinates.
pub fn capture_rect(rect: Rect) -> Option<RgbaImage> {
    let x = rect.min_x().floor() as i32;
    let y = rect.min_y().floor() as i32;
    let w = (rect.max_x().ceil() as i32 - x).max(0);
    let h = (rect.max_y().ceil() as i32 - y).max(0);
    if w < 1 || h < 1 || w > 16_384 || h > 16_384 {
        return None;
    }

    unsafe {
        let screen_dc = GetDC(HWND::default());
        if screen_dc.is_invalid() {
            return None;
        }
        let mem_dc = CreateCompatibleDC(screen_dc);
        if mem_dc.is_invalid() {
            ReleaseDC(HWND::default(), screen_dc);
            return None;
        }

        let bmi = BITMAPINFO {
            bmiHeader: BITMAPINFOHEADER {
                biSize: std::mem::size_of::<BITMAPINFOHEADER>() as u32,
                biWidth: w,
                biHeight: -h, // top-down DIB
                biPlanes: 1,
                biBitCount: 32,
                biCompression: BI_RGB.0,
                ..Default::default()
            },
            ..Default::default()
        };

        let mut bits: *mut core::ffi::c_void = std::ptr::null_mut();
        let Ok(hbmp) = CreateDIBSection(mem_dc, &bmi, DIB_RGB_COLORS, &mut bits, None, 0) else {
            let _ = DeleteDC(mem_dc);
            ReleaseDC(HWND::default(), screen_dc);
            return None;
        };
        if bits.is_null() {
            let _ = DeleteObject(hbmp);
            let _ = DeleteDC(mem_dc);
            ReleaseDC(HWND::default(), screen_dc);
            return None;
        }

        let old_obj = SelectObject(mem_dc, hbmp);
        let blt_ok = BitBlt(mem_dc, 0, 0, w, h, screen_dc, x, y, SRCCOPY | CAPTUREBLT).is_ok();
        let mut rgba = Vec::new();
        if blt_ok {
            let pixel_count = (w as usize) * (h as usize);
            let bgra = std::slice::from_raw_parts(bits as *const u8, pixel_count * 4);
            rgba = vec![0u8; pixel_count * 4];
            for idx in 0..pixel_count {
                let p = idx * 4;
                rgba[p] = bgra[p + 2];
                rgba[p + 1] = bgra[p + 1];
                rgba[p + 2] = bgra[p];
                rgba[p + 3] = 255;
            }
        }

        SelectObject(mem_dc, old_obj);
        let _ = DeleteObject(hbmp);
        let _ = DeleteDC(mem_dc);
        ReleaseDC(HWND::default(), screen_dc);

        if blt_ok {
            RgbaImage::from_raw(w as u32, h as u32, rgba)
        } else {
            None
        }
    }
}
