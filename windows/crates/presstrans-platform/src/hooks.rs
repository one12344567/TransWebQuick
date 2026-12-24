use std::sync::atomic::{AtomicBool, AtomicIsize, AtomicU8, Ordering};
use std::sync::Mutex;
use std::time::Instant;

use presstrans_core::{Point, PressGesture};
use windows::Win32::Foundation::{HWND, LPARAM, LRESULT, POINT, RECT, WPARAM};
use windows::Win32::UI::Accessibility::{SetWinEventHook, UnhookWinEvent, HWINEVENTHOOK};
use windows::Win32::UI::Input::KeyboardAndMouse::{GetAsyncKeyState, VK_ESCAPE, VK_MENU};
use windows::Win32::UI::WindowsAndMessaging::{
    CallNextHookEx, GetWindowRect, PostMessageW, SetWindowsHookExW, UnhookWindowsHookEx,
    EVENT_SYSTEM_FOREGROUND, HHOOK, KBDLLHOOKSTRUCT, MSLLHOOKSTRUCT, WH_KEYBOARD_LL, WH_MOUSE_LL,
    WINEVENT_OUTOFCONTEXT, WM_APP, WM_KEYDOWN, WM_LBUTTONDOWN, WM_LBUTTONUP, WM_MBUTTONDOWN,
    WM_MOUSEMOVE, WM_MOUSEWHEEL, WM_RBUTTONDOWN, WM_SYSKEYDOWN,
};

use super::preferences::TriggerMode;

pub const WM_APP_TRIGGER_LOOKUP: u32 = WM_APP + 20;
pub const WM_APP_DISMISS_POPUP: u32 = WM_APP + 21;

static TARGET_HWND: AtomicIsize = AtomicIsize::new(0);
static POPUP_HWND: AtomicIsize = AtomicIsize::new(0);
static TRIGGER_MODE: AtomicU8 = AtomicU8::new(0); // 0=Disabled, 1=MiddleClick, 2=AltClick, 3=HoldLeft

static TRIGGER_MOUSE_HOOK: AtomicIsize = AtomicIsize::new(0);
static DISMISS_MOUSE_HOOK: AtomicIsize = AtomicIsize::new(0);
static DISMISS_KEY_HOOK: AtomicIsize = AtomicIsize::new(0);
static DISMISS_FOCUS_HOOK: AtomicIsize = AtomicIsize::new(0);
static DISMISSAL_PAUSED: AtomicBool = AtomicBool::new(false);

pub fn set_dismissal_paused(paused: bool) {
    DISMISSAL_PAUSED.store(paused, Ordering::SeqCst);
}

static GESTURE: Mutex<Option<GestureTracker>> = Mutex::new(None);

struct GestureTracker {
    gesture: PressGesture,
    down_at: Option<Instant>,
    origin: Point,
    start_epoch: Instant,
}

impl GestureTracker {
    fn new() -> Self {
        Self {
            gesture: PressGesture::new(),
            down_at: None,
            origin: Point::ZERO,
            start_epoch: Instant::now(),
        }
    }
}

fn mode_to_u8(mode: TriggerMode) -> u8 {
    match mode {
        TriggerMode::Disabled => 0,
        TriggerMode::MiddleClick => 1,
        TriggerMode::AltClick => 2,
        TriggerMode::HoldLeft => 3,
    }
}

pub fn set_trigger_mode(coordinator_hwnd: HWND, mode: TriggerMode) {
    TARGET_HWND.store(coordinator_hwnd.0 as isize, Ordering::SeqCst);
    let val = mode_to_u8(mode);
    TRIGGER_MODE.store(val, Ordering::SeqCst);
    if val == 0 {
        stop_trigger_hook();
    } else {
        start_trigger_hook();
    }
}

pub fn start_trigger_hook() {
    if TRIGGER_MOUSE_HOOK.load(Ordering::SeqCst) != 0 {
        return;
    }
    if let Ok(mut guard) = GESTURE.lock() {
        if guard.is_none() {
            *guard = Some(GestureTracker::new());
        }
    }
    unsafe {
        if let Ok(hook) = SetWindowsHookExW(WH_MOUSE_LL, Some(trigger_mouse_proc), None, 0) {
            TRIGGER_MOUSE_HOOK.store(hook.0 as isize, Ordering::SeqCst);
        }
    }
}

pub fn stop_trigger_hook() {
    let raw = TRIGGER_MOUSE_HOOK.swap(0, Ordering::SeqCst);
    if raw != 0 {
        unsafe {
            let _ = UnhookWindowsHookEx(HHOOK(raw as *mut core::ffi::c_void));
        }
    }
}

pub fn start_dismissal_hooks(coordinator_hwnd: HWND, popup_hwnd: HWND) {
    TARGET_HWND.store(coordinator_hwnd.0 as isize, Ordering::SeqCst);
    POPUP_HWND.store(popup_hwnd.0 as isize, Ordering::SeqCst);

    unsafe {
        if DISMISS_MOUSE_HOOK.load(Ordering::SeqCst) == 0 {
            if let Ok(hook) = SetWindowsHookExW(WH_MOUSE_LL, Some(dismiss_mouse_proc), None, 0) {
                DISMISS_MOUSE_HOOK.store(hook.0 as isize, Ordering::SeqCst);
            }
        }
        if DISMISS_KEY_HOOK.load(Ordering::SeqCst) == 0 {
            if let Ok(hook) = SetWindowsHookExW(WH_KEYBOARD_LL, Some(dismiss_key_proc), None, 0) {
                DISMISS_KEY_HOOK.store(hook.0 as isize, Ordering::SeqCst);
            }
        }
        if DISMISS_FOCUS_HOOK.load(Ordering::SeqCst) == 0 {
            let hook = SetWinEventHook(
                EVENT_SYSTEM_FOREGROUND,
                EVENT_SYSTEM_FOREGROUND,
                None,
                Some(dismiss_focus_proc),
                0,
                0,
                WINEVENT_OUTOFCONTEXT,
            );
            if !hook.is_invalid() {
                DISMISS_FOCUS_HOOK.store(hook.0 as isize, Ordering::SeqCst);
            }
        }
    }
}

pub fn stop_dismissal_hooks() {
    POPUP_HWND.store(0, Ordering::SeqCst);
    unsafe {
        let mh = DISMISS_MOUSE_HOOK.swap(0, Ordering::SeqCst);
        if mh != 0 {
            let _ = UnhookWindowsHookEx(HHOOK(mh as *mut core::ffi::c_void));
        }
        let kh = DISMISS_KEY_HOOK.swap(0, Ordering::SeqCst);
        if kh != 0 {
            let _ = UnhookWindowsHookEx(HHOOK(kh as *mut core::ffi::c_void));
        }
        let fh = DISMISS_FOCUS_HOOK.swap(0, Ordering::SeqCst);
        if fh != 0 {
            let _ = UnhookWinEvent(HWINEVENTHOOK(fh as *mut core::ffi::c_void));
        }
    }
}

unsafe extern "system" fn trigger_mouse_proc(code: i32, wparam: WPARAM, lparam: LPARAM) -> LRESULT {
    if code >= 0 {
        let mode = TRIGGER_MODE.load(Ordering::Relaxed);
        let msg = wparam.0 as u32;
        let info = &*(lparam.0 as *const MSLLHOOKSTRUCT);
        let pt = Point::new(info.pt.x as f64, info.pt.y as f64);
        let target = HWND(TARGET_HWND.load(Ordering::Relaxed) as *mut core::ffi::c_void);

        match (mode, msg) {
            (1, WM_MBUTTONDOWN) => {
                if !target.0.is_null() {
                    let _ = PostMessageW(
                        target,
                        WM_APP_TRIGGER_LOOKUP,
                        WPARAM(info.pt.x as isize as usize),
                        LPARAM(info.pt.y as isize),
                    );
                }
            }
            (2, WM_LBUTTONDOWN) => {
                let alt_down = (GetAsyncKeyState(VK_MENU.0 as i32) as u16 & 0x8000) != 0;
                if alt_down && !target.0.is_null() {
                    let _ = PostMessageW(
                        target,
                        WM_APP_TRIGGER_LOOKUP,
                        WPARAM(info.pt.x as isize as usize),
                        LPARAM(info.pt.y as isize),
                    );
                }
            }
            (3, WM_LBUTTONDOWN) => {
                if let Ok(mut guard) = GESTURE.try_lock() {
                    if let Some(tracker) = guard.as_mut() {
                        let t = tracker.start_epoch.elapsed().as_secs_f64();
                        tracker.gesture.down(pt, 1, t);
                        tracker.down_at = Some(Instant::now());
                        tracker.origin = pt;
                    }
                }
            }
            (3, WM_MOUSEMOVE) => {
                if let Ok(mut guard) = GESTURE.try_lock() {
                    if let Some(tracker) = guard.as_mut() {
                        tracker.gesture.move_to(pt);
                        if (pt.x - tracker.origin.x).hypot(pt.y - tracker.origin.y) > 7.0 {
                            tracker.down_at = None;
                        }
                    }
                }
            }
            (3, WM_LBUTTONUP) => {
                if let Ok(mut guard) = GESTURE.try_lock() {
                    if let Some(tracker) = guard.as_mut() {
                        if let Some(down_at) = tracker.down_at.take() {
                            let held = down_at.elapsed().as_secs_f64();
                            if (0.35..0.65).contains(&held) {
                                let t = tracker.start_epoch.elapsed().as_secs_f64();
                                if let Some(hit) = tracker.gesture.pressure(400.0, t) {
                                    if !target.0.is_null() {
                                        let _ = PostMessageW(
                                            target,
                                            WM_APP_TRIGGER_LOOKUP,
                                            WPARAM(hit.x as isize as usize),
                                            LPARAM(hit.y as isize),
                                        );
                                    }
                                }
                            }
                        }
                        tracker.gesture.up();
                    }
                }
            }
            _ => {}
        }
    }
    CallNextHookEx(None, code, wparam, lparam)
}

unsafe extern "system" fn dismiss_mouse_proc(code: i32, wparam: WPARAM, lparam: LPARAM) -> LRESULT {
    if code >= 0 && !DISMISSAL_PAUSED.load(Ordering::Relaxed) {
        let msg = wparam.0 as u32;
        if matches!(msg, WM_LBUTTONDOWN | WM_RBUTTONDOWN | WM_MOUSEWHEEL) {
            let info = &*(lparam.0 as *const MSLLHOOKSTRUCT);
            let popup = HWND(POPUP_HWND.load(Ordering::Relaxed) as *mut core::ffi::c_void);
            let target = HWND(TARGET_HWND.load(Ordering::Relaxed) as *mut core::ffi::c_void);
            if !popup.0.is_null() && !target.0.is_null() {
                let mut rect = RECT::default();
                if GetWindowRect(popup, &mut rect).is_ok() {
                    let pt: POINT = info.pt;
                    let inside = pt.x >= rect.left
                        && pt.x < rect.right
                        && pt.y >= rect.top
                        && pt.y < rect.bottom;
                    if !inside {
                        let _ = PostMessageW(target, WM_APP_DISMISS_POPUP, WPARAM(0), LPARAM(0));
                    }
                }
            }
        }
    }
    CallNextHookEx(None, code, wparam, lparam)
}

unsafe extern "system" fn dismiss_key_proc(code: i32, wparam: WPARAM, lparam: LPARAM) -> LRESULT {
    if code >= 0 {
        let msg = wparam.0 as u32;
        if msg == WM_KEYDOWN || msg == WM_SYSKEYDOWN {
            let info = &*(lparam.0 as *const KBDLLHOOKSTRUCT);
            if info.vkCode == VK_ESCAPE.0 as u32 {
                let target = HWND(TARGET_HWND.load(Ordering::Relaxed) as *mut core::ffi::c_void);
                if !target.0.is_null() {
                    let _ = PostMessageW(target, WM_APP_DISMISS_POPUP, WPARAM(0), LPARAM(0));
                }
            }
        }
    }
    CallNextHookEx(None, code, wparam, lparam)
}

unsafe extern "system" fn dismiss_focus_proc(
    _hook: HWINEVENTHOOK,
    _event: u32,
    hwnd: HWND,
    _id_object: i32,
    _id_child: i32,
    _thread: u32,
    _time: u32,
) {
    if DISMISSAL_PAUSED.load(Ordering::Relaxed) {
        return;
    }
    let popup = HWND(POPUP_HWND.load(Ordering::Relaxed) as *mut core::ffi::c_void);
    let target = HWND(TARGET_HWND.load(Ordering::Relaxed) as *mut core::ffi::c_void);
    if !popup.0.is_null() && !target.0.is_null() && hwnd != popup && hwnd != target {
        let _ = PostMessageW(target, WM_APP_DISMISS_POPUP, WPARAM(0), LPARAM(0));
    }
}
