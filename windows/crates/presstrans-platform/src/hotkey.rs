use windows::Win32::Foundation::HWND;
use windows::Win32::UI::Input::KeyboardAndMouse::{
    RegisterHotKey, UnregisterHotKey, HOT_KEY_MODIFIERS, MOD_ALT, MOD_CONTROL, MOD_NOREPEAT,
    MOD_SHIFT,
};

pub const HOTKEY_SELECTION: i32 = 1;
pub const HOTKEY_POINTER: i32 = 2;
pub const HOTKEY_REGION: i32 = 3;

#[derive(Debug, Clone, Copy, Default)]
pub struct HotkeyStatus {
    pub selection_ok: bool,
    pub pointer_ok: bool,
    pub region_ok: bool,
}

pub fn register_default_hotkeys(hwnd: HWND) -> HotkeyStatus {
    unsafe {
        let alt_shift = HOT_KEY_MODIFIERS(MOD_ALT.0 | MOD_SHIFT.0 | MOD_NOREPEAT.0);
        let ctrl_shift = HOT_KEY_MODIFIERS(MOD_CONTROL.0 | MOD_SHIFT.0 | MOD_NOREPEAT.0);

        let selection_ok = RegisterHotKey(hwnd, HOTKEY_SELECTION, alt_shift, b'T' as u32).is_ok();
        let pointer_ok = RegisterHotKey(hwnd, HOTKEY_POINTER, alt_shift, b'P' as u32).is_ok();
        let region_ok = RegisterHotKey(hwnd, HOTKEY_REGION, ctrl_shift, b'S' as u32).is_ok();

        HotkeyStatus {
            selection_ok,
            pointer_ok,
            region_ok,
        }
    }
}

pub fn unregister_all(hwnd: HWND) {
    unsafe {
        let _ = UnregisterHotKey(hwnd, HOTKEY_SELECTION);
        let _ = UnregisterHotKey(hwnd, HOTKEY_POINTER);
        let _ = UnregisterHotKey(hwnd, HOTKEY_REGION);
    }
}
