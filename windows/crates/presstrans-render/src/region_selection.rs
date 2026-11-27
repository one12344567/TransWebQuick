use std::cell::RefCell;
use std::ffi::OsStr;
use std::os::windows::ffi::OsStrExt;
use std::rc::Rc;

use presstrans_core::{Point, Rect};
use presstrans_platform::enumerate_monitors;
use windows::core::{w, PCWSTR};
use windows::Win32::Foundation::{HWND, LPARAM, LRESULT, WPARAM};
use windows::Win32::Graphics::Direct2D::Common::D2D_RECT_F;
use windows::Win32::Graphics::Direct2D::D2D1_ROUNDED_RECT;
use windows::Win32::Graphics::DirectWrite::DWRITE_FONT_WEIGHT_MEDIUM;
use windows::Win32::System::LibraryLoader::GetModuleHandleW;
use windows::Win32::UI::Input::KeyboardAndMouse::{
    ReleaseCapture, SetCapture, VK_ESCAPE,
};
use windows::Win32::UI::WindowsAndMessaging::{
    DefWindowProcW, DestroyWindow, GetWindowLongPtrW, KillTimer, LoadCursorW, RegisterClassExW,
    SetCursor, SetForegroundWindow, SetTimer, SetWindowLongPtrW, SetWindowPos, ShowWindow,
    CreateWindowExW, GWLP_USERDATA, HWND_TOPMOST, IDC_CROSS, SWP_NOACTIVATE, SWP_NOMOVE,
    SWP_NOSIZE, SW_SHOWNOACTIVATE, WM_ERASEBKGND, WM_KEYDOWN, WM_LBUTTONDOWN, WM_LBUTTONUP,
    WM_MOUSEMOVE, WM_RBUTTONDOWN, WM_TIMER, WNDCLASSEXW, WS_EX_LAYERED, WS_EX_TOOLWINDOW,
    WS_EX_TOPMOST, WS_POPUP,
};

use super::d2d::{d2d_color, D2DResources};

const SETTLE_TIMER_ID: usize = 81;

struct MonitorSurface {
    hwnd: HWND,
    bounds: Rect,
}

type FinishCallback = Box<dyn FnMut(Option<Rect>)>;

struct SelectionShared {
    d2d: Rc<D2DResources>,
    surfaces: Vec<MonitorSurface>,
    anchor_screen: Option<Point>,
    current_screen: Option<Point>,
    hint_label: String,
    active: bool,
    pending_rect: Option<Rect>,
    callback: Option<FinishCallback>,
}

/// Multi-monitor full-screen region crosshair selector mirroring macOS `RegionSelectionController`.
pub struct RegionSelectionController {
    shared: Rc<RefCell<SelectionShared>>,
}

impl RegionSelectionController {
    pub fn new(d2d: Rc<D2DResources>) -> Self {
        Self {
            shared: Rc::new(RefCell::new(SelectionShared {
                d2d,
                surfaces: Vec::new(),
                anchor_screen: None,
                current_screen: None,
                hint_label: "拖动框选翻译区域 · Esc 取消".to_string(),
                active: false,
                pending_rect: None,
                callback: None,
            })),
        }
    }

    pub fn is_active(&self) -> bool {
        self.shared.borrow().active
    }

    pub fn start(&self, hint_label: &str, callback: impl FnMut(Option<Rect>) + 'static) {
        self.cancel_silently();

        let monitors = enumerate_monitors();
        if monitors.is_empty() {
            let mut cb = callback;
            cb(None);
            return;
        }

        {
            let mut st = self.shared.borrow_mut();
            st.anchor_screen = None;
            st.current_screen = None;
            st.hint_label = hint_label.to_string();
            st.pending_rect = None;
            st.callback = Some(Box::new(callback));
            st.active = true;
        }

        unsafe {
            let Ok(hinstance) = GetModuleHandleW(None) else {
                return;
            };
            let class_name = w!("PressTransRegionSelect");
            let cursor = LoadCursorW(None, IDC_CROSS).ok();
            let wc = WNDCLASSEXW {
                cbSize: std::mem::size_of::<WNDCLASSEXW>() as u32,
                lpfnWndProc: Some(select_wnd_proc),
                hInstance: hinstance.into(),
                hCursor: cursor.unwrap_or_default(),
                lpszClassName: class_name,
                ..Default::default()
            };
            let _ = RegisterClassExW(&wc);

            for mon in &monitors {
                let x = mon.bounds.min_x().round() as i32;
                let y = mon.bounds.min_y().round() as i32;
                let w = mon.bounds.width.round().max(1.0) as i32;
                let h = mon.bounds.height.round().max(1.0) as i32;
                let Ok(hwnd) = CreateWindowExW(
                    WS_EX_LAYERED | WS_EX_TOOLWINDOW | WS_EX_TOPMOST,
                    class_name,
                    w!("PressTransSelect"),
                    WS_POPUP,
                    x,
                    y,
                    w,
                    h,
                    None,
                    None,
                    hinstance,
                    None,
                ) else {
                    continue;
                };
                let raw = Rc::into_raw(Rc::clone(&self.shared)) as isize;
                SetWindowLongPtrW(hwnd, GWLP_USERDATA, raw);
                self.shared.borrow_mut().surfaces.push(MonitorSurface {
                    hwnd,
                    bounds: mon.bounds,
                });
            }

            render_all(&self.shared);
            for surf in &self.shared.borrow().surfaces {
                let _ = SetWindowPos(
                    surf.hwnd,
                    HWND_TOPMOST,
                    0,
                    0,
                    0,
                    0,
                    SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE,
                );
                let _ = ShowWindow(surf.hwnd, SW_SHOWNOACTIVATE);
            }
            if let Some(first) = self.shared.borrow().surfaces.first() {
                let _ = SetForegroundWindow(first.hwnd);
            }
        }
    }

    pub fn cancel(&self) {
        let cb = {
            let mut st = self.shared.borrow_mut();
            st.callback.take()
        };
        self.cancel_silently();
        if let Some(mut cb) = cb {
            cb(None);
        }
    }

    fn cancel_silently(&self) {
        let surfaces = {
            let mut st = self.shared.borrow_mut();
            st.active = false;
            st.anchor_screen = None;
            st.current_screen = None;
            st.pending_rect = None;
            std::mem::take(&mut st.surfaces)
        };
        unsafe {
            let _ = ReleaseCapture();
            for surf in surfaces {
                let _ = KillTimer(surf.hwnd, SETTLE_TIMER_ID);
                let ptr = GetWindowLongPtrW(surf.hwnd, GWLP_USERDATA) as *const RefCell<SelectionShared>;
                if !ptr.is_null() {
                    SetWindowLongPtrW(surf.hwnd, GWLP_USERDATA, 0);
                    drop(Rc::from_raw(ptr));
                }
                let _ = DestroyWindow(surf.hwnd);
            }
        }
    }
}

fn active_selection_rect(st: &SelectionShared) -> Option<Rect> {
    let a = st.anchor_screen?;
    let b = st.current_screen?;
    let x = a.x.min(b.x);
    let y = a.y.min(b.y);
    let w = (a.x - b.x).abs();
    let h = (a.y - b.y).abs();
    Some(Rect::new(x, y, w, h))
}

fn render_all(shared: &Rc<RefCell<SelectionShared>>) {
    let st = shared.borrow();
    if !st.active {
        return;
    }
    let global_rect = active_selection_rect(&st).filter(|r| r.width > 1.0 && r.height > 1.0);
    let hint_text = st.hint_label.clone();
    let d2d = Rc::clone(&st.d2d);

    for (idx, surf) in st.surfaces.iter().enumerate() {
        let win_x = surf.bounds.min_x().round() as i32;
        let win_y = surf.bounds.min_y().round() as i32;
        let win_w = surf.bounds.width.round().max(1.0) as i32;
        let win_h = surf.bounds.height.round().max(1.0) as i32;

        let local_rect = global_rect.and_then(|gr| {
            let clipped = gr.intersection(surf.bounds)?;
            Some(Rect::new(
                clipped.min_x() - surf.bounds.min_x(),
                clipped.min_y() - surf.bounds.min_y(),
                clipped.width,
                clipped.height,
            ))
        });

        let _ = d2d.update_layered_d2d(surf.hwnd, win_x, win_y, win_w, win_h, 255, |target| unsafe {
            let scrim = target.CreateSolidColorBrush(&d2d_color(0.0, 0.0, 0.0, 0.24), None)?;
            let fw = win_w as f32;
            let fh = win_h as f32;

            if let Some(lr) = local_rect {
                let l = lr.min_x() as f32;
                let t = lr.min_y() as f32;
                let r = lr.max_x() as f32;
                let b = lr.max_y() as f32;

                // Top, bottom, left, right scrim bands around clear selection punch-out
                if t > 0.0 {
                    target.FillRectangle(&D2D_RECT_F { left: 0.0, top: 0.0, right: fw, bottom: t }, &scrim);
                }
                if b < fh {
                    target.FillRectangle(&D2D_RECT_F { left: 0.0, top: b, right: fw, bottom: fh }, &scrim);
                }
                if l > 0.0 {
                    target.FillRectangle(&D2D_RECT_F { left: 0.0, top: t, right: l, bottom: b }, &scrim);
                }
                if r < fw {
                    target.FillRectangle(&D2D_RECT_F { left: r, top: t, right: fw, bottom: b }, &scrim);
                }

                // Inner crisp white border
                let inner_brush = target.CreateSolidColorBrush(&d2d_color(1.0, 1.0, 1.0, 0.65), None)?;
                target.DrawRectangle(
                    &D2D_RECT_F {
                        left: l + 0.75,
                        top: t + 0.75,
                        right: (r - 0.75).max(l + 1.0),
                        bottom: (b - 0.75).max(t + 1.0),
                    },
                    &inner_brush,
                    1.0,
                    None,
                );

                // Accent outer border
                let accent = target.CreateSolidColorBrush(&d2d_color(0.15, 0.45, 0.96, 0.96), None)?;
                target.DrawRectangle(&D2D_RECT_F { left: l, top: t, right: r, bottom: b }, &accent, 1.5, None);

                // 4 corner brackets
                let arm = 10.0_f32.min((r - l).min(b - t) * 0.3);
                if arm >= 3.0 {
                    let white = target.CreateSolidColorBrush(&d2d_color(1.0, 1.0, 1.0, 1.0), None)?;
                    let sw = 2.5;
                    let draw_corner = |p1x: f32, p1y: f32, cx: f32, cy: f32, p2x: f32, p2y: f32| {
                        target.DrawLine(
                            windows::Win32::Graphics::Direct2D::Common::D2D_POINT_2F { x: p1x, y: p1y },
                            windows::Win32::Graphics::Direct2D::Common::D2D_POINT_2F { x: cx, y: cy },
                            &white,
                            sw,
                            None,
                        );
                        target.DrawLine(
                            windows::Win32::Graphics::Direct2D::Common::D2D_POINT_2F { x: cx, y: cy },
                            windows::Win32::Graphics::Direct2D::Common::D2D_POINT_2F { x: p2x, y: p2y },
                            &white,
                            sw,
                            None,
                        );
                    };
                    draw_corner(l, t + arm, l, t, l + arm, t);
                    draw_corner(r - arm, t, r, t, r, t + arm);
                    draw_corner(l, b - arm, l, b, l + arm, b);
                    draw_corner(r - arm, b, r, b, r, b - arm);
                }

                let dim_text = format!("{} × {}", lr.width.round() as i32, lr.height.round() as i32);
                draw_pill(target, &d2d, &dim_text, l, b + 8.0, fw, fh, false)?;
            } else {
                target.FillRectangle(&D2D_RECT_F { left: 0.0, top: 0.0, right: fw, bottom: fh }, &scrim);
                if idx == 0 {
                    draw_pill(target, &d2d, &hint_text, fw * 0.5, fh * 0.5 - 60.0, fw, fh, true)?;
                }
            }
            Ok(())
        });
    }
}

#[allow(clippy::too_many_arguments)]
unsafe fn draw_pill(
    target: &windows::Win32::Graphics::Direct2D::ID2D1DCRenderTarget,
    d2d: &D2DResources,
    text: &str,
    anchor_x: f32,
    anchor_y: f32,
    bounds_w: f32,
    bounds_h: f32,
    centered: bool,
) -> Result<(), windows::core::Error> {
    let Ok(fmt) = d2d.create_text_format("Microsoft YaHei UI", 12.0, DWRITE_FONT_WEIGHT_MEDIUM) else {
        return Ok(());
    };
    let text_w = (text.chars().count() as f32 * 10.5 + 8.0).clamp(40.0, 420.0);
    let measured_h = (d2d.measure_text_height(text, text_w, &fmt) as f32).max(16.0);
    let pill_w = (text_w + 16.0).min(bounds_w - 20.0);
    let pill_h = measured_h + 10.0;

    let mut x = if centered { anchor_x - pill_w * 0.5 } else { anchor_x };
    let mut y = anchor_y;
    if y + pill_h > bounds_h - 10.0 {
        y = (anchor_y - pill_h - 22.0).max(10.0);
    }
    x = x.clamp(10.0, (bounds_w - pill_w - 10.0).max(10.0));

    let rr = D2D1_ROUNDED_RECT {
        rect: D2D_RECT_F { left: x, top: y, right: x + pill_w, bottom: y + pill_h },
        radiusX: 7.0,
        radiusY: 7.0,
    };
    let bg = target.CreateSolidColorBrush(&d2d_color(0.0, 0.0, 0.0, 0.78), None)?;
    let border = target.CreateSolidColorBrush(&d2d_color(1.0, 1.0, 1.0, 0.22), None)?;
    let white = target.CreateSolidColorBrush(&d2d_color(1.0, 1.0, 1.0, 1.0), None)?;
    target.FillRoundedRectangle(&rr, &bg);
    target.DrawRoundedRectangle(&rr, &border, 0.75, None);

    let wide: Vec<u16> = OsStr::new(text).encode_wide().collect();
    target.DrawText(
        &wide,
        &fmt,
        &D2D_RECT_F {
            left: x + 10.0,
            top: y + 5.0,
            right: x + pill_w - 8.0,
            bottom: y + pill_h - 4.0,
        },
        &white,
        windows::Win32::Graphics::Direct2D::D2D1_DRAW_TEXT_OPTIONS_CLIP,
        super::d2d::d2d_measuring_mode(),
    );
    Ok(())
}

unsafe extern "system" fn select_wnd_proc(
    hwnd: HWND,
    msg: u32,
    wparam: WPARAM,
    lparam: LPARAM,
) -> LRESULT {
    let ptr = GetWindowLongPtrW(hwnd, GWLP_USERDATA) as *const RefCell<SelectionShared>;
    if ptr.is_null() {
        return DefWindowProcW(hwnd, msg, wparam, lparam);
    }
    let shared = Rc::from_raw(ptr);
    let _keep = Rc::clone(&shared);
    std::mem::forget(shared);

    let client_to_screen = |lp: LPARAM| -> Point {
        let lx = (lp.0 as i32 & 0xFFFF) as i16 as f64;
        let ly = ((lp.0 as i32 >> 16) & 0xFFFF) as i16 as f64;
        let st = _keep.borrow();
        if let Some(surf) = st.surfaces.iter().find(|s| s.hwnd == hwnd) {
            Point::new(surf.bounds.min_x() + lx, surf.bounds.min_y() + ly)
        } else {
            Point::new(lx, ly)
        }
    };

    match msg {
        WM_ERASEBKGND => LRESULT(1),
        WM_KEYDOWN => {
            if wparam.0 == VK_ESCAPE.0 as usize {
                let cb = _keep.borrow_mut().callback.take();
                cleanup_windows(&_keep);
                if let Some(mut cb) = cb {
                    cb(None);
                }
            }
            LRESULT(0)
        }
        WM_RBUTTONDOWN => {
            let cb = _keep.borrow_mut().callback.take();
            cleanup_windows(&_keep);
            if let Some(mut cb) = cb {
                cb(None);
            }
            LRESULT(0)
        }
        WM_LBUTTONDOWN => {
            let pt = client_to_screen(lparam);
            if let Ok(cur) = LoadCursorW(None, IDC_CROSS) {
                SetCursor(cur);
            }
            SetCapture(hwnd);
            {
                let mut st = _keep.borrow_mut();
                st.anchor_screen = Some(pt);
                st.current_screen = Some(pt);
            }
            render_all(&_keep);
            LRESULT(0)
        }
        WM_MOUSEMOVE => {
            if let Ok(cur) = LoadCursorW(None, IDC_CROSS) {
                SetCursor(cur);
            }
            let has_anchor = _keep.borrow().anchor_screen.is_some();
            if has_anchor {
                let pt = client_to_screen(lparam);
                _keep.borrow_mut().current_screen = Some(pt);
                render_all(&_keep);
            }
            LRESULT(0)
        }
        WM_LBUTTONUP => {
            let _ = ReleaseCapture();
            let pt = client_to_screen(lparam);
            let rect = {
                let mut st = _keep.borrow_mut();
                st.current_screen = Some(pt);
                active_selection_rect(&st)
            };
            let valid = rect.filter(|r| r.width >= 24.0 && r.height >= 16.0);
            if let Some(rect) = valid {
                // Hide all scrim windows first and wait 55ms so DWM clears the scrim before capture.
                {
                    let mut st = _keep.borrow_mut();
                    st.active = false;
                    st.pending_rect = Some(rect);
                }
                for surf in &_keep.borrow().surfaces {
                    let _ = ShowWindow(surf.hwnd, windows::Win32::UI::WindowsAndMessaging::SW_HIDE);
                }
                let _ = SetTimer(hwnd, SETTLE_TIMER_ID, 55, None);
            } else {
                let cb = _keep.borrow_mut().callback.take();
                cleanup_windows(&_keep);
                if let Some(mut cb) = cb {
                    cb(None);
                }
            }
            LRESULT(0)
        }
        WM_TIMER => {
            if wparam.0 == SETTLE_TIMER_ID {
                let _ = KillTimer(hwnd, SETTLE_TIMER_ID);
                let (cb, rect) = {
                    let mut st = _keep.borrow_mut();
                    (st.callback.take(), st.pending_rect.take())
                };
                cleanup_windows(&_keep);
                if let Some(mut cb) = cb {
                    cb(rect);
                }
            }
            LRESULT(0)
        }
        _ => DefWindowProcW(hwnd, msg, wparam, lparam),
    }
}

unsafe fn cleanup_windows(shared: &Rc<RefCell<SelectionShared>>) {
    let surfaces = {
        let mut st = shared.borrow_mut();
        st.active = false;
        st.anchor_screen = None;
        st.current_screen = None;
        st.pending_rect = None;
        std::mem::take(&mut st.surfaces)
    };
    let _ = ReleaseCapture();
    for surf in surfaces {
        let _ = KillTimer(surf.hwnd, SETTLE_TIMER_ID);
        let ptr = GetWindowLongPtrW(surf.hwnd, GWLP_USERDATA) as *const RefCell<SelectionShared>;
        if !ptr.is_null() {
            SetWindowLongPtrW(surf.hwnd, GWLP_USERDATA, 0);
            drop(Rc::from_raw(ptr));
        }
        let _ = DestroyWindow(surf.hwnd);
    }
}

#[allow(dead_code)]
fn _pcwstr_unused(_: PCWSTR) {}
