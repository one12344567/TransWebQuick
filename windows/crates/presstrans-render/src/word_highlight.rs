use presstrans_core::{HighlightGeometry, Rect, RgbaImage};
use windows::core::w;
use windows::Win32::Foundation::{HWND, LPARAM, LRESULT, WPARAM};
use windows::Win32::Graphics::Direct2D::Common::{D2D_RECT_F as D2D1_RECT_F, D2D_SIZE_F};
use windows::Win32::Graphics::Direct2D::D2D1_ROUNDED_RECT;
use windows::Win32::System::LibraryLoader::GetModuleHandleW;
use windows::Win32::UI::WindowsAndMessaging::{
    CreateWindowExW, DefWindowProcW, DestroyWindow, RegisterClassExW, SetWindowPos, ShowWindow,
    HWND_TOPMOST, SWP_NOACTIVATE, SWP_NOMOVE, SWP_NOSIZE, SW_HIDE, SW_SHOWNOACTIVATE,
    WNDCLASSEXW, WS_EX_LAYERED, WS_EX_NOACTIVATE, WS_EX_TOOLWINDOW, WS_EX_TOPMOST,
    WS_EX_TRANSPARENT, WS_POPUP,
};

use super::d2d::{d2d_color, D2DResources};

/// A click-through visual overlay. It neither edits nor selects text in the originating app.
pub struct WordHighlightWindow {
    hwnd: HWND,
    visible: bool,
}

impl WordHighlightWindow {
    pub fn new() -> Result<Self, windows::core::Error> {
        unsafe {
            let hinstance = GetModuleHandleW(None)?;
            let class_name = w!("PressTransWordHighlight");
            let wc = WNDCLASSEXW {
                cbSize: std::mem::size_of::<WNDCLASSEXW>() as u32,
                lpfnWndProc: Some(highlight_wnd_proc),
                hInstance: hinstance.into(),
                lpszClassName: class_name,
                ..Default::default()
            };
            let _ = RegisterClassExW(&wc);

            let hwnd = CreateWindowExW(
                WS_EX_LAYERED
                    | WS_EX_TRANSPARENT
                    | WS_EX_NOACTIVATE
                    | WS_EX_TOOLWINDOW
                    | WS_EX_TOPMOST,
                class_name,
                w!("PressTransHighlight"),
                WS_POPUP,
                0,
                0,
                1,
                1,
                None,
                None,
                hinstance,
                None,
            )?;

            Ok(Self {
                hwnd,
                visible: false,
            })
        }
    }

    pub fn show(
        &mut self,
        d2d: &D2DResources,
        rects: &[Rect],
        scale: f64,
        precise_mask: Option<&RgbaImage>,
    ) {
        let aligned: Vec<Rect> = rects
            .iter()
            .take(24)
            .filter_map(|&r| {
                if r.width > 1.0 && r.height > 4.0 && r.width < 1600.0 && r.height < 120.0 {
                    HighlightGeometry::aligned(r, scale)
                } else {
                    None
                }
            })
            .collect();

        let Some(first) = aligned.first().copied() else {
            self.hide();
            return;
        };
        let frame = aligned.iter().skip(1).copied().fold(first, Rect::union);
        let x = frame.min_x().floor() as i32;
        let y = frame.min_y().floor() as i32;
        let w = (frame.max_x().ceil() as i32 - x).max(1);
        let h = (frame.max_y().ceil() as i32 - y).max(1);

        let mask_drawn = if let Some(mask) = precise_mask {
            if mask.width as i32 == w && mask.height as i32 == h {
                D2DResources::update_layered_rgba(self.hwnd, x, y, w, h, &mask.data, 255).is_ok()
            } else {
                false
            }
        } else {
            false
        };

        if !mask_drawn {
            let _ = d2d.update_layered_d2d(self.hwnd, x, y, w, h, 255, |target| unsafe {
                let brush =
                    target.CreateSolidColorBrush(&d2d_color(0.96, 0.71, 0.02, 0.95), None)?;
                for rect in &aligned {
                    let local_x = (rect.min_x() - x as f64) as f32 + 0.5;
                    let local_y = (rect.min_y() - y as f64) as f32 + 0.5;
                    let rw = (rect.width as f32 - 1.0).max(1.0);
                    let rh = (rect.height as f32 - 1.0).max(1.0);
                    let rad = 2.0_f32.min(rh * 0.12);
                    let rr = D2D1_ROUNDED_RECT {
                        rect: D2D1_RECT_F {
                            left: local_x,
                            top: local_y,
                            right: local_x + rw,
                            bottom: local_y + rh,
                        },
                        radiusX: rad,
                        radiusY: rad,
                    };
                    target.DrawRoundedRectangle(&rr, &brush, 1.35, None);
                }
                let _ = D2D_SIZE_F::default();
                Ok(())
            });
        }

        unsafe {
            let _ = SetWindowPos(
                self.hwnd,
                HWND_TOPMOST,
                0,
                0,
                0,
                0,
                SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE,
            );
            let _ = ShowWindow(self.hwnd, SW_SHOWNOACTIVATE);
        }
        self.visible = true;
    }

    pub fn hide(&mut self) {
        if !self.visible {
            return;
        }
        unsafe {
            let _ = ShowWindow(self.hwnd, SW_HIDE);
        }
        self.visible = false;
    }
}

impl Drop for WordHighlightWindow {
    fn drop(&mut self) {
        unsafe {
            if !self.hwnd.0.is_null() {
                let _ = DestroyWindow(self.hwnd);
            }
        }
    }
}

unsafe extern "system" fn highlight_wnd_proc(
    hwnd: HWND,
    msg: u32,
    wparam: WPARAM,
    lparam: LPARAM,
) -> LRESULT {
    DefWindowProcW(hwnd, msg, wparam, lparam)
}
