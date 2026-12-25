use std::cell::RefCell;
use std::ffi::OsStr;
use std::os::windows::ffi::OsStrExt;
use std::rc::Rc;

use presstrans_core::{Point, Rect, RgbaImage};
use presstrans_platform::{capture_rect, enumerate_monitors};
use windows::core::w;
use windows::Win32::Foundation::{HWND, LPARAM, LRESULT, WPARAM};
use windows::Win32::Graphics::Direct2D::Common::{
    D2D1_ALPHA_MODE_IGNORE, D2D1_PIXEL_FORMAT, D2D_POINT_2F, D2D_RECT_F, D2D_SIZE_U,
};
use windows::Win32::Graphics::Direct2D::{
    ID2D1Bitmap, ID2D1HwndRenderTarget, ID2D1SolidColorBrush, D2D1_BITMAP_INTERPOLATION_MODE_NEAREST_NEIGHBOR,
    D2D1_BITMAP_PROPERTIES, D2D1_DRAW_TEXT_OPTIONS_CLIP, D2D1_HWND_RENDER_TARGET_PROPERTIES,
    D2D1_PRESENT_OPTIONS_IMMEDIATELY, D2D1_RENDER_TARGET_PROPERTIES, D2D1_RENDER_TARGET_TYPE_DEFAULT,
    D2D1_ROUNDED_RECT,
};
use windows::Win32::Graphics::DirectWrite::{IDWriteTextFormat, DWRITE_FONT_WEIGHT_MEDIUM};
use windows::Win32::Graphics::Dxgi::Common::DXGI_FORMAT_B8G8R8A8_UNORM;
use windows::Win32::Graphics::Gdi::{BeginPaint, EndPaint, InvalidateRect, PAINTSTRUCT};
use windows::Win32::System::LibraryLoader::GetModuleHandleW;
use windows::Win32::UI::Input::KeyboardAndMouse::{ReleaseCapture, SetCapture, VK_ESCAPE};
use windows::Win32::UI::WindowsAndMessaging::{
    CreateWindowExW, DefWindowProcW, DestroyWindow, GetWindowLongPtrW, KillTimer, LoadCursorW,
    RegisterClassExW, SetCursor, SetForegroundWindow, SetTimer, SetWindowLongPtrW, SetWindowPos,
    ShowWindow, GWLP_USERDATA, HCURSOR, HWND_TOPMOST, IDC_CROSS, SWP_NOACTIVATE, SWP_NOMOVE,
    SWP_NOSIZE, SW_HIDE, SW_SHOWNOACTIVATE, WM_ERASEBKGND, WM_KEYDOWN, WM_LBUTTONDOWN,
    WM_LBUTTONUP, WM_MOUSEMOVE, WM_PAINT, WM_RBUTTONDOWN, WM_SETCURSOR, WM_TIMER, WNDCLASSEXW,
    WS_EX_TOOLWINDOW, WS_EX_TOPMOST, WS_POPUP,
};

use super::d2d::{d2d_color, d2d_measuring_mode, D2DResources};

const SETTLE_TIMER_ID: usize = 81;

struct CachedResources {
    target: ID2D1HwndRenderTarget,
    desktop_bmp: Option<ID2D1Bitmap>,
    scrim_brush: ID2D1SolidColorBrush,
    inner_brush: ID2D1SolidColorBrush,
    accent_brush: ID2D1SolidColorBrush,
    white_brush: ID2D1SolidColorBrush,
    pill_bg: ID2D1SolidColorBrush,
    pill_border: ID2D1SolidColorBrush,
    pill_fmt: Option<IDWriteTextFormat>,
}

struct MonitorSurface {
    hwnd: HWND,
    bounds: Rect,
    scale: f64,
    gpu: Option<CachedResources>,
    last_local_rect: Option<Rect>,
}

type FinishCallback = Box<dyn FnMut(Option<Rect>)>;

struct SelectionShared {
    d2d: Rc<D2DResources>,
    cross_cursor: Option<HCURSOR>,
    surfaces: Vec<MonitorSurface>,
    anchor_screen: Option<Point>,
    current_screen: Option<Point>,
    hint_label: String,
    active: bool,
    pending_rect: Option<Rect>,
    callback: Option<FinishCallback>,
}

/// Multi-monitor full-screen region crosshair selector using GPU `ID2D1HwndRenderTarget` and coalesced `WM_PAINT`.
pub struct RegionSelectionController {
    shared: Rc<RefCell<SelectionShared>>,
}

impl RegionSelectionController {
    pub fn new(d2d: Rc<D2DResources>) -> Self {
        let cross_cursor = unsafe { LoadCursorW(None, IDC_CROSS).ok() };
        Self {
            shared: Rc::new(RefCell::new(SelectionShared {
                d2d,
                cross_cursor,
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

        // Capture each monitor snapshot BEFORE creating or showing overlay windows.
        let captures: Vec<(Rect, f64, Option<RgbaImage>)> = monitors
            .iter()
            .map(|m| (m.bounds, m.scale.max(1.0), capture_rect(m.bounds)))
            .collect();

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
            let cross = self.shared.borrow().cross_cursor.unwrap_or_default();
            let wc = WNDCLASSEXW {
                cbSize: std::mem::size_of::<WNDCLASSEXW>() as u32,
                lpfnWndProc: Some(select_wnd_proc),
                hInstance: hinstance.into(),
                hCursor: cross,
                lpszClassName: class_name,
                ..Default::default()
            };
            let _ = RegisterClassExW(&wc);

            let d2d = Rc::clone(&self.shared.borrow().d2d);
            for (bounds, scale, snapshot) in captures {
                let x = bounds.min_x().round() as i32;
                let y = bounds.min_y().round() as i32;
                let w = bounds.width.round().max(1.0) as i32;
                let h = bounds.height.round().max(1.0) as i32;
                let Ok(hwnd) = CreateWindowExW(
                    WS_EX_TOOLWINDOW | WS_EX_TOPMOST,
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
                let gpu = create_gpu_resources(
                    &d2d,
                    hwnd,
                    w as u32,
                    h as u32,
                    scale,
                    snapshot.as_ref(),
                );
                let raw = Rc::into_raw(Rc::clone(&self.shared)) as isize;
                SetWindowLongPtrW(hwnd, GWLP_USERDATA, raw);
                self.shared.borrow_mut().surfaces.push(MonitorSurface {
                    hwnd,
                    bounds,
                    scale,
                    gpu,
                    last_local_rect: None,
                });
            }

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
                let _ = InvalidateRect(surf.hwnd, None, false);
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
        unsafe {
            cleanup_windows(&self.shared);
        }
    }
}

unsafe fn create_gpu_resources(
    d2d: &D2DResources,
    hwnd: HWND,
    width: u32,
    height: u32,
    scale: f64,
    snapshot: Option<&RgbaImage>,
) -> Option<CachedResources> {
    let rt_props = D2D1_RENDER_TARGET_PROPERTIES {
        r#type: D2D1_RENDER_TARGET_TYPE_DEFAULT,
        pixelFormat: D2D1_PIXEL_FORMAT {
            format: DXGI_FORMAT_B8G8R8A8_UNORM,
            alphaMode: D2D1_ALPHA_MODE_IGNORE,
        },
        dpiX: 96.0,
        dpiY: 96.0,
        ..Default::default()
    };
    let hwnd_props = D2D1_HWND_RENDER_TARGET_PROPERTIES {
        hwnd,
        pixelSize: D2D_SIZE_U { width, height },
        presentOptions: D2D1_PRESENT_OPTIONS_IMMEDIATELY,
    };
    let target = d2d
        .d2d_factory
        .CreateHwndRenderTarget(&rt_props, &hwnd_props)
        .ok()?;

    let desktop_bmp = snapshot.and_then(|img| {
        if !img.is_valid() {
            return None;
        }
        let bgra = rgba_to_bgra_opaque(&img.data);
        let bmp_props = D2D1_BITMAP_PROPERTIES {
            pixelFormat: D2D1_PIXEL_FORMAT {
                format: DXGI_FORMAT_B8G8R8A8_UNORM,
                alphaMode: D2D1_ALPHA_MODE_IGNORE,
            },
            dpiX: 96.0,
            dpiY: 96.0,
        };
        target
            .CreateBitmap(
                D2D_SIZE_U {
                    width: img.width,
                    height: img.height,
                },
                Some(bgra.as_ptr().cast()),
                img.width * 4,
                &bmp_props,
            )
            .ok()
    });

    let scrim_brush = target
        .CreateSolidColorBrush(&d2d_color(0.0, 0.0, 0.0, 0.24), None)
        .ok()?;
    let inner_brush = target
        .CreateSolidColorBrush(&d2d_color(1.0, 1.0, 1.0, 0.65), None)
        .ok()?;
    let accent_brush = target
        .CreateSolidColorBrush(&d2d_color(0.15, 0.45, 0.96, 0.96), None)
        .ok()?;
    let white_brush = target
        .CreateSolidColorBrush(&d2d_color(1.0, 1.0, 1.0, 1.0), None)
        .ok()?;
    let pill_bg = target
        .CreateSolidColorBrush(&d2d_color(0.0, 0.0, 0.0, 0.78), None)
        .ok()?;
    let pill_border = target
        .CreateSolidColorBrush(&d2d_color(1.0, 1.0, 1.0, 0.22), None)
        .ok()?;
    let pill_fmt = d2d
        .create_text_format(
            "Microsoft YaHei UI",
            (12.0 * scale as f32).max(12.0),
            DWRITE_FONT_WEIGHT_MEDIUM,
        )
        .ok();

    Some(CachedResources {
        target,
        desktop_bmp,
        scrim_brush,
        inner_brush,
        accent_brush,
        white_brush,
        pill_bg,
        pill_border,
        pill_fmt,
    })
}

fn rgba_to_bgra_opaque(rgba: &[u8]) -> Vec<u8> {
    let mut out = vec![255u8; rgba.len()];
    for (src, dst) in rgba
        .as_chunks::<4>()
        .0
        .iter()
        .zip(out.as_chunks_mut::<4>().0.iter_mut())
    {
        dst[0] = src[2];
        dst[1] = src[1];
        dst[2] = src[0];
        dst[3] = 255;
    }
    out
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

fn invalidate_dirty_surfaces(shared: &Rc<RefCell<SelectionShared>>) {
    let mut st = shared.borrow_mut();
    if !st.active {
        return;
    }
    let global_rect = active_selection_rect(&st).filter(|r| r.width > 1.0 && r.height > 1.0);
    for surf in &mut st.surfaces {
        let local_rect = global_rect.and_then(|gr| {
            let clipped = gr.intersection(surf.bounds)?;
            Some(Rect::new(
                clipped.min_x() - surf.bounds.min_x(),
                clipped.min_y() - surf.bounds.min_y(),
                clipped.width,
                clipped.height,
            ))
        });
        if local_rect != surf.last_local_rect {
            surf.last_local_rect = local_rect;
            unsafe {
                let _ = InvalidateRect(surf.hwnd, None, false);
            }
        }
    }
}

unsafe fn paint_surface(shared: &Rc<RefCell<SelectionShared>>, hwnd: HWND) {
    let mut ps = PAINTSTRUCT::default();
    BeginPaint(hwnd, &mut ps);

    let st = shared.borrow();
    if !st.active {
        let _ = EndPaint(hwnd, &ps);
        return;
    }
    let Some(idx) = st.surfaces.iter().position(|s| s.hwnd == hwnd) else {
        let _ = EndPaint(hwnd, &ps);
        return;
    };
    let surf = &st.surfaces[idx];
    let Some(gpu) = surf.gpu.as_ref() else {
        let _ = EndPaint(hwnd, &ps);
        return;
    };

    let fw = surf.bounds.width.round().max(1.0) as f32;
    let fh = surf.bounds.height.round().max(1.0) as f32;
    let full_rect = D2D_RECT_F {
        left: 0.0,
        top: 0.0,
        right: fw,
        bottom: fh,
    };

    let global_rect = active_selection_rect(&st).filter(|r| r.width > 1.0 && r.height > 1.0);
    let local_rect = global_rect.and_then(|gr| {
        let clipped = gr.intersection(surf.bounds)?;
        Some(Rect::new(
            clipped.min_x() - surf.bounds.min_x(),
            clipped.min_y() - surf.bounds.min_y(),
            clipped.width,
            clipped.height,
        ))
    });

    let target = &gpu.target;
    target.BeginDraw();
    if let Some(ref bmp) = gpu.desktop_bmp {
        target.DrawBitmap(
            bmp,
            Some(&full_rect),
            1.0,
            D2D1_BITMAP_INTERPOLATION_MODE_NEAREST_NEIGHBOR,
            None,
        );
    } else {
        target.Clear(Some(&d2d_color(0.08, 0.08, 0.10, 1.0)));
    }

    if let Some(lr) = local_rect {
        let l = lr.min_x() as f32;
        let t = lr.min_y() as f32;
        let r = lr.max_x() as f32;
        let b = lr.max_y() as f32;

        if t > 0.0 {
            target.FillRectangle(
                &D2D_RECT_F {
                    left: 0.0,
                    top: 0.0,
                    right: fw,
                    bottom: t,
                },
                &gpu.scrim_brush,
            );
        }
        if b < fh {
            target.FillRectangle(
                &D2D_RECT_F {
                    left: 0.0,
                    top: b,
                    right: fw,
                    bottom: fh,
                },
                &gpu.scrim_brush,
            );
        }
        if l > 0.0 {
            target.FillRectangle(
                &D2D_RECT_F {
                    left: 0.0,
                    top: t,
                    right: l,
                    bottom: b,
                },
                &gpu.scrim_brush,
            );
        }
        if r < fw {
            target.FillRectangle(
                &D2D_RECT_F {
                    left: r,
                    top: t,
                    right: fw,
                    bottom: b,
                },
                &gpu.scrim_brush,
            );
        }

        let sf = surf.scale as f32;
        target.DrawRectangle(
            &D2D_RECT_F {
                left: l + 0.75 * sf,
                top: t + 0.75 * sf,
                right: (r - 0.75 * sf).max(l + 1.0),
                bottom: (b - 0.75 * sf).max(t + 1.0),
            },
            &gpu.inner_brush,
            1.0 * sf,
            None,
        );
        target.DrawRectangle(
            &D2D_RECT_F {
                left: l,
                top: t,
                right: r,
                bottom: b,
            },
            &gpu.accent_brush,
            1.5 * sf,
            None,
        );

        let arm = (10.0 * sf).min((r - l).min(b - t) * 0.3);
        if arm >= 3.0 {
            let sw = 2.5 * sf;
            let draw_corner = |p1x: f32, p1y: f32, cx: f32, cy: f32, p2x: f32, p2y: f32| {
                target.DrawLine(
                    D2D_POINT_2F { x: p1x, y: p1y },
                    D2D_POINT_2F { x: cx, y: cy },
                    &gpu.white_brush,
                    sw,
                    None,
                );
                target.DrawLine(
                    D2D_POINT_2F { x: cx, y: cy },
                    D2D_POINT_2F { x: p2x, y: p2y },
                    &gpu.white_brush,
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
        draw_pill(gpu, &dim_text, l, b + 8.0 * sf, fw, fh, false, sf);
    } else {
        target.FillRectangle(&full_rect, &gpu.scrim_brush);
        if idx == 0 && global_rect.is_none() {
            let sf = surf.scale as f32;
            draw_pill(gpu, &st.hint_label, fw * 0.5, fh * 0.5 - 60.0 * sf, fw, fh, true, sf);
        }
    }

    let _ = target.EndDraw(None, None);
    let _ = EndPaint(hwnd, &ps);
}

#[allow(clippy::too_many_arguments)]
unsafe fn draw_pill(
    gpu: &CachedResources,
    text: &str,
    anchor_x: f32,
    anchor_y: f32,
    bounds_w: f32,
    bounds_h: f32,
    centered: bool,
    scale: f32,
) {
    let Some(ref fmt) = gpu.pill_fmt else {
        return;
    };
    let sf = scale.max(1.0);
    let text_w = (text.chars().count() as f32 * 9.5 * sf + 10.0 * sf).clamp(48.0 * sf, 420.0 * sf);
    let pill_w = (text_w + 14.0 * sf).min(bounds_w - 20.0 * sf);
    let pill_h = 26.0_f32 * sf;

    let x = if centered {
        anchor_x - pill_w * 0.5
    } else {
        anchor_x
    }
    .clamp(10.0 * sf, (bounds_w - pill_w - 10.0 * sf).max(10.0 * sf));
    let mut y = anchor_y;
    if y + pill_h > bounds_h - 10.0 * sf {
        y = (anchor_y - pill_h - 22.0 * sf).max(10.0 * sf);
    }

    let rr = D2D1_ROUNDED_RECT {
        rect: D2D_RECT_F {
            left: x,
            top: y,
            right: x + pill_w,
            bottom: y + pill_h,
        },
        radiusX: 7.0 * sf,
        radiusY: 7.0 * sf,
    };
    gpu.target.FillRoundedRectangle(&rr, &gpu.pill_bg);
    gpu.target
        .DrawRoundedRectangle(&rr, &gpu.pill_border, 0.75 * sf, None);

    let wide: Vec<u16> = OsStr::new(text).encode_wide().collect();
    gpu.target.DrawText(
        &wide,
        fmt,
        &D2D_RECT_F {
            left: x + 10.0 * sf,
            top: y + 4.5 * sf,
            right: x + pill_w - 6.0 * sf,
            bottom: y + pill_h - 2.0 * sf,
        },
        &gpu.white_brush,
        D2D1_DRAW_TEXT_OPTIONS_CLIP,
        d2d_measuring_mode(),
    );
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
        WM_SETCURSOR => {
            if let Some(cur) = _keep.borrow().cross_cursor {
                SetCursor(cur);
                return LRESULT(1);
            }
            DefWindowProcW(hwnd, msg, wparam, lparam)
        }
        WM_PAINT => {
            paint_surface(&_keep, hwnd);
            LRESULT(0)
        }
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
            SetCapture(hwnd);
            {
                let mut st = _keep.borrow_mut();
                st.anchor_screen = Some(pt);
                st.current_screen = Some(pt);
            }
            invalidate_dirty_surfaces(&_keep);
            LRESULT(0)
        }
        WM_MOUSEMOVE => {
            let has_anchor = _keep.borrow().anchor_screen.is_some();
            if has_anchor {
                let pt = client_to_screen(lparam);
                _keep.borrow_mut().current_screen = Some(pt);
                invalidate_dirty_surfaces(&_keep);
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
                {
                    let mut st = _keep.borrow_mut();
                    st.active = false;
                    st.pending_rect = Some(rect);
                }
                for surf in &_keep.borrow().surfaces {
                    let _ = ShowWindow(surf.hwnd, SW_HIDE);
                }
                let _ = SetTimer(hwnd, SETTLE_TIMER_ID, 20, None);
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
