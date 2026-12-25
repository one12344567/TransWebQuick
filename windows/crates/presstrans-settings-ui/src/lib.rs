//! On-demand settings window hosted on WebView2 (`wry`).

use std::cell::RefCell;
use std::num::NonZeroIsize;
use std::rc::Rc;

use presstrans_core::{Rect, UsagePage};
use presstrans_platform::{cursor_position, monitor_for_point, AppPreferences, PrefsPatch};
use raw_window_handle::{
    DisplayHandle, HandleError, HasDisplayHandle, HasWindowHandle, RawDisplayHandle,
    RawWindowHandle, Win32WindowHandle, WindowHandle, WindowsDisplayHandle,
};
use serde::{Deserialize, Serialize};
use windows::core::w;
use windows::Win32::Foundation::{HWND, LPARAM, LRESULT, RECT, WPARAM};
use windows::Win32::Graphics::Gdi::{GetSysColorBrush, COLOR_WINDOW};
use windows::Win32::System::LibraryLoader::GetModuleHandleW;
use windows::Win32::UI::HiDpi::GetDpiForWindow;
use windows::Win32::UI::WindowsAndMessaging::{
    CreateWindowExW, DefWindowProcW, DestroyWindow, GetClientRect, GetWindowLongPtrW, IsIconic,
    RegisterClassExW, SetForegroundWindow, SetWindowLongPtrW, SetWindowPos, ShowWindow,
    CS_HREDRAW, CS_VREDRAW, GWLP_USERDATA, MINMAXINFO, SWP_NOACTIVATE, SWP_NOZORDER, SW_RESTORE,
    SW_SHOWNORMAL, WM_CLOSE, WM_DESTROY, WM_DPICHANGED, WM_GETMINMAXINFO, WM_SIZE, WNDCLASSEXW,
    WS_CLIPCHILDREN, WS_OVERLAPPEDWINDOW,
};
use wry::{Rect as WryRect, WebView, WebViewBuilder};

const HTML_CONTENT: &str = include_str!("ui.html");
const LOGICAL_INIT_W: f64 = 880.0;
const LOGICAL_INIT_H: f64 = 640.0;
const LOGICAL_MIN_W: f64 = 680.0;
const LOGICAL_MIN_H: f64 = 480.0;

pub fn compute_initial_window_rect(work_area: Rect, scale: f64) -> (i32, i32, i32, i32) {
    let s = scale.clamp(1.0, 4.0);
    let max_w = (work_area.width * 0.90).max(400.0);
    let max_h = (work_area.height * 0.90).max(320.0);
    let w = (LOGICAL_INIT_W * s).round().min(max_w).max(1.0);
    let h = (LOGICAL_INIT_H * s).round().min(max_h).max(1.0);
    let x = (work_area.min_x() + (work_area.width - w) * 0.5).round() as i32;
    let y = (work_area.min_y() + (work_area.height - h) * 0.5).round() as i32;
    (x, y, w as i32, h as i32)
}

unsafe fn sync_webview_bounds(hwnd: HWND, webview: &WebView) {
    let mut rc = RECT::default();
    if GetClientRect(hwnd, &mut rc).is_ok() {
        let _ = webview.set_bounds(WryRect {
            position: wry::dpi::Position::Physical((0, 0).into()),
            size: wry::dpi::Size::Physical(
                (
                    (rc.right - rc.left).max(1) as u32,
                    (rc.bottom - rc.top).max(1) as u32,
                )
                    .into(),
            ),
        });
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SettingsSnapshot {
    pub prefs: AppPreferences,
    pub configured: bool,
    pub effective_locale: String,
    pub open_manual: bool,
    pub initial_tab: Option<String>,
    pub is_first_run: bool,
    pub capture_status: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct UsageRecordPayload {
    pub id: String,
    pub timestamp: f64,
    pub provider: String,
    pub model: String,
    pub detail: bool,
    pub status: String,
    pub usage: Option<UsageNumbers>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct UsageNumbers {
    pub input: u64,
    pub output: u64,
    pub total: u64,
    pub cached: Option<u64>,
    pub reasoning: Option<u64>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct UsagePagePayload {
    pub records: Vec<UsageRecordPayload>,
    pub count: u64,
    pub total: u64,
    pub today: u64,
    pub unknown: u64,
    pub bytes: u64,
}

impl From<&UsagePage> for UsagePagePayload {
    fn from(page: &UsagePage) -> Self {
        Self {
            records: page
                .records
                .iter()
                .map(|r| UsageRecordPayload {
                    id: r.id.clone(),
                    timestamp: r.timestamp,
                    provider: r.provider.clone(),
                    model: r.model.clone(),
                    detail: r.detail,
                    status: r.status.clone(),
                    usage: r.usage.map(|u| UsageNumbers {
                        input: u.input,
                        output: u.output,
                        total: u.total,
                        cached: u.cached,
                        reasoning: u.reasoning,
                    }),
                })
                .collect(),
            count: page.count,
            total: page.total,
            today: page.today,
            unknown: page.unknown,
            bytes: page.bytes,
        }
    }
}

#[derive(Debug, Clone, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum SettingsCommand {
    Ready,
    LoadFavorites,
    RemoveFavorite { id: i64 },
    UpdatePrefs {
        patch: PrefsPatch,
    },
    SaveService {
        provider: String,
        base_url: String,
        model: String,
        region_vision_model: String,
        api_key: String,
    },
    TestConnection {
        provider: String,
        base_url: String,
        model: String,
        api_key: String,
    },
    ClearApiKey,
    StartRegionTranslate,
    ManualLookup {
        text: String,
    },
    LoadUsage {
        offset: usize,
    },
    PreviewPopup,
    RegionDemo,
    CaptureTest,
}

struct HostWindowWrapper(HWND);

impl HasDisplayHandle for HostWindowWrapper {
    fn display_handle(&self) -> Result<DisplayHandle<'_>, HandleError> {
        Ok(unsafe { DisplayHandle::borrow_raw(RawDisplayHandle::Windows(WindowsDisplayHandle::new())) })
    }
}

impl HasWindowHandle for HostWindowWrapper {
    fn window_handle(&self) -> Result<WindowHandle<'_>, HandleError> {
        let Some(hwnd_nz) = NonZeroIsize::new(self.0 .0 as isize) else {
            return Err(HandleError::Unavailable);
        };
        let handle = Win32WindowHandle::new(hwnd_nz);
        Ok(unsafe { WindowHandle::borrow_raw(RawWindowHandle::Win32(handle)) })
    }
}

struct WindowInner {
    hwnd: Option<HWND>,
    webview: Option<WebView>,
    on_command: Option<Box<dyn FnMut(SettingsCommand)>>,
}

/// On-demand settings window: WebView2 and Win32 HWND are created only when opened and
/// completely released on close so idle memory stays zero.
pub struct SettingsWindow {
    inner: Rc<RefCell<WindowInner>>,
}

impl Default for SettingsWindow {
    fn default() -> Self {
        Self::new()
    }
}

impl SettingsWindow {
    pub fn new() -> Self {
        Self {
            inner: Rc::new(RefCell::new(WindowInner {
                hwnd: None,
                webview: None,
                on_command: None,
            })),
        }
    }

    pub fn is_open(&self) -> bool {
        self.inner.borrow().hwnd.is_some()
    }

    pub fn set_command_handler(&self, cb: impl FnMut(SettingsCommand) + 'static) {
        self.inner.borrow_mut().on_command = Some(Box::new(cb));
    }

    pub fn open(&self, snapshot: &SettingsSnapshot) -> Result<(), String> {
        if let Some(hwnd) = self.inner.borrow().hwnd {
            unsafe {
                let cmd = if IsIconic(hwnd).as_bool() {
                    SW_RESTORE
                } else {
                    SW_SHOWNORMAL
                };
                let _ = ShowWindow(hwnd, cmd);
                let _ = SetForegroundWindow(hwnd);
            }
            self.push_state(snapshot);
            return Ok(());
        }

        let mon = monitor_for_point(cursor_position());
        let (win_x, win_y, win_w, win_h) = compute_initial_window_rect(mon.work_area, mon.scale);

        let hwnd = unsafe {
            let hinstance = GetModuleHandleW(None).map_err(|e| e.to_string())?;
            let class_name = w!("PressTransSettings");
            let wc = WNDCLASSEXW {
                cbSize: std::mem::size_of::<WNDCLASSEXW>() as u32,
                style: CS_HREDRAW | CS_VREDRAW,
                lpfnWndProc: Some(settings_wnd_proc),
                hInstance: hinstance.into(),
                hbrBackground: GetSysColorBrush(COLOR_WINDOW),
                lpszClassName: class_name,
                ..Default::default()
            };
            let _ = RegisterClassExW(&wc);

            CreateWindowExW(
                Default::default(),
                class_name,
                w!("PressTrans"),
                WS_OVERLAPPEDWINDOW | WS_CLIPCHILDREN,
                win_x,
                win_y,
                win_w,
                win_h,
                None,
                None,
                hinstance,
                None,
            )
            .map_err(|e| e.to_string())?
        };

        let mut rc = RECT::default();
        unsafe {
            let _ = GetClientRect(hwnd, &mut rc);
        }

        let init_json = serde_json::to_string(snapshot).unwrap_or_else(|_| "{}".to_string());
        let init_script = format!("window.addEventListener('DOMContentLoaded', () => window.__PT_APPLY_STATE__({init_json}));");

        let inner_for_ipc = Rc::clone(&self.inner);
        let wrapper = HostWindowWrapper(hwnd);
        let webview = WebViewBuilder::new()
            .with_html(HTML_CONTENT)
            .with_initialization_script(&init_script)
            .with_bounds(WryRect {
                position: wry::dpi::Position::Physical((0, 0).into()),
                size: wry::dpi::Size::Physical(
                    ((rc.right - rc.left).max(1) as u32, (rc.bottom - rc.top).max(1) as u32)
                        .into(),
                ),
            })
            .with_ipc_handler(move |req| {
                if let Ok(cmd) = serde_json::from_str::<SettingsCommand>(req.body()) {
                    let mut st = inner_for_ipc.borrow_mut();
                    if let Some(cb) = st.on_command.as_mut() {
                        cb(cmd);
                    }
                }
            })
            .build_as_child(&wrapper)
            .map_err(|e| format!("WebView2 init failed: {e}"))?;

        {
            let mut st = self.inner.borrow_mut();
            st.hwnd = Some(hwnd);
            st.webview = Some(webview);
        }

        unsafe {
            let raw = Rc::into_raw(Rc::clone(&self.inner)) as isize;
            SetWindowLongPtrW(hwnd, GWLP_USERDATA, raw);
            let _ = ShowWindow(hwnd, SW_SHOWNORMAL);
            let _ = SetForegroundWindow(hwnd);
            if let Some(ref wv) = self.inner.borrow().webview {
                sync_webview_bounds(hwnd, wv);
            }
        }
        Ok(())
    }

    pub fn push_state(&self, snapshot: &SettingsSnapshot) {
        let Ok(json) = serde_json::to_string(snapshot) else {
            return;
        };
        let st = self.inner.borrow();
        if let Some(ref wv) = st.webview {
            let _ = wv.evaluate_script(&format!("window.__PT_APPLY_STATE__({json});"));
        }
    }

    pub fn push_favorites(&self, entries: Option<&[presstrans_core::favorites::Favorite]>) {
        if let Some(wv) = self.inner.borrow().webview.as_ref() {
            if let Ok(json) = serde_json::to_string(&entries) {
                let _ = wv.evaluate_script(&format!("window.__PT_FAVORITES__({json});"));
            }
        }
    }

    pub fn push_usage(&self, page: &UsagePagePayload) {
        let Ok(json) = serde_json::to_string(page) else {
            return;
        };
        let st = self.inner.borrow();
        if let Some(ref wv) = st.webview {
            let _ = wv.evaluate_script(&format!("window.__PT_APPLY_USAGE__({json});"));
        }
    }

    pub fn push_capture_status(&self, msg: &str) {
        let Ok(json) = serde_json::to_string(msg) else {
            return;
        };
        let st = self.inner.borrow();
        if let Some(ref wv) = st.webview {
            let _ = wv.evaluate_script(&format!("window.__PT_CAPTURE_STATUS__({json});"));
        }
    }

    pub fn push_connection_test(&self, ok: bool, message: &str) {
        let payload = serde_json::json!({ "ok": ok, "message": message });
        let st = self.inner.borrow();
        if let Some(ref wv) = st.webview {
            let _ = wv.evaluate_script(&format!("window.__PT_TEST_RESULT__({payload});"));
        }
    }

    pub fn push_toast(&self, kind: &str, message: &str) {
        let payload = serde_json::json!({ "kind": kind, "message": message });
        let st = self.inner.borrow();
        if let Some(ref wv) = st.webview {
            let _ = wv.evaluate_script(&format!("window.__PT_TOAST__({payload});"));
        }
    }

    pub fn close(&self) {
        let hwnd = self.inner.borrow().hwnd;
        if let Some(h) = hwnd {
            unsafe {
                let _ = DestroyWindow(h);
            }
        }
    }
}

unsafe extern "system" fn settings_wnd_proc(
    hwnd: HWND,
    msg: u32,
    wparam: WPARAM,
    lparam: LPARAM,
) -> LRESULT {
    let ptr = GetWindowLongPtrW(hwnd, GWLP_USERDATA) as *const RefCell<WindowInner>;
    if ptr.is_null() {
        return DefWindowProcW(hwnd, msg, wparam, lparam);
    }
    let inner = Rc::from_raw(ptr);
    let _keep = Rc::clone(&inner);
    std::mem::forget(inner);

    match msg {
        WM_GETMINMAXINFO => {
            let mmi = &mut *(lparam.0 as *mut MINMAXINFO);
            let dpi = GetDpiForWindow(hwnd);
            let scale = if dpi > 0 { dpi as f64 / 96.0 } else { 1.0 };
            mmi.ptMinTrackSize.x = (LOGICAL_MIN_W * scale).round() as i32;
            mmi.ptMinTrackSize.y = (LOGICAL_MIN_H * scale).round() as i32;
            LRESULT(0)
        }
        WM_SIZE => {
            if let Some(ref wv) = _keep.borrow().webview {
                sync_webview_bounds(hwnd, wv);
            }
            LRESULT(0)
        }
        WM_DPICHANGED => {
            let suggested = &*(lparam.0 as *const RECT);
            let _ = SetWindowPos(
                hwnd,
                None,
                suggested.left,
                suggested.top,
                suggested.right - suggested.left,
                suggested.bottom - suggested.top,
                SWP_NOZORDER | SWP_NOACTIVATE,
            );
            if let Some(ref wv) = _keep.borrow().webview {
                sync_webview_bounds(hwnd, wv);
            }
            LRESULT(0)
        }
        WM_CLOSE => {
            let _ = DestroyWindow(hwnd);
            LRESULT(0)
        }
        WM_DESTROY => {
            {
                let mut st = _keep.borrow_mut();
                st.webview.take();
                st.hwnd = None;
            }
            SetWindowLongPtrW(hwnd, GWLP_USERDATA, 0);
            drop(Rc::from_raw(ptr));
            LRESULT(0)
        }
        _ => DefWindowProcW(hwnd, msg, wparam, lparam),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn settings_ui_html_and_ipc_command_parsing() {
        assert!(HTML_CONTENT.contains("__PT_APPLY_STATE__"));
        assert!(HTML_CONTENT.contains("__PT_TEST_RESULT__"));
        assert!(HTML_CONTENT.contains("__PT_TOAST__"));
        assert!(HTML_CONTENT.contains("test_connection"));
        assert!(HTML_CONTENT.contains("manual_lookup"));

        let ready_cmd: SettingsCommand = serde_json::from_str(r#"{"type":"ready"}"#).unwrap();
        assert!(matches!(ready_cmd, SettingsCommand::Ready));

        let patch_cmd: SettingsCommand = serde_json::from_str(
            r#"{"type":"update_prefs","patch":{"region_interaction_mode":"select_text"}}"#,
        )
        .unwrap();
        match patch_cmd {
            SettingsCommand::UpdatePrefs { patch } => {
                assert_eq!(
                    patch.region_interaction_mode,
                    Some(presstrans_platform::RegionInteractionMode::SelectText)
                );
                assert!(patch.online_enabled.is_none());
            }
            _ => panic!("unexpected variant"),
        }

        let parsed: SettingsCommand =
            serde_json::from_str(r#"{"type":"manual_lookup","text":"serendipity"}"#).unwrap();
        match parsed {
            SettingsCommand::ManualLookup { text } => assert_eq!(text, "serendipity"),
            _ => panic!("unexpected variant"),
        }

        let save_cmd: SettingsCommand = serde_json::from_str(
            r#"{"type":"save_service","provider":"OpenAI","base_url":"https://api.openai.com/v1","model":"gpt-4.1-mini","region_vision_model":"","api_key":"sk-demo"}"#,
        )
        .unwrap();
        assert!(matches!(save_cmd, SettingsCommand::SaveService { .. }));

        let test_cmd: SettingsCommand = serde_json::from_str(
            r#"{"type":"test_connection","provider":"DeepSeek","base_url":"https://api.deepseek.com","model":"deepseek-flash","api_key":""}"#,
        )
        .unwrap();
        assert!(matches!(test_cmd, SettingsCommand::TestConnection { .. }));

        let clear_cmd: SettingsCommand =
            serde_json::from_str(r#"{"type":"clear_api_key"}"#).unwrap();
        assert!(matches!(clear_cmd, SettingsCommand::ClearApiKey));
    }

    #[test]
    fn initial_window_rect_scales_by_dpi_and_clamps() {
        let fhd = Rect::new(0.0, 0.0, 1920.0, 1040.0);
        assert_eq!(compute_initial_window_rect(fhd, 1.0), (520, 200, 880, 640));

        let qhd_scaled = Rect::new(0.0, 0.0, 2560.0, 1400.0);
        assert_eq!(
            compute_initial_window_rect(qhd_scaled, 1.5),
            (620, 220, 1320, 960)
        );

        // On smaller displays at 200% scale, dimensions clamp to 90% of work_area cleanly.
        let (_, _, w2, h2) = compute_initial_window_rect(fhd, 2.0);
        assert_eq!((w2, h2), (1728, 936));
    }
}
