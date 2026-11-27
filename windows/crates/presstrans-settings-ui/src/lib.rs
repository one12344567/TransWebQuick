//! On-demand 5-tab settings window hosted on WebView2 (`wry`).

use std::cell::RefCell;
use std::num::NonZeroIsize;
use std::rc::Rc;

use presstrans_core::UsagePage;
use presstrans_platform::AppPreferences;
use raw_window_handle::{
    DisplayHandle, HandleError, HasDisplayHandle, HasWindowHandle, RawDisplayHandle,
    RawWindowHandle, Win32WindowHandle, WindowHandle, WindowsDisplayHandle,
};
use serde::{Deserialize, Serialize};
use windows::core::w;
use windows::Win32::Foundation::{HWND, LPARAM, LRESULT, RECT, WPARAM};
use windows::Win32::Graphics::Gdi::{GetSysColorBrush, COLOR_WINDOW};
use windows::Win32::System::LibraryLoader::GetModuleHandleW;
use windows::Win32::UI::WindowsAndMessaging::{
    CreateWindowExW, DefWindowProcW, DestroyWindow, GetClientRect, GetWindowLongPtrW,
    RegisterClassExW, SetForegroundWindow, SetWindowLongPtrW, ShowWindow, CS_HREDRAW, CS_VREDRAW,
    CW_USEDEFAULT, GWLP_USERDATA, MINMAXINFO, SW_SHOWNORMAL, WM_CLOSE, WM_DESTROY,
    WM_GETMINMAXINFO, WM_SIZE, WNDCLASSEXW, WS_CLIPCHILDREN, WS_OVERLAPPEDWINDOW,
};
use wry::{Rect as WryRect, WebView, WebViewBuilder};

const HTML_CONTENT: &str = include_str!("ui.html");

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SettingsSnapshot {
    pub prefs: AppPreferences,
    pub configured: bool,
    pub effective_locale: String,
    pub open_manual: bool,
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
    UpdatePrefs {
        prefs: AppPreferences,
    },
    SaveService {
        provider: String,
        base_url: String,
        model: String,
        region_vision_model: String,
        api_key: String,
    },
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
                let _ = ShowWindow(hwnd, SW_SHOWNORMAL);
                let _ = SetForegroundWindow(hwnd);
            }
            self.push_state(snapshot);
            return Ok(());
        }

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
                CW_USEDEFAULT,
                CW_USEDEFAULT,
                760,
                540,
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
            mmi.ptMinTrackSize.x = 660;
            mmi.ptMinTrackSize.y = 450;
            LRESULT(0)
        }
        WM_SIZE => {
            let mut rc = RECT::default();
            if GetClientRect(hwnd, &mut rc).is_ok() {
                if let Some(ref wv) = _keep.borrow().webview {
                    let _ = wv.set_bounds(WryRect {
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
        assert!(HTML_CONTENT.contains("manual_lookup"));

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
    }
}
