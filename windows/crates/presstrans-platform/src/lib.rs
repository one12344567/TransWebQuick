//! Windows platform abstraction layer (Win32, COM UIA, WinRT OCR, DPI, Hotkeys, Hooks, Tray).

pub mod clipboard;
pub mod credentials;
pub mod dpi;
pub mod hooks;
pub mod hotkey;
pub mod ocr_paddle;
pub mod ocr_region;
pub mod ocr_winrt;
pub mod preferences;
pub mod screen_capture;
pub mod tray;
pub mod uia_capture;

pub use credentials::{CredentialError, Credentials};
pub use dpi::{
    current_process_id, cursor_position, enable_per_monitor_v2_dpi, enumerate_monitors,
    foreground_app, monitor_for_point, monitor_for_rect, reduce_motion_enabled, system_dark_mode,
    ForegroundApp, MonitorInfo,
};
pub use hooks::{
    set_trigger_mode, start_dismissal_hooks, start_trigger_hook, stop_dismissal_hooks,
    stop_trigger_hook, WM_APP_DISMISS_POPUP, WM_APP_TRIGGER_LOOKUP,
};
pub use hotkey::{
    register_default_hotkeys, unregister_all, HotkeyStatus, HOTKEY_POINTER, HOTKEY_REGION,
    HOTKEY_SELECTION,
};
pub use ocr_paddle::{resolve_ocr_model_dir, PaddleRegionOcr};
pub use ocr_region::{
    apply_sampled_colors, crop_rgba, encode_jpeg_data_url, infer_theme, recognize_region,
    recognize_region_with_backend, RegionOcrBackend, WinRtRegionOcr,
};
pub use ocr_winrt::recognize_word_at_point;
pub use preferences::{
    AppPreferences, PopupFont, PopupInk, PopupStyle, RegionTranslationRoute, ServiceProvider,
    SettingsStyle, TriggerMode,
};
pub use screen_capture::capture_rect;
pub use tray::{
    TrayIcon, TrayMenuItem, CMD_HIDE_TRAY, CMD_LOOKUP_SELECTION, CMD_MANUAL_LOOKUP,
    CMD_PREVIEW_POPUP, CMD_QUIT, CMD_REGION_DEMO, CMD_REGION_TRANSLATE, CMD_SETTINGS, WM_APP_TRAY,
};
pub use uia_capture::{CaptureFailure, CaptureResult, UiaCaptureService};

#[cfg(test)]
mod tests {
    use super::*;
    use presstrans_core::Rect;

    #[test]
    fn preferences_round_trip_and_clamping() {
        let dir = std::env::temp_dir().join(format!("presstrans-plat-{}", std::process::id()));
        let path = dir.join("settings.json");

        let prefs = AppPreferences {
            online_enabled: true,
            popup_font_size: 30.0,
            popup_opacity: 0.2,
            provider: ServiceProvider::OpenAI,
            base_url: ServiceProvider::OpenAI.base_url().to_string(),
            ..Default::default()
        };
        prefs.save_to(&path).unwrap();

        let loaded = AppPreferences::load_from(&path);
        assert!(loaded.online_enabled);
        assert_eq!(loaded.popup_font_size, 24.0);
        assert_eq!(loaded.popup_opacity, 0.80);
        assert_eq!(loaded.provider, ServiceProvider::OpenAI);

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn credentials_endpoint_binding_and_atomic_save() {
        let dir = std::env::temp_dir().join(format!("presstrans-cred-{}", std::process::id()));
        let path = dir.join("provider.json");

        Credentials::save_to(&path, "sk-test-123456", "https://api.deepseek.com").unwrap();
        assert_eq!(
            Credentials::load_from(&path, "https://api.deepseek.com/").as_deref(),
            Some("sk-test-123456")
        );
        // Changing endpoint rejects the old key (1:1 security parity with macOS).
        assert!(Credentials::load_from(&path, "https://api.openai.com/v1").is_none());
        assert!(Credentials::save_to(&path, "bad\nkey", "https://api.deepseek.com").is_err());

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn dpi_and_screen_capture_sanity() {
        let monitors = enumerate_monitors();
        assert!(!monitors.is_empty());
        assert!(monitors[0].scale > 0.0);
        // Capture a tiny 16x16 crop from primary monitor origin.
        let img = capture_rect(Rect::new(monitors[0].bounds.x, monitors[0].bounds.y, 16.0, 16.0));
        if let Some(img) = img {
            assert_eq!(img.width, 16);
            assert_eq!(img.height, 16);
        }
    }

    #[test]
    fn region_crop_and_jpeg_data_url_and_ocr_pipeline() {
        struct MockBackend;
        impl RegionOcrBackend for MockBackend {
            fn extract_lines(
                &self,
                _image: &presstrans_core::RgbaImage,
                _canvas_size: presstrans_core::Size,
            ) -> Vec<presstrans_core::RawLine> {
                vec![presstrans_core::RawLine::new(
                    presstrans_core::NormalizedBox::new(50, 60, 400, 90),
                    "Quick Start",
                )]
            }
        }

        let img = presstrans_core::RgbaImage::new(64, 48, [245, 245, 245, 255]);
        let cropped = crop_rgba(&img, 10, 8, 24, 16).unwrap();
        assert_eq!((cropped.width, cropped.height), (24, 16));

        let url = encode_jpeg_data_url(&img, 1536, 85).unwrap();
        assert!(url.starts_with("data:image/jpeg;base64,"));

        let doc = recognize_region_with_backend(
            &MockBackend,
            &img,
            presstrans_core::Size::new(320.0, 240.0),
        );
        assert_eq!(doc.blocks.len(), 1);
        assert_eq!(doc.blocks[0].source, "Quick Start");
    }

    fn render_gdi_text_rgba(text: &str, width: i32, height: i32) -> presstrans_core::RgbaImage {
        use std::ffi::OsStr;
        use std::os::windows::ffi::OsStrExt;
        use windows::Win32::Foundation::HWND;
        use windows::Win32::Graphics::Gdi::{
            CreateCompatibleDC, CreateDIBSection, CreateFontW, DeleteDC, DeleteObject, GetDC,
            PatBlt, ReleaseDC, SelectObject, SetBkMode, SetTextColor, TextOutW, BITMAPINFO,
            BITMAPINFOHEADER, BI_RGB, CLEARTYPE_QUALITY, CLIP_DEFAULT_PRECIS, DEFAULT_CHARSET,
            DIB_RGB_COLORS, FF_SWISS, OUT_DEFAULT_PRECIS, TRANSPARENT, WHITENESS,
        };

        unsafe {
            let screen_dc = GetDC(HWND::default());
            let mem_dc = CreateCompatibleDC(screen_dc);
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
            let hbmp =
                CreateDIBSection(mem_dc, &bmi, DIB_RGB_COLORS, &mut bits, None, 0).unwrap();
            let old_bmp = SelectObject(mem_dc, hbmp);
            let _ = PatBlt(mem_dc, 0, 0, width, height, WHITENESS);

            let face: Vec<u16> = OsStr::new("Segoe UI").encode_wide().chain([0]).collect();
            let hfont = CreateFontW(
                36,
                0,
                0,
                0,
                600,
                0,
                0,
                0,
                DEFAULT_CHARSET.0 as u32,
                OUT_DEFAULT_PRECIS.0 as u32,
                CLIP_DEFAULT_PRECIS.0 as u32,
                CLEARTYPE_QUALITY.0 as u32,
                FF_SWISS.0 as u32,
                windows::core::PCWSTR(face.as_ptr()),
            );
            let old_font = SelectObject(mem_dc, hfont);
            SetBkMode(mem_dc, TRANSPARENT);
            SetTextColor(mem_dc, windows::Win32::Foundation::COLORREF(0x0011_1111));
            let wide_text: Vec<u16> = OsStr::new(text).encode_wide().collect();
            let _ = TextOutW(mem_dc, 24, 34, &wide_text);

            let count = (width as usize) * (height as usize);
            let bgra = std::slice::from_raw_parts(bits as *const u8, count * 4);
            let mut rgba = vec![0u8; count * 4];
            for i in 0..count {
                let p = i * 4;
                rgba[p] = bgra[p + 2];
                rgba[p + 1] = bgra[p + 1];
                rgba[p + 2] = bgra[p];
                rgba[p + 3] = 255;
            }

            SelectObject(mem_dc, old_font);
            let _ = DeleteObject(hfont);
            SelectObject(mem_dc, old_bmp);
            let _ = DeleteObject(hbmp);
            let _ = DeleteDC(mem_dc);
            ReleaseDC(HWND::default(), screen_dc);

            presstrans_core::RgbaImage::from_raw(width as u32, height as u32, rgba).unwrap()
        }
    }

    #[test]
    fn paddle_and_winrt_ocr_live_sanity() {
        let img = render_gdi_text_rgba("Hello World 2026 测试OCR", 560, 120);
        let canvas = presstrans_core::Size::new(560.0, 120.0);

        if let Some(dir) = resolve_ocr_model_dir() {
            assert!(dir.join(ocr_paddle::DET_MODEL_NAME).is_file());
            let doc = recognize_region(&img, canvas);
            assert!(
                !doc.blocks.is_empty(),
                "Expected PP-OCRv5 to detect rendered text"
            );
            let joined = doc
                .blocks
                .iter()
                .map(|b| b.source.as_str())
                .collect::<Vec<_>>()
                .join(" ");
            assert!(
                joined.contains("Hello") && joined.contains("2026"),
                "Unexpected PP-OCRv5 output: {joined}"
            );
            let hit = recognize_word_at_point(
                &img,
                Rect::new(0.0, 0.0, 560.0, 120.0),
                presstrans_core::Point::new(52.0, 52.0),
            );
            assert!(hit.is_some(), "Expected pointer OCR hit on Hello");
        }

        // Verify WinRT fallback still works without panicking.
        let winrt_doc = recognize_region_with_backend(&WinRtRegionOcr, &img, canvas);
        let _ = winrt_doc.blocks.len();
    }
}
