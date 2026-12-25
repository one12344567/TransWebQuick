use std::ffi::OsString;
use std::os::windows::ffi::OsStringExt;
use std::path::Path;

use presstrans_core::{Point, Rect};
use windows::core::w;
use windows::Win32::Foundation::{CloseHandle, BOOL, HWND, LPARAM, POINT, RECT};
use windows::Win32::Graphics::Gdi::{EnumDisplayMonitors, GetMonitorInfoW, HDC, HMONITOR, MONITORINFO};
use windows::Win32::System::Registry::{RegGetValueW, HKEY_CURRENT_USER, RRF_RT_REG_DWORD};
use windows::Win32::System::Threading::{
    GetCurrentProcessId, OpenProcess, QueryFullProcessImageNameW, PROCESS_NAME_WIN32,
    PROCESS_QUERY_LIMITED_INFORMATION,
};
use windows::Win32::UI::HiDpi::{
    GetDpiForMonitor, SetProcessDpiAwarenessContext, DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2,
    MDT_EFFECTIVE_DPI,
};
use windows::Win32::UI::WindowsAndMessaging::{
    GetCursorPos, GetForegroundWindow, GetWindowTextW, GetWindowThreadProcessId,
    SystemParametersInfoW, MONITORINFOF_PRIMARY, SPI_GETCLIENTAREAANIMATION,
    SYSTEM_PARAMETERS_INFO_UPDATE_FLAGS,
};

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct MonitorInfo {
    pub bounds: Rect,
    pub work_area: Rect,
    pub scale: f64,
    pub is_primary: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ForegroundApp {
    pub hwnd: isize,
    pub pid: u32,
    pub name: String,
}

pub fn enable_per_monitor_v2_dpi() {
    unsafe {
        let _ = SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
    }
}

pub fn current_process_id() -> u32 {
    unsafe { GetCurrentProcessId() }
}

pub fn cursor_position() -> Point {
    let mut pt = POINT::default();
    unsafe {
        if GetCursorPos(&mut pt).is_ok() {
            Point::new(pt.x as f64, pt.y as f64)
        } else {
            Point::ZERO
        }
    }
}

unsafe extern "system" fn enum_monitor_proc(
    hmon: HMONITOR,
    _hdc: HDC,
    _rect: *mut RECT,
    lparam: LPARAM,
) -> BOOL {
    let list = &mut *(lparam.0 as *mut Vec<MonitorInfo>);
    let mut info = MONITORINFO {
        cbSize: std::mem::size_of::<MONITORINFO>() as u32,
        ..Default::default()
    };
    if GetMonitorInfoW(hmon, &mut info).as_bool() {
        let mut dpi_x = 96u32;
        let mut dpi_y = 96u32;
        let _ = GetDpiForMonitor(hmon, MDT_EFFECTIVE_DPI, &mut dpi_x, &mut dpi_y);
        let scale = (dpi_x.max(72) as f64) / 96.0;
        let rc = info.rcMonitor;
        let wa = info.rcWork;
        list.push(MonitorInfo {
            bounds: Rect::new(
                rc.left as f64,
                rc.top as f64,
                (rc.right - rc.left) as f64,
                (rc.bottom - rc.top) as f64,
            ),
            work_area: Rect::new(
                wa.left as f64,
                wa.top as f64,
                (wa.right - wa.left) as f64,
                (wa.bottom - wa.top) as f64,
            ),
            scale,
            is_primary: (info.dwFlags & MONITORINFOF_PRIMARY) != 0,
        });
    }
    BOOL(1)
}

pub fn enumerate_monitors() -> Vec<MonitorInfo> {
    let mut monitors: Vec<MonitorInfo> = Vec::new();
    unsafe {
        let ptr = &mut monitors as *mut Vec<MonitorInfo> as isize;
        let _ = EnumDisplayMonitors(HDC::default(), None, Some(enum_monitor_proc), LPARAM(ptr));
    }
    if monitors.is_empty() {
        monitors.push(MonitorInfo {
            bounds: Rect::new(0.0, 0.0, 1920.0, 1080.0),
            work_area: Rect::new(0.0, 0.0, 1920.0, 1040.0),
            scale: 1.0,
            is_primary: true,
        });
    }
    monitors
}

pub fn monitor_for_point(point: Point) -> MonitorInfo {
    let monitors = enumerate_monitors();
    monitors
        .iter()
        .copied()
        .find(|m| m.bounds.contains_point(point))
        .or_else(|| monitors.iter().copied().find(|m| m.is_primary))
        .unwrap_or(monitors[0])
}

pub fn monitor_for_rect(rect: Rect) -> MonitorInfo {
    let monitors = enumerate_monitors();
    let mid = Point::new(rect.mid_x(), rect.mid_y());
    monitors
        .iter()
        .copied()
        .find(|m| m.bounds.contains_point(mid))
        .or_else(|| monitors.iter().copied().find(|m| m.bounds.intersects(rect)))
        .or_else(|| monitors.iter().copied().find(|m| m.is_primary))
        .unwrap_or(monitors[0])
}

pub fn foreground_app() -> Option<ForegroundApp> {
    unsafe {
        let hwnd: HWND = GetForegroundWindow();
        if hwnd.0.is_null() {
            return None;
        }
        let mut pid = 0u32;
        GetWindowThreadProcessId(hwnd, Some(&mut pid));
        if pid == 0 {
            return None;
        }
        let name = process_display_name(pid, hwnd);
        Some(ForegroundApp {
            hwnd: hwnd.0 as isize,
            pid,
            name,
        })
    }
}

fn process_display_name(pid: u32, hwnd: HWND) -> String {
    unsafe {
        if let Ok(handle) = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, pid) {
            let mut buf = [0u16; 512];
            let mut len = buf.len() as u32;
            let ok = QueryFullProcessImageNameW(
                handle,
                PROCESS_NAME_WIN32,
                windows::core::PWSTR(buf.as_mut_ptr()),
                &mut len,
            )
            .is_ok();
            let _ = CloseHandle(handle);
            if ok && len > 0 {
                let path = OsString::from_wide(&buf[..len as usize]);
                if let Some(stem) = Path::new(&path).file_stem().and_then(|s| s.to_str()) {
                    if !stem.is_empty() {
                        return stem.to_string();
                    }
                }
            }
        }
        let mut title = [0u16; 256];
        let n = GetWindowTextW(hwnd, &mut title);
        if n > 0 {
            let s = String::from_utf16_lossy(&title[..n as usize]);
            if !s.trim().is_empty() {
                return s;
            }
        }
    }
    "当前应用".to_string()
}

pub fn reduce_motion_enabled() -> bool {
    let mut anim_enabled: i32 = 1;
    unsafe {
        let ok = SystemParametersInfoW(
            SPI_GETCLIENTAREAANIMATION,
            0,
            Some(&mut anim_enabled as *mut i32 as *mut core::ffi::c_void),
            SYSTEM_PARAMETERS_INFO_UPDATE_FLAGS(0),
        );
        if ok.is_ok() {
            return anim_enabled == 0;
        }
    }
    false
}

pub fn system_dark_mode() -> bool {
    let mut val: u32 = 1;
    let mut size = std::mem::size_of::<u32>() as u32;
    unsafe {
        let res = RegGetValueW(
            HKEY_CURRENT_USER,
            w!(r"Software\Microsoft\Windows\CurrentVersion\Themes\Personalize"),
            w!("AppsUseLightTheme"),
            RRF_RT_REG_DWORD,
            None,
            Some(&mut val as *mut u32 as *mut core::ffi::c_void),
            Some(&mut size),
        );
        if res.is_ok() {
            return val == 0;
        }
    }
    false
}
