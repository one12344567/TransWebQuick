use std::ffi::OsStr;
use std::os::windows::ffi::OsStrExt;

use windows::Win32::Foundation::{HWND, POINT};
use windows::Win32::Graphics::Gdi::{
    CreateBitmap, CreateCompatibleDC, CreateDIBSection, DeleteDC, DeleteObject, BITMAPINFO,
    BITMAPINFOHEADER, BI_RGB, DIB_RGB_COLORS, HBITMAP,
};
use windows::Win32::UI::Shell::{
    Shell_NotifyIconW, NIF_ICON, NIF_INFO, NIF_MESSAGE, NIF_TIP, NIIF_INFO, NIM_ADD, NIM_DELETE,
    NIM_MODIFY, NIN_BALLOONUSERCLICK, NOTIFYICONDATAW,
};
use windows::Win32::UI::WindowsAndMessaging::{
    AppendMenuW, CreateIconIndirect, CreatePopupMenu, DestroyIcon, DestroyMenu, GetCursorPos,
    SetForegroundWindow, TrackPopupMenu, HICON, ICONINFO, MF_GRAYED, MF_SEPARATOR, MF_STRING,
    TPM_BOTTOMALIGN, TPM_LEFTALIGN, TPM_RETURNCMD, WM_APP,
};

pub const WM_APP_TRAY: u32 = WM_APP + 10;
pub const TRAY_BALLOON_CLICK: u32 = NIN_BALLOONUSERCLICK;

pub const CMD_REGION_TRANSLATE: u32 = 1001;
pub const CMD_REGION_DEMO: u32 = 1002;
pub const CMD_LOOKUP_SELECTION: u32 = 1003;
pub const CMD_MANUAL_LOOKUP: u32 = 1004;
pub const CMD_PREVIEW_POPUP: u32 = 1005;
pub const CMD_SETTINGS: u32 = 1006;
pub const CMD_HIDE_TRAY: u32 = 1007;
pub const CMD_QUIT: u32 = 1008;

pub struct TrayMenuItem<'a> {
    pub id: u32,
    pub label: &'a str,
    pub enabled: bool,
    pub separator_after: bool,
}

pub struct TrayIcon {
    hwnd: HWND,
    icon: HICON,
    visible: bool,
}

impl TrayIcon {
    pub fn new(hwnd: HWND, tooltip: &str, visible: bool) -> Self {
        let icon = create_presstrans_icon();
        let mut tray = Self {
            hwnd,
            icon,
            visible: false,
        };
        if visible {
            tray.set_visible(true, tooltip);
        }
        tray
    }

    pub fn set_visible(&mut self, visible: bool, tooltip: &str) {
        if visible == self.visible {
            return;
        }
        unsafe {
            let mut nid = build_nid(self.hwnd, self.icon, tooltip);
            if visible {
                if Shell_NotifyIconW(NIM_ADD, &nid).as_bool() {
                    self.visible = true;
                }
            } else {
                nid.uFlags = Default::default();
                let _ = Shell_NotifyIconW(NIM_DELETE, &nid);
                self.visible = false;
            }
        }
    }

    pub fn update_tooltip(&self, tooltip: &str) {
        if !self.visible {
            return;
        }
        unsafe {
            let nid = build_nid(self.hwnd, self.icon, tooltip);
            let _ = Shell_NotifyIconW(NIM_MODIFY, &nid);
        }
    }

    pub fn show_balloon(&self, title: &str, body: &str) {
        if !self.visible {
            return;
        }
        unsafe {
            let mut nid = build_nid(self.hwnd, self.icon, title);
            nid.uFlags = NIF_MESSAGE | NIF_ICON | NIF_TIP | NIF_INFO;
            nid.dwInfoFlags = NIIF_INFO;
            let title_wide: Vec<u16> = OsStr::new(title).encode_wide().take(63).collect();
            nid.szInfoTitle[..title_wide.len()].copy_from_slice(&title_wide);
            let body_wide: Vec<u16> = OsStr::new(body).encode_wide().take(255).collect();
            nid.szInfo[..body_wide.len()].copy_from_slice(&body_wide);
            let _ = Shell_NotifyIconW(NIM_MODIFY, &nid);
        }
    }

    pub fn show_menu(&self, header: &str, items: &[TrayMenuItem<'_>]) -> Option<u32> {
        unsafe {
            let menu = CreatePopupMenu().ok()?;
            append_item(menu, 0, header, false);
            let _ = AppendMenuW(menu, MF_SEPARATOR, 0, None);
            for item in items {
                append_item(menu, item.id as usize, item.label, item.enabled);
                if item.separator_after {
                    let _ = AppendMenuW(menu, MF_SEPARATOR, 0, None);
                }
            }
            let mut pt = POINT::default();
            let _ = GetCursorPos(&mut pt);
            let _ = SetForegroundWindow(self.hwnd);
            let cmd = TrackPopupMenu(
                menu,
                TPM_LEFTALIGN | TPM_BOTTOMALIGN | TPM_RETURNCMD,
                pt.x,
                pt.y,
                0,
                self.hwnd,
                None,
            );
            let _ = DestroyMenu(menu);
            if cmd.0 > 0 {
                Some(cmd.0 as u32)
            } else {
                None
            }
        }
    }
}

impl Drop for TrayIcon {
    fn drop(&mut self) {
        unsafe {
            if self.visible {
                let nid = build_nid(self.hwnd, self.icon, "");
                let _ = Shell_NotifyIconW(NIM_DELETE, &nid);
            }
            if !self.icon.0.is_null() {
                let _ = DestroyIcon(self.icon);
            }
        }
    }
}

unsafe fn append_item(
    menu: windows::Win32::UI::WindowsAndMessaging::HMENU,
    id: usize,
    label: &str,
    enabled: bool,
) {
    let mut wide: Vec<u16> = OsStr::new(label).encode_wide().collect();
    wide.push(0);
    let flags = if enabled {
        MF_STRING
    } else {
        MF_STRING | MF_GRAYED
    };
    let _ = AppendMenuW(menu, flags, id, windows::core::PCWSTR(wide.as_ptr()));
}

fn build_nid(hwnd: HWND, icon: HICON, tooltip: &str) -> NOTIFYICONDATAW {
    let mut nid = NOTIFYICONDATAW {
        cbSize: std::mem::size_of::<NOTIFYICONDATAW>() as u32,
        hWnd: hwnd,
        uID: 1,
        uFlags: NIF_MESSAGE | NIF_ICON | NIF_TIP,
        uCallbackMessage: WM_APP_TRAY,
        hIcon: icon,
        ..Default::default()
    };
    let wide: Vec<u16> = OsStr::new(tooltip).encode_wide().take(127).collect();
    nid.szTip[..wide.len()].copy_from_slice(&wide);
    nid
}

/// Renders a crisp 32x32 ARGB PressTrans badge icon (rounded square + glyph dot/bar) without external .ico files.
fn create_presstrans_icon() -> HICON {
    let size = 32i32;
    let mut pixels = vec![0u8; (size * size * 4) as usize];
    for y in 0..size {
        for x in 0..size {
            let fx = x as f64 + 0.5;
            let fy = y as f64 + 0.5;
            let cx = fx.clamp(6.5, 25.5);
            let cy = fy.clamp(6.5, 25.5);
            let dist = (fx - cx).hypot(fy - cy);
            let i = ((y * size + x) * 4) as usize;
            if dist <= 6.0 {
                // Deep slate-blue badge (#2563EB) with crisp white 'T' glyph inside
                let is_t_bar = (8..=11).contains(&y) && (9..=22).contains(&x);
                let is_t_stem = (11..=23).contains(&y) && (14..=17).contains(&x);
                if is_t_bar || is_t_stem {
                    pixels[i] = 255; // B
                    pixels[i + 1] = 255; // G
                    pixels[i + 2] = 255; // R
                    pixels[i + 3] = 255; // A
                } else {
                    pixels[i] = 235; // B
                    pixels[i + 1] = 99; // G
                    pixels[i + 2] = 37; // R
                    pixels[i + 3] = 255; // A
                }
            } else if dist <= 6.8 {
                let cov = ((6.8 - dist) / 0.8).clamp(0.0, 1.0);
                let a = (cov * 255.0) as u8;
                pixels[i] = (235.0 * cov) as u8;
                pixels[i + 1] = (99.0 * cov) as u8;
                pixels[i + 2] = (37.0 * cov) as u8;
                pixels[i + 3] = a;
            }
        }
    }

    unsafe {
        let dc = CreateCompatibleDC(None);
        let bmi = BITMAPINFO {
            bmiHeader: BITMAPINFOHEADER {
                biSize: std::mem::size_of::<BITMAPINFOHEADER>() as u32,
                biWidth: size,
                biHeight: -size,
                biPlanes: 1,
                biBitCount: 32,
                biCompression: BI_RGB.0,
                ..Default::default()
            },
            ..Default::default()
        };
        let mut bits: *mut core::ffi::c_void = std::ptr::null_mut();
        let Ok(color_bmp) = CreateDIBSection(dc, &bmi, DIB_RGB_COLORS, &mut bits, None, 0) else {
            let _ = DeleteDC(dc);
            return HICON::default();
        };
        if !bits.is_null() {
            std::ptr::copy_nonoverlapping(pixels.as_ptr(), bits as *mut u8, pixels.len());
        }
        let mask_bmp: HBITMAP = CreateBitmap(size, size, 1, 1, None);
        let ii = ICONINFO {
            fIcon: true.into(),
            xHotspot: 0,
            yHotspot: 0,
            hbmMask: mask_bmp,
            hbmColor: color_bmp,
        };
        let hicon = CreateIconIndirect(&ii).unwrap_or_default();
        let _ = DeleteObject(color_bmp);
        let _ = DeleteObject(mask_bmp);
        let _ = DeleteDC(dc);
        hicon
    }
}
