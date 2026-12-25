use std::cell::RefCell;
use std::ffi::OsStr;
use std::os::windows::ffi::OsStrExt;
use std::rc::Rc;
use std::time::Instant;

use presstrans_core::{AnswerParts, DisclosureMotion, LookupPlacement, Point, Rect, Size};
use presstrans_platform::{PopupFont, PopupInk, PopupStyle};
use windows::core::{w, PCWSTR};
use windows::Win32::Foundation::{HWND, LPARAM, LRESULT, POINT, WPARAM};
use windows::Win32::Graphics::Direct2D::Common::{
    D2D1_ALPHA_MODE_PREMULTIPLIED, D2D1_BEZIER_SEGMENT, D2D1_COLOR_F, D2D1_FIGURE_BEGIN_FILLED,
    D2D1_FIGURE_END_CLOSED, D2D_POINT_2F as D2D1_POINT_2F, D2D_RECT_F as D2D1_RECT_F, D2D_SIZE_F,
};
use windows::Win32::Graphics::Direct2D::{
    ID2D1DCRenderTarget, ID2D1Factory1, ID2D1PathGeometry, D2D1_ARC_SEGMENT, D2D1_ARC_SIZE_SMALL,
    D2D1_DRAW_TEXT_OPTIONS_CLIP, D2D1_ROUNDED_RECT, D2D1_SWEEP_DIRECTION_CLOCKWISE,
};
use windows::Win32::Graphics::DirectWrite::{
    DWRITE_FONT_WEIGHT_MEDIUM, DWRITE_FONT_WEIGHT_NORMAL, DWRITE_FONT_WEIGHT_SEMI_BOLD,
    DWRITE_TRIMMING, DWRITE_TRIMMING_GRANULARITY_CHARACTER,
};
use windows::Win32::System::LibraryLoader::GetModuleHandleW;
use windows::Win32::UI::Input::KeyboardAndMouse::{
    TrackMouseEvent, TME_LEAVE, TRACKMOUSEEVENT,
};
use windows::Win32::UI::WindowsAndMessaging::{
    AppendMenuW, CreatePopupMenu, CreateWindowExW, DefWindowProcW, DestroyMenu, DestroyWindow,
    GetCursorPos, GetWindowLongPtrW, KillTimer, RegisterClassExW, SetCursor, SetForegroundWindow,
    SetTimer, SetWindowLongPtrW, SetWindowPos, ShowWindow, TrackPopupMenu, GWLP_USERDATA,
    HWND_TOPMOST, IDC_ARROW, IDC_HAND, LoadCursorW, MA_NOACTIVATE, MF_GRAYED, MF_SEPARATOR,
    MF_STRING, SWP_NOACTIVATE, SWP_NOMOVE, SWP_NOSIZE, SW_HIDE, SW_SHOWNOACTIVATE,
    TPM_LEFTALIGN, TPM_RETURNCMD, TPM_TOPALIGN, WM_ERASEBKGND, WM_LBUTTONDOWN, WM_LBUTTONUP,
    WM_MOUSEACTIVATE, WM_MOUSEMOVE, WM_MOUSEWHEEL, WM_NCHITTEST, WM_TIMER,
    WNDCLASSEXW, WS_EX_LAYERED, WS_EX_NOACTIVATE, WS_EX_TOOLWINDOW, WS_EX_TOPMOST, WS_POPUP,
    HTCLIENT,
};

const WM_MOUSELEAVE: u32 = 0x02A3;

use super::d2d::{d2d_color, D2DResources};

const SHADOW_PAD: f64 = 8.0;
const PANEL_WIDTH: f64 = 380.0;
const BODY_TEXT_WIDTH: f64 = 340.0;
const ANIM_TIMER_ID: usize = 42;
const ANIM_INTERVAL_MS: u32 = 8;

const MENU_COPY_ORIGINAL: u32 = 2001;
const MENU_COPY_FULL: u32 = 2002;
const MENU_COPY_CONTEXT: u32 = 2003;
const MENU_EXPLAIN_FURTHER: u32 = 2004;
const MENU_RETRY_ONLINE: u32 = 2005;

#[derive(Debug, Clone, PartialEq)]
pub struct LookupAppearanceConfig {
    pub style: PopupStyle,
    pub font: PopupFont,
    pub font_size: f64,
    pub ink: PopupInk,
    pub opacity: f64,
    pub dark_mode: bool,
    pub reduce_motion: bool,
}

impl Default for LookupAppearanceConfig {
    fn default() -> Self {
        Self {
            style: PopupStyle::Glass,
            font: PopupFont::System,
            font_size: 20.0,
            ink: PopupInk::Automatic,
            opacity: 0.92,
            dark_mode: false,
            reduce_motion: false,
        }
    }
}

impl LookupAppearanceConfig {
    pub fn font_family(&self) -> &'static str {
        match self.font {
            PopupFont::System => "Microsoft YaHei UI",
            PopupFont::Serif => "Georgia",
            PopupFont::Rounded => "Segoe UI",
        }
    }

    pub fn effective_dark(&self) -> bool {
        self.style == PopupStyle::Graphite || (self.style != PopupStyle::Paper && self.dark_mode)
    }

    pub fn background_rgba(&self) -> (f32, f32, f32, f32) {
        let dark = self.effective_dark();
        let alpha = if self.style == PopupStyle::Glass && !self.reduce_motion {
            self.opacity.clamp(0.80, 1.0) as f32
        } else {
            1.0
        };
        if dark {
            (0.155, 0.158, 0.175, alpha)
        } else if self.style == PopupStyle::Paper {
            (0.992, 0.988, 0.976, 1.0)
        } else {
            (0.985, 0.985, 0.988, alpha)
        }
    }

    pub fn primary_ink_rgb(&self) -> (f32, f32, f32) {
        let dark = self.effective_dark();
        match self.ink {
            PopupInk::Automatic => {
                if dark {
                    (0.95, 0.95, 0.97)
                } else {
                    (0.09, 0.09, 0.11)
                }
            }
            PopupInk::Blue => {
                if dark {
                    (0.64, 0.80, 1.00)
                } else {
                    (0.15, 0.30, 0.48)
                }
            }
            PopupInk::Green => {
                if dark {
                    (0.65, 0.85, 0.72)
                } else {
                    (0.16, 0.35, 0.25)
                }
            }
            PopupInk::Plum => {
                if dark {
                    (0.85, 0.72, 0.94)
                } else {
                    (0.38, 0.23, 0.46)
                }
            }
        }
    }
}

#[derive(Debug, Clone, Default)]
pub struct LookupViewModel {
    pub selection: String,
    pub answer: String,
    pub source: String,
    pub context: String,
    pub message: String,
    pub loading: bool,
    pub complete: bool,
    pub limited: bool,
    pub preview: bool,
    pub expanded: bool,
    pub context_expanded: bool,
    pub offline: bool,
    pub match_note: String,
    pub dictionary_text: String,
    pub dictionary_note: String,
    pub dictionary_expanded: bool,
    pub usage_summary: Option<String>,
    pub online_available: bool,
    pub saved: bool,
}

impl LookupViewModel {
    pub fn answer_parts(&self) -> (String, String) {
        AnswerParts::split(&self.answer)
    }

    pub fn clear(&mut self) {
        *self = Self::default();
    }

    pub fn load_demo(&mut self, english: bool) {
        self.clear();
        self.preview = true;
        self.selection = "That’s a hill to die on.".to_string();
        self.source = if english { "Design preview" } else { "设计预览" }.to_string();
        self.limited = false;
        self.context = "That’s a hill to die on. I would rather keep the discussion open and listen to what the rest of the team thinks.".to_string();
        self.answer = if english {
            "A position worth defending, even at a cost.\n\nA ‘hill to die on’ is a belief someone is prepared to defend firmly. Here, the next sentence suggests the speaker would rather keep the discussion open."
        } else {
            "那是值得坚持到底的立场。\n\n“hill to die on” 指一个人愿意为之坚持、甚至付出代价的立场。结合后文，作者更倾向于开放讨论，而不是为此争执。"
        }
        .to_string();
        self.complete = true;
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum LookupAction {
    Close,
    ToggleDetails,
    ToggleDictionary,
    ToggleContext,
    ToggleFavorite,
    CopyMeaning,
    CopyOriginal,
    CopyFullAnswer,
    CopyContext,
    ExplainFurther,
    RetryOnline,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum HitId {
    Close,
    Explain,
    More,
    Copy,
    Favorite,
    ToggleDictionary,
    ToggleContext,
}

#[derive(Debug, Clone, Copy)]
struct HitZone {
    id: HitId,
    rect: Rect,
}

#[derive(Debug, Clone, Copy)]
pub struct BubbleGeometry {
    pub size: Size,
    pub pointer_x: Option<f64>,
    pub points_up: bool,
    pub tip: f64,
}

impl BubbleGeometry {
    pub fn body_rect(&self) -> Rect {
        let inset = if self.pointer_x.is_some() { self.tip } else { 0.0 };
        Rect::new(
            SHADOW_PAD + 0.5,
            SHADOW_PAD + if self.points_up { inset + 0.5 } else { 0.5 },
            self.size.width - 1.0,
            (self.size.height - inset - 1.0).max(1.0),
        )
    }
}

type ActionCallback = Box<dyn FnMut(LookupAction)>;

struct PanelInner {
    hwnd: HWND,
    d2d: Rc<D2DResources>,
    model: LookupViewModel,
    appearance: LookupAppearanceConfig,
    placement: Option<LookupPlacement>,
    pointer_x: Option<f64>,
    points_up: bool,
    tip: f64,
    scale: f64,
    panel_height: f64,
    height_motion: DisclosureMotion,
    detail_motion: DisclosureMotion,
    context_motion: DisclosureMotion,
    dictionary_motion: DisclosureMotion,
    last_tick: Instant,
    animating: bool,
    visible: bool,
    scroll_offset: f64,
    max_scroll: f64,
    hit_zones: Vec<HitZone>,
    hovered: Option<HitId>,
    pressed: Option<HitId>,
    tracking_mouse: bool,
    on_action: Option<ActionCallback>,
}

pub struct LookupPanelWindow {
    hwnd: HWND,
    inner: Rc<RefCell<PanelInner>>,
}

impl LookupPanelWindow {
    pub const TIP: f64 = 10.0;

    pub fn new(d2d: Rc<D2DResources>) -> Result<Self, windows::core::Error> {
        let inner = Rc::new(RefCell::new(PanelInner {
            hwnd: HWND::default(),
            d2d,
            model: LookupViewModel::default(),
            appearance: LookupAppearanceConfig::default(),
            placement: None,
            pointer_x: None,
            points_up: true,
            tip: Self::TIP,
            scale: 1.0,
            panel_height: LookupPlacement::MINIMUM_BODY_HEIGHT,
            height_motion: DisclosureMotion::new(LookupPlacement::MINIMUM_BODY_HEIGHT),
            detail_motion: DisclosureMotion::new(0.0),
            context_motion: DisclosureMotion::new(0.0),
            dictionary_motion: DisclosureMotion::new(0.0),
            last_tick: Instant::now(),
            animating: false,
            visible: false,
            scroll_offset: 0.0,
            max_scroll: 0.0,
            hit_zones: Vec::new(),
            hovered: None,
            pressed: None,
            tracking_mouse: false,
            on_action: None,
        }));

        unsafe {
            let hinstance = GetModuleHandleW(None)?;
            let class_name = w!("PressTransLookupPanel");
            let wc = WNDCLASSEXW {
                cbSize: std::mem::size_of::<WNDCLASSEXW>() as u32,
                lpfnWndProc: Some(panel_wnd_proc),
                hInstance: hinstance.into(),
                lpszClassName: class_name,
                ..Default::default()
            };
            let _ = RegisterClassExW(&wc);

            let hwnd = CreateWindowExW(
                WS_EX_LAYERED | WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW | WS_EX_TOPMOST,
                class_name,
                w!("PressTrans"),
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

            inner.borrow_mut().hwnd = hwnd;
            let raw_ptr = Rc::into_raw(Rc::clone(&inner)) as isize;
            SetWindowLongPtrW(hwnd, GWLP_USERDATA, raw_ptr);

            Ok(Self { hwnd, inner })
        }
    }

    pub fn hwnd(&self) -> HWND {
        self.hwnd
    }

    pub fn is_visible(&self) -> bool {
        self.inner.borrow().visible
    }

    pub fn set_action_handler(&self, cb: impl FnMut(LookupAction) + 'static) {
        self.inner.borrow_mut().on_action = Some(Box::new(cb));
    }

    pub fn set_appearance(&self, appearance: LookupAppearanceConfig) {
        let mut st = self.inner.borrow_mut();
        st.appearance = appearance;
        if st.visible {
            st.render();
        }
    }

    pub fn model_mut<R>(&self, f: impl FnOnce(&mut LookupViewModel) -> R) -> R {
        let mut st = self.inner.borrow_mut();
        f(&mut st.model)
    }

    pub fn model_snapshot(&self) -> LookupViewModel {
        self.inner.borrow().model.clone()
    }

    pub fn show(&self, anchor: Option<Rect>, screen_work_area: Rect, cursor: Point, scale: f64) {
        let scale = scale.max(1.0);
        let to_dip_rect = |r: Rect| Rect::new(r.x / scale, r.y / scale, r.width / scale, r.height / scale);
        let anchor_dip = anchor.map(to_dip_rect);
        let work_dip = to_dip_rect(screen_work_area);
        let cursor_dip = Point::new(cursor.x / scale, cursor.y / scale);

        let mut st = self.inner.borrow_mut();
        st.stop_animation();
        st.scale = scale;
        st.scroll_offset = 0.0;
        st.hovered = None;
        st.pressed = None;

        let tip = if anchor_dip.is_some() { Self::TIP } else { 0.0 };
        let area = anchor_dip.unwrap_or_else(|| Rect::new(cursor_dip.x, cursor_dip.y, 0.0, 0.0));
        let placement = LookupPlacement::new_top_left(area, work_dip, tip);
        st.tip = tip;
        st.points_up = placement.below;

        let body_h = st.desired_body_height().min(placement.maximum_body_height);
        st.panel_height = body_h;
        let exp = if st.model.expanded { 1.0 } else { 0.0 };
        let ctx_exp = if st.model.context_expanded { 1.0 } else { 0.0 };
        let dict_exp = if st.model.dictionary_expanded { 1.0 } else { 0.0 };
        st.height_motion.snap(body_h);
        st.detail_motion.snap(exp);
        st.context_motion.snap(ctx_exp);
        st.dictionary_motion.snap(dict_exp);
        st.placement = Some(placement);

        let frame = placement.frame(body_h);
        st.pointer_x = anchor_dip.map(|a| (a.mid_x() - frame.min_x()).clamp(32.0, PANEL_WIDTH - 32.0));
        st.visible = true;
        st.render();

        unsafe {
            let _ = SetWindowPos(
                st.hwnd,
                HWND_TOPMOST,
                0,
                0,
                0,
                0,
                SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE,
            );
            let _ = ShowWindow(st.hwnd, SW_SHOWNOACTIVATE);
        }
    }

    pub fn sync_layout(&self, animate_disclosure: bool) {
        let mut st = self.inner.borrow_mut();
        if !st.visible {
            return;
        }
        let Some(placement) = st.placement else {
            return;
        };
        let target_h = st.desired_body_height().min(placement.maximum_body_height);
        let exp = if st.model.expanded { 1.0 } else { 0.0 };
        let ctx_exp = if st.model.context_expanded { 1.0 } else { 0.0 };
        let dict_exp = if st.model.dictionary_expanded { 1.0 } else { 0.0 };
        st.height_motion.retarget(target_h);
        st.detail_motion.retarget(exp);
        st.context_motion.retarget(ctx_exp);
        st.dictionary_motion.retarget(dict_exp);

        if !st.model.expanded {
            st.scroll_offset = 0.0;
        }

        if (animate_disclosure || st.animating) && !st.appearance.reduce_motion {
            if !st.animating {
                st.animating = true;
                st.last_tick = Instant::now();
                unsafe {
                    let _ = SetTimer(st.hwnd, ANIM_TIMER_ID, ANIM_INTERVAL_MS, None);
                }
            }
        } else {
            st.snap_all();
            st.render();
        }
    }

    pub fn hide(&self) {
        let mut st = self.inner.borrow_mut();
        st.stop_animation();
        if st.visible {
            unsafe {
                let _ = ShowWindow(st.hwnd, SW_HIDE);
            }
            st.visible = false;
        }
        st.placement = None;
        st.scroll_offset = 0.0;
        st.hovered = None;
        st.pressed = None;
        st.model.clear();
    }
}

impl Drop for LookupPanelWindow {
    fn drop(&mut self) {
        unsafe {
            if !self.hwnd.0.is_null() {
                let ptr = SetWindowLongPtrW(self.hwnd, GWLP_USERDATA, 0);
                if ptr != 0 {
                    drop(Rc::from_raw(ptr as *const RefCell<PanelInner>));
                }
                let _ = DestroyWindow(self.hwnd);
            }
        }
    }
}

impl PanelInner {
    fn stop_animation(&mut self) {
        if self.animating {
            unsafe {
                let _ = KillTimer(self.hwnd, ANIM_TIMER_ID);
            }
            self.animating = false;
        }
    }

    fn snap_all(&mut self) {
        self.stop_animation();
        self.height_motion.snap(self.height_motion.target());
        self.detail_motion.snap(self.detail_motion.target());
        self.context_motion.snap(self.context_motion.target());
        self.dictionary_motion.snap(self.dictionary_motion.target());
        self.panel_height = self.height_motion.value();
    }

    fn advance_animation(&mut self) {
        let now = Instant::now();
        let dt = now.duration_since(self.last_tick).as_secs_f64().clamp(0.0, 0.05);
        self.last_tick = now;

        self.height_motion.advance(dt);
        self.detail_motion.advance(dt);
        self.context_motion.advance(dt);
        self.dictionary_motion.advance(dt);

        if (self.height_motion.value() - self.height_motion.target()).abs() < 0.15
            && self.height_motion.velocity().abs() < 2.0
            && self.detail_motion.settled()
            && self.context_motion.settled()
            && self.dictionary_motion.settled()
        {
            self.snap_all();
        } else {
            self.panel_height = self.height_motion.value();
        }
        self.render();
    }

    fn desired_body_height(&self) -> f64 {
        let parts = self.model.answer_parts();
        let family = self.appearance.font_family();
        let size = self.appearance.font_size.clamp(16.0, 24.0) as f32;

        let mut result = 115.0; // padding + header + divider + toolbar
        if self.model.loading && self.model.answer.is_empty() {
            result += 28.0;
        }
        if let Ok(fmt) = self
            .d2d
            .create_text_format(family, size, DWRITE_FONT_WEIGHT_MEDIUM)
        {
            result += self
                .d2d
                .measure_text_height(&parts.0, BODY_TEXT_WIDTH as f32, &fmt);
        }

        if self.model.expanded {
            let mut sections: Vec<f64> = Vec::new();
            let explain_size = (size * 0.70).max(12.0);
            if !parts.1.is_empty() {
                if let Ok(fmt) =
                    self.d2d
                        .create_text_format(family, explain_size, DWRITE_FONT_WEIGHT_NORMAL)
                {
                    sections.push(self.d2d.measure_text_height(
                        &parts.1,
                        BODY_TEXT_WIDTH as f32,
                        &fmt,
                    ));
                }
            }
            if !self.model.match_note.is_empty() {
                if let Ok(fmt) = self.d2d.create_text_format(
                    "Microsoft YaHei UI",
                    11.0,
                    DWRITE_FONT_WEIGHT_NORMAL,
                ) {
                    sections.push(self.d2d.measure_text_height(
                        &self.model.match_note,
                        BODY_TEXT_WIDTH as f32,
                        &fmt,
                    ));
                }
            }
            if !self.model.dictionary_text.is_empty() {
                let mut h = 32.0;
                if self.model.dictionary_expanded {
                    if let Ok(fmt) = self.d2d.create_text_format(
                        "Microsoft YaHei UI",
                        12.0,
                        DWRITE_FONT_WEIGHT_NORMAL,
                    ) {
                        h += 12.0
                            + self.d2d.measure_text_height(
                                &self.model.dictionary_text,
                                BODY_TEXT_WIDTH as f32,
                                &fmt,
                            );
                    }
                    if !self.model.dictionary_note.is_empty() {
                        if let Ok(fmt) = self.d2d.create_text_format(
                            "Microsoft YaHei UI",
                            11.0,
                            DWRITE_FONT_WEIGHT_NORMAL,
                        ) {
                            h += 6.0
                                + self.d2d.measure_text_height(
                                    &self.model.dictionary_note,
                                    BODY_TEXT_WIDTH as f32,
                                    &fmt,
                                );
                        }
                    }
                }
                sections.push(h);
            }
            if !self.model.context.is_empty() {
                let mut h = 32.0;
                if self.model.context_expanded {
                    if let Ok(fmt) = self.d2d.create_text_format(
                        "Microsoft YaHei UI",
                        12.0,
                        DWRITE_FONT_WEIGHT_NORMAL,
                    ) {
                        h += 8.0
                            + self.d2d.measure_text_height(
                                &self.model.context,
                                BODY_TEXT_WIDTH as f32,
                                &fmt,
                            );
                    }
                    if !self.model.source.is_empty() && !self.model.preview {
                        h += 22.0;
                    }
                }
                sections.push(h);
            }
            if self.model.usage_summary.is_some() {
                sections.push(24.0);
            }
            result += sections.iter().sum::<f64>() + (sections.len() as f64) * 14.0;
        }

        if !self.model.message.is_empty()
            && !self.model.loading
            && (self.model.expanded || self.model.answer.is_empty())
        {
            if let Ok(fmt) = self.d2d.create_text_format(
                "Microsoft YaHei UI",
                12.0,
                DWRITE_FONT_WEIGHT_NORMAL,
            ) {
                result += 14.0
                    + self.d2d.measure_text_height(
                        &self.model.message,
                        BODY_TEXT_WIDTH as f32,
                        &fmt,
                    );
            }
        }

        let limit = if self.model.expanded {
            LookupPlacement::EXPANDED_BODY_LIMIT
        } else {
            320.0
        };
        result.clamp(LookupPlacement::MINIMUM_BODY_HEIGHT, limit)
    }

    fn render(&mut self) {
        let Some(placement) = self.placement else {
            return;
        };
        let frame = placement.frame(self.panel_height);
        let geom = BubbleGeometry {
            size: Size::new(frame.width, frame.height),
            pointer_x: self.pointer_x,
            points_up: self.points_up,
            tip: self.tip,
        };

        let scale = self.scale.max(1.0);
        let win_x = ((frame.min_x() - SHADOW_PAD) * scale).round() as i32;
        let win_y = ((frame.min_y() - SHADOW_PAD) * scale).round() as i32;
        let win_w = ((frame.width + SHADOW_PAD * 2.0) * scale).ceil().max(1.0) as i32;
        let win_h = ((frame.height + SHADOW_PAD * 2.0) * scale).ceil().max(1.0) as i32;
        let dpi = (96.0 * scale) as f32;

        let body = geom.body_rect();
        let dark = self.appearance.effective_dark();
        let (bg_r, bg_g, bg_b, bg_a) = self.appearance.background_rgba();
        let (ink_r, ink_g, ink_b) = self.appearance.primary_ink_rgb();
        let sec_col = if dark {
            d2d_color(0.70, 0.71, 0.75, 1.0)
        } else {
            d2d_color(0.42, 0.43, 0.47, 1.0)
        };
        let tert_col = if dark {
            d2d_color(0.52, 0.53, 0.58, 1.0)
        } else {
            d2d_color(0.56, 0.57, 0.61, 1.0)
        };
        let pri_col = d2d_color(ink_r, ink_g, ink_b, 1.0);
        let outline_col = d2d_color(0.0, 0.0, 0.0, if dark { 0.34 } else { 0.14 });
        let rim_col = d2d_color(1.0, 1.0, 1.0, if dark { 0.14 } else { 0.65 });
        let divider_col = if dark {
            d2d_color(1.0, 1.0, 1.0, 0.10)
        } else {
            d2d_color(0.0, 0.0, 0.0, 0.08)
        };
        let hover_bg = if dark {
            d2d_color(1.0, 1.0, 1.0, 0.10)
        } else {
            d2d_color(0.0, 0.0, 0.0, 0.06)
        };
        let press_bg = if dark {
            d2d_color(1.0, 1.0, 1.0, 0.16)
        } else {
            d2d_color(0.0, 0.0, 0.0, 0.11)
        };

        let d2d = Rc::clone(&self.d2d);
        let model = self.model.clone();
        let appearance = self.appearance.clone();
        let detail_p = self.detail_motion.value();
        let dict_p = self.dictionary_motion.value();
        let ctx_p = self.context_motion.value();
        let scroll_offset = self.scroll_offset;
        let hovered = self.hovered;
        let pressed = self.pressed;
        let mut new_hits: Vec<HitZone> = Vec::new();
        let mut computed_max_scroll = 0.0_f64;

        let _ = d2d.update_layered_d2d_dpi(self.hwnd, win_x, win_y, win_w, win_h, dpi, 255, |target| unsafe {
            // Soft outer drop shadow rings
            for step in (1..=4).rev() {
                let expand = step as f32 * 1.5;
                let shadow_alpha = 0.028 * (5 - step) as f32;
                let sb = target.CreateSolidColorBrush(&d2d_color(0.0, 0.0, 0.0, shadow_alpha), None)?;
                let sr = D2D1_ROUNDED_RECT {
                    rect: D2D1_RECT_F {
                        left: body.min_x() as f32 - expand * 0.6,
                        top: body.min_y() as f32 - expand * 0.3 + 2.0,
                        right: body.max_x() as f32 + expand * 0.6,
                        bottom: body.max_y() as f32 + expand * 0.8 + 2.0,
                    },
                    radiusX: 14.0 + expand * 0.4,
                    radiusY: 14.0 + expand * 0.4,
                };
                target.FillRoundedRectangle(&sr, &sb);
            }

            // Curved speech-bubble silhouette fill & border
            if let Ok(path) = build_silhouette_geometry(&d2d.d2d_factory, geom) {
                let bg_brush = target.CreateSolidColorBrush(&d2d_color(bg_r, bg_g, bg_b, bg_a), None)?;
                target.FillGeometry(&path, &bg_brush, None);
                let out_brush = target.CreateSolidColorBrush(&outline_col, None)?;
                target.DrawGeometry(&path, &out_brush, 0.75, None);
            }
            let rim_brush = target.CreateSolidColorBrush(&rim_col, None)?;
            let inner_rr = D2D1_ROUNDED_RECT {
                rect: D2D1_RECT_F {
                    left: body.min_x() as f32 + 0.8,
                    top: body.min_y() as f32 + 0.8,
                    right: body.max_x() as f32 - 0.8,
                    bottom: body.max_y() as f32 - 0.8,
                },
                radiusX: 13.0,
                radiusY: 13.0,
            };
            target.DrawRoundedRectangle(&inner_rr, &rim_brush, 0.5, None);

            let sec_brush = target.CreateSolidColorBrush(&sec_col, None)?;
            let tert_brush = target.CreateSolidColorBrush(&tert_col, None)?;
            let pri_brush = target.CreateSolidColorBrush(&pri_col, None)?;
            let div_brush = target.CreateSolidColorBrush(&divider_col, None)?;
            let hov_brush = target.CreateSolidColorBrush(&hover_bg, None)?;
            let prs_brush = target.CreateSolidColorBrush(&press_bg, None)?;

            let pad_x = 20.0_f64;
            let content_x = body.min_x() + pad_x;
            let content_w = (body.width - pad_x * 2.0).max(40.0);

            // 1. Header: Selection (max 2 lines) + Close button (32x32)
            let header_top = body.min_y() + 14.0;
            let close_rect = Rect::new(
                body.max_x() - pad_x - 32.0,
                header_top - 4.0,
                32.0,
                32.0,
            );
            new_hits.push(HitZone {
                id: HitId::Close,
                rect: close_rect,
            });
            draw_button_bg(target, close_rect, HitId::Close, hovered, pressed, &hov_brush, &prs_brush);
            draw_x_glyph(target, close_rect, &sec_brush);

            let sel_text = if model.selection.is_empty() {
                "未获取文字"
            } else {
                &model.selection
            };
            let sel_fmt = d2d
                .create_text_format("Microsoft YaHei UI", 12.0, DWRITE_FONT_WEIGHT_NORMAL)
                .ok();
            let mut header_h = 32.0_f64;
            if let Some(fmt) = sel_fmt {
                let trimming = DWRITE_TRIMMING {
                    granularity: DWRITE_TRIMMING_GRANULARITY_CHARACTER,
                    delimiter: 0,
                    delimiterCount: 0,
                };
                let _ = fmt.SetTrimming(&trimming, None);
                let sel_w = (content_w - 40.0).max(40.0) as f32;
                let measured = d2d.measure_text_height(sel_text, sel_w, &fmt).min(36.0);
                header_h = measured.max(24.0);
                let sel_rect = D2D1_RECT_F {
                    left: content_x as f32,
                    top: header_top as f32,
                    right: content_x as f32 + sel_w,
                    bottom: (header_top + 36.0) as f32,
                };
                let wide: Vec<u16> = OsStr::new(sel_text).encode_wide().collect();
                target.DrawText(&wide, &fmt, &sel_rect, &sec_brush, D2D1_DRAW_TEXT_OPTIONS_CLIP, super::d2d::d2d_measuring_mode());
            }

            // 2. Toolbar anchored to bottom
            let toolbar_h = 36.0_f64;
            let toolbar_top = body.max_y() - 12.0 - toolbar_h;
            let divider_y = toolbar_top - 5.0;
            target.DrawLine(
                D2D1_POINT_2F {
                    x: content_x as f32,
                    y: divider_y as f32,
                },
                D2D1_POINT_2F {
                    x: (content_x + content_w) as f32,
                    y: divider_y as f32,
                },
                &div_brush,
                0.75,
                None,
            );

            // Explain button (>= 72x36)
            let explain_rect = Rect::new(content_x, toolbar_top, 76.0, 36.0);
            if !model.answer.is_empty() {
                new_hits.push(HitZone {
                    id: HitId::Explain,
                    rect: explain_rect,
                });
                draw_button_bg(target, explain_rect, HitId::Explain, hovered, pressed, &hov_brush, &prs_brush);
            }
            let explain_label = if model.expanded { "收起" } else { "解释" };
            if let Ok(fmt) = d2d.create_text_format("Microsoft YaHei UI", 12.0, DWRITE_FONT_WEIGHT_NORMAL) {
                let label_brush = if model.answer.is_empty() { &tert_brush } else { &sec_brush };
                let wide: Vec<u16> = OsStr::new(explain_label).encode_wide().collect();
                let r = D2D1_RECT_F {
                    left: (explain_rect.min_x() + 8.0) as f32,
                    top: (explain_rect.min_y() + 9.0) as f32,
                    right: (explain_rect.max_x() - 16.0) as f32,
                    bottom: explain_rect.max_y() as f32,
                };
                target.DrawText(&wide, &fmt, &r, label_brush, D2D1_DRAW_TEXT_OPTIONS_CLIP, super::d2d::d2d_measuring_mode());
                draw_chevron_glyph(
                    target,
                    explain_rect.max_x() - 15.0,
                    explain_rect.mid_y(),
                    detail_p * -90.0,
                    label_brush,
                );
            }

            // Offline badge
            if model.offline && !model.answer.is_empty() {
                if let Ok(fmt) = d2d.create_text_format("Microsoft YaHei UI", 10.0, DWRITE_FONT_WEIGHT_NORMAL) {
                    let wide: Vec<u16> = OsStr::new("词典").encode_wide().collect();
                    let r = D2D1_RECT_F {
                        left: (explain_rect.max_x() + 6.0) as f32,
                        top: (toolbar_top + 11.0) as f32,
                        right: (explain_rect.max_x() + 48.0) as f32,
                        bottom: (toolbar_top + 30.0) as f32,
                    };
                    target.DrawText(&wide, &fmt, &r, &tert_brush, D2D1_DRAW_TEXT_OPTIONS_CLIP, super::d2d::d2d_measuring_mode());
                }
            }

            // Copy button (36x36) & More button (36x36)
            let copy_rect = Rect::new(content_x + content_w - 36.0, toolbar_top, 36.0, 36.0);
            if model.complete {
                new_hits.push(HitZone {
                    id: HitId::Copy,
                    rect: copy_rect,
                });
                draw_button_bg(target, copy_rect, HitId::Copy, hovered, pressed, &hov_brush, &prs_brush);
            }
            draw_copy_glyph(target, copy_rect, if model.complete { &sec_brush } else { &tert_brush });

            if !model.preview && !model.selection.is_empty() {
                let rect = Rect::new(copy_rect.min_x() - 40.0, toolbar_top, 36.0, 36.0);
                new_hits.push(HitZone { id: HitId::Favorite, rect });
                draw_button_bg(target, rect, HitId::Favorite, hovered, pressed, &hov_brush, &prs_brush);
                let x = rect.mid_x() as f32;
                let y = rect.mid_y() as f32;
                let ink = if model.saved { &pri_brush } else { &sec_brush };
                let points: [(f32, f32); 6] = [(-5.,-7.), (5.,-7.), (5.,7.), (0.,3.), (-5.,7.), (-5.,-7.)];
                for edge in points.windows(2) {
                    let pos = |(dx,dy)| D2D1_POINT_2F { x: x + dx, y: y + dy };
                    target.DrawLine(pos(edge[0]), pos(edge[1]), ink, 1.5, None);
                }
                if model.saved {
                    target.FillRectangle(&D2D1_RECT_F { left: x-5., top: y-7., right: x+5., bottom: y+3. }, ink);
                }
            }
            let show_more = model.expanded || (!model.message.is_empty() && model.answer.is_empty());
            if show_more {
                let more_rect = Rect::new(copy_rect.min_x() - 80.0, toolbar_top, 36.0, 36.0);
                new_hits.push(HitZone {
                    id: HitId::More,
                    rect: more_rect,
                });
                draw_button_bg(target, more_rect, HitId::More, hovered, pressed, &hov_brush, &prs_brush);
                draw_ellipsis_glyph(target, more_rect, &sec_brush);
            }

            // 3. Scrollable content area between header and divider
            let scroll_top = header_top + header_h + 8.0;
            let scroll_bottom = (divider_y - 8.0).max(scroll_top + 10.0);
            let viewport_h = scroll_bottom - scroll_top;

            let clip_rect = D2D1_RECT_F {
                left: body.min_x() as f32,
                top: scroll_top as f32,
                right: body.max_x() as f32,
                bottom: scroll_bottom as f32,
            };
            target.PushAxisAlignedClip(&clip_rect, windows::Win32::Graphics::Direct2D::D2D1_ANTIALIAS_MODE_PER_PRIMITIVE);

            let mut cursor_y = scroll_top - scroll_offset;
            let parts = model.answer_parts();
            let w_f32 = content_w as f32;

            if model.loading && model.answer.is_empty() {
                if let Ok(fmt) = d2d.create_text_format("Microsoft YaHei UI", 13.0, DWRITE_FONT_WEIGHT_NORMAL) {
                    let wide: Vec<u16> = OsStr::new("正在查询…").encode_wide().collect();
                    let r = D2D1_RECT_F {
                        left: content_x as f32,
                        top: (cursor_y + 4.0) as f32,
                        right: content_x as f32 + w_f32,
                        bottom: (cursor_y + 28.0) as f32,
                    };
                    target.DrawText(&wide, &fmt, &r, &sec_brush, D2D1_DRAW_TEXT_OPTIONS_CLIP, super::d2d::d2d_measuring_mode());
                    cursor_y += 28.0;
                }
            }

            if !parts.0.is_empty() {
                let meaning_size = appearance.font_size.clamp(16.0, 24.0) as f32;
                if let Ok(fmt) = d2d.create_text_format(
                    appearance.font_family(),
                    meaning_size,
                    DWRITE_FONT_WEIGHT_MEDIUM,
                ) {
                    let h = d2d.measure_text_height(&parts.0, w_f32, &fmt);
                    let wide: Vec<u16> = OsStr::new(&parts.0).encode_wide().collect();
                    let r = D2D1_RECT_F {
                        left: content_x as f32,
                        top: cursor_y as f32,
                        right: content_x as f32 + w_f32,
                        bottom: (cursor_y + h + 4.0) as f32,
                    };
                    target.DrawText(&wide, &fmt, &r, &pri_brush, D2D1_DRAW_TEXT_OPTIONS_CLIP, super::d2d::d2d_measuring_mode());
                    cursor_y += h;
                }
            }

            if detail_p > 0.01 {
                cursor_y += 14.0 * detail_p;
                let mut detail_y = cursor_y;
                if !parts.1.is_empty() {
                    let exp_size = (appearance.font_size as f32 * 0.70).max(12.0);
                    if let Ok(fmt) = d2d.create_text_format(
                        appearance.font_family(),
                        exp_size,
                        DWRITE_FONT_WEIGHT_NORMAL,
                    ) {
                        let h = d2d.measure_text_height(&parts.1, w_f32, &fmt);
                        let wide: Vec<u16> = OsStr::new(&parts.1).encode_wide().collect();
                        let r = D2D1_RECT_F {
                            left: content_x as f32,
                            top: detail_y as f32,
                            right: content_x as f32 + w_f32,
                            bottom: (detail_y + h + 4.0) as f32,
                        };
                        target.DrawText(&wide, &fmt, &r, &sec_brush, D2D1_DRAW_TEXT_OPTIONS_CLIP, super::d2d::d2d_measuring_mode());
                        detail_y += h + 14.0;
                    }
                }
                if !model.match_note.is_empty() {
                    if let Ok(fmt) = d2d.create_text_format("Microsoft YaHei UI", 11.0, DWRITE_FONT_WEIGHT_NORMAL) {
                        let h = d2d.measure_text_height(&model.match_note, w_f32, &fmt);
                        let wide: Vec<u16> = OsStr::new(&model.match_note).encode_wide().collect();
                        let r = D2D1_RECT_F {
                            left: content_x as f32,
                            top: detail_y as f32,
                            right: content_x as f32 + w_f32,
                            bottom: (detail_y + h + 2.0) as f32,
                        };
                        target.DrawText(&wide, &fmt, &r, &sec_brush, D2D1_DRAW_TEXT_OPTIONS_CLIP, super::d2d::d2d_measuring_mode());
                        detail_y += h + 14.0;
                    }
                }
                if !model.dictionary_text.is_empty() {
                    let row_rect = Rect::new(content_x, detail_y, content_w, 32.0);
                    if model.expanded && row_rect.max_y() > scroll_top && row_rect.min_y() < scroll_bottom {
                        new_hits.push(HitZone {
                            id: HitId::ToggleDictionary,
                            rect: row_rect,
                        });
                    }
                    draw_disclosure_row(target, &d2d, row_rect, "词典参考", dict_p, HitId::ToggleDictionary, hovered, pressed, &hov_brush, &prs_brush, &sec_brush);
                    detail_y += 32.0;
                    if dict_p > 0.01 {
                        detail_y += 6.0 * dict_p;
                        if let Ok(fmt) = d2d.create_text_format("Microsoft YaHei UI", 12.0, DWRITE_FONT_WEIGHT_NORMAL) {
                            let h = d2d.measure_text_height(&model.dictionary_text, w_f32, &fmt);
                            let wide: Vec<u16> = OsStr::new(&model.dictionary_text).encode_wide().collect();
                            let r = D2D1_RECT_F {
                                left: content_x as f32,
                                top: detail_y as f32,
                                right: content_x as f32 + w_f32,
                                bottom: (detail_y + h * dict_p + 2.0) as f32,
                            };
                            target.DrawText(&wide, &fmt, &r, &sec_brush, D2D1_DRAW_TEXT_OPTIONS_CLIP, super::d2d::d2d_measuring_mode());
                            detail_y += h * dict_p;
                        }
                        if !model.dictionary_note.is_empty() {
                            if let Ok(fmt) = d2d.create_text_format("Microsoft YaHei UI", 11.0, DWRITE_FONT_WEIGHT_NORMAL) {
                                let h = d2d.measure_text_height(&model.dictionary_note, w_f32, &fmt);
                                let wide: Vec<u16> = OsStr::new(&model.dictionary_note).encode_wide().collect();
                                let r = D2D1_RECT_F {
                                    left: content_x as f32,
                                    top: (detail_y + 4.0) as f32,
                                    right: content_x as f32 + w_f32,
                                    bottom: (detail_y + 4.0 + h * dict_p + 2.0) as f32,
                                };
                                target.DrawText(&wide, &fmt, &r, &tert_brush, D2D1_DRAW_TEXT_OPTIONS_CLIP, super::d2d::d2d_measuring_mode());
                                detail_y += (4.0 + h) * dict_p;
                            }
                        }
                    }
                    detail_y += 12.0;
                }
                if !model.context.is_empty() {
                    let row_rect = Rect::new(content_x, detail_y, content_w, 32.0);
                    if model.expanded && row_rect.max_y() > scroll_top && row_rect.min_y() < scroll_bottom {
                        new_hits.push(HitZone {
                            id: HitId::ToggleContext,
                            rect: row_rect,
                        });
                    }
                    draw_disclosure_row(target, &d2d, row_rect, "上下文", ctx_p, HitId::ToggleContext, hovered, pressed, &hov_brush, &prs_brush, &sec_brush);
                    detail_y += 32.0;
                    if ctx_p > 0.01 {
                        detail_y += 6.0 * ctx_p;
                        if !model.source.is_empty() && !model.preview {
                            let src_line = if model.limited {
                                format!("{} · 上下文有限", model.source)
                            } else {
                                model.source.clone()
                            };
                            if let Ok(fmt) = d2d.create_text_format("Microsoft YaHei UI", 11.0, DWRITE_FONT_WEIGHT_NORMAL) {
                                let wide: Vec<u16> = OsStr::new(&src_line).encode_wide().collect();
                                let r = D2D1_RECT_F {
                                    left: content_x as f32,
                                    top: detail_y as f32,
                                    right: content_x as f32 + w_f32,
                                    bottom: (detail_y + 18.0) as f32,
                                };
                                target.DrawText(&wide, &fmt, &r, &tert_brush, D2D1_DRAW_TEXT_OPTIONS_CLIP, super::d2d::d2d_measuring_mode());
                                detail_y += 20.0 * ctx_p;
                            }
                        }
                        if let Ok(fmt) = d2d.create_text_format("Microsoft YaHei UI", 12.0, DWRITE_FONT_WEIGHT_NORMAL) {
                            let h = d2d.measure_text_height(&model.context, w_f32, &fmt);
                            let wide: Vec<u16> = OsStr::new(&model.context).encode_wide().collect();
                            let r = D2D1_RECT_F {
                                left: content_x as f32,
                                top: detail_y as f32,
                                right: content_x as f32 + w_f32,
                                bottom: (detail_y + h * ctx_p + 2.0) as f32,
                            };
                            target.DrawText(&wide, &fmt, &r, &sec_brush, D2D1_DRAW_TEXT_OPTIONS_CLIP, super::d2d::d2d_measuring_mode());
                            detail_y += h * ctx_p;
                        }
                    }
                    detail_y += 12.0;
                }
                if let Some(usage_str) = &model.usage_summary {
                    if let Ok(fmt) = d2d.create_text_format("Microsoft YaHei UI", 10.0, DWRITE_FONT_WEIGHT_NORMAL) {
                        let wide: Vec<u16> = OsStr::new(usage_str).encode_wide().collect();
                        let r = D2D1_RECT_F {
                            left: content_x as f32,
                            top: detail_y as f32,
                            right: content_x as f32 + w_f32,
                            bottom: (detail_y + 20.0) as f32,
                        };
                        target.DrawText(&wide, &fmt, &r, &tert_brush, D2D1_DRAW_TEXT_OPTIONS_CLIP, super::d2d::d2d_measuring_mode());
                        detail_y += 22.0;
                    }
                }
                cursor_y = detail_y;
            }

            if !model.message.is_empty() && !model.loading && (model.expanded || model.answer.is_empty()) {
                cursor_y += 12.0;
                if let Ok(fmt) = d2d.create_text_format("Microsoft YaHei UI", 12.0, DWRITE_FONT_WEIGHT_NORMAL) {
                    let h = d2d.measure_text_height(&model.message, w_f32, &fmt);
                    let wide: Vec<u16> = OsStr::new(&model.message).encode_wide().collect();
                    let r = D2D1_RECT_F {
                        left: content_x as f32,
                        top: cursor_y as f32,
                        right: content_x as f32 + w_f32,
                        bottom: (cursor_y + h + 2.0) as f32,
                    };
                    target.DrawText(&wide, &fmt, &r, &sec_brush, D2D1_DRAW_TEXT_OPTIONS_CLIP, super::d2d::d2d_measuring_mode());
                    cursor_y += h;
                }
            }

            let total_content_h = (cursor_y + scroll_offset) - scroll_top;
            computed_max_scroll = (total_content_h - viewport_h).max(0.0);

            target.PopAxisAlignedClip();
            let _ = D2D_SIZE_F::default();
            let _ = D2D1_COLOR_F::default();
            let _ = D2D1_ALPHA_MODE_PREMULTIPLIED;
            Ok(())
        });

        self.hit_zones = new_hits;
        self.max_scroll = computed_max_scroll;
        if self.scroll_offset > self.max_scroll {
            self.scroll_offset = self.max_scroll;
        }
    }

    fn hit_test(&self, x: f64, y: f64) -> Option<HitId> {
        let pt = Point::new(x, y);
        self.hit_zones
            .iter()
            .rev()
            .find(|hz| hz.rect.contains_point(pt))
            .map(|hz| hz.id)
    }

    fn show_more_menu(hwnd: HWND, model: &LookupViewModel) -> Option<LookupAction> {
        unsafe {
            let Ok(menu) = CreatePopupMenu() else {
                return None;
            };
            let append = |id: u32, text: &str, enabled: bool| {
                let mut wide: Vec<u16> = OsStr::new(text).encode_wide().collect();
                wide.push(0);
                let flags = if enabled {
                    MF_STRING
                } else {
                    MF_STRING | MF_GRAYED
                };
                let _ = AppendMenuW(menu, flags, id as usize, PCWSTR(wide.as_ptr()));
            };

            if !model.selection.is_empty() {
                append(MENU_COPY_ORIGINAL, "复制原文", true);
            }
            if !model.answer.is_empty() {
                append(MENU_COPY_FULL, "复制完整释义", true);
            }
            if !model.context.is_empty() {
                append(MENU_COPY_CONTEXT, "复制上下文", true);
            }
            if !model.preview && model.online_available {
                let _ = AppendMenuW(menu, MF_SEPARATOR, 0, None);
                append(MENU_EXPLAIN_FURTHER, "进一步解释", !model.loading);
                append(MENU_RETRY_ONLINE, "重试在线", !model.loading);
            }

            let mut pt = POINT::default();
            let _ = GetCursorPos(&mut pt);
            let _ = SetForegroundWindow(hwnd);
            let cmd = TrackPopupMenu(
                menu,
                TPM_LEFTALIGN | TPM_TOPALIGN | TPM_RETURNCMD,
                pt.x,
                pt.y,
                0,
                hwnd,
                None,
            );
            let _ = DestroyMenu(menu);

            match cmd.0 as u32 {
                MENU_COPY_ORIGINAL => Some(LookupAction::CopyOriginal),
                MENU_COPY_FULL => Some(LookupAction::CopyFullAnswer),
                MENU_COPY_CONTEXT => Some(LookupAction::CopyContext),
                MENU_EXPLAIN_FURTHER => Some(LookupAction::ExplainFurther),
                MENU_RETRY_ONLINE => Some(LookupAction::RetryOnline),
                _ => None,
            }
        }
    }
}

unsafe fn build_silhouette_geometry(
    factory: &ID2D1Factory1,
    geom: BubbleGeometry,
) -> windows::core::Result<ID2D1PathGeometry> {
    let path = factory.CreatePathGeometry()?;
    let sink = path.Open()?;
    let b = geom.body_rect();
    let r = 14.0_f32;
    let left = b.min_x() as f32;
    let top = b.min_y() as f32;
    let right = b.max_x() as f32;
    let bottom = b.max_y() as f32;

    sink.BeginFigure(
        D2D1_POINT_2F {
            x: left + r,
            y: top,
        },
        D2D1_FIGURE_BEGIN_FILLED,
    );

    // Top edge (with optional upward pointer tip)
    if let (Some(px), true) = (geom.pointer_x, geom.points_up) {
        let px = px as f32 + SHADOW_PAD as f32;
        let base = top + 1.0;
        let apex = SHADOW_PAD as f32 + 0.5;
        sink.AddLine(D2D1_POINT_2F {
            x: (px - 12.0).max(left + r),
            y: top,
        });
        sink.AddBezier(&D2D1_BEZIER_SEGMENT {
            point1: D2D1_POINT_2F { x: px - 8.0, y: base },
            point2: D2D1_POINT_2F { x: px - 5.0, y: apex + 4.0 },
            point3: D2D1_POINT_2F { x: px - 3.0, y: apex + 1.0 },
        });
        sink.AddBezier(&D2D1_BEZIER_SEGMENT {
            point1: D2D1_POINT_2F { x: px - 1.0, y: apex },
            point2: D2D1_POINT_2F { x: px + 1.0, y: apex },
            point3: D2D1_POINT_2F { x: px + 3.0, y: apex + 1.0 },
        });
        sink.AddBezier(&D2D1_BEZIER_SEGMENT {
            point1: D2D1_POINT_2F { x: px + 5.0, y: apex + 4.0 },
            point2: D2D1_POINT_2F { x: px + 8.0, y: base },
            point3: D2D1_POINT_2F { x: (px + 12.0).min(right - r), y: top },
        });
    }
    sink.AddLine(D2D1_POINT_2F { x: right - r, y: top });

    // Top-right corner
    sink.AddArc(&D2D1_ARC_SEGMENT {
        point: D2D1_POINT_2F { x: right, y: top + r },
        size: D2D_SIZE_F { width: r, height: r },
        rotationAngle: 0.0,
        sweepDirection: D2D1_SWEEP_DIRECTION_CLOCKWISE,
        arcSize: D2D1_ARC_SIZE_SMALL,
    });

    // Right edge
    sink.AddLine(D2D1_POINT_2F { x: right, y: bottom - r });

    // Bottom-right corner
    sink.AddArc(&D2D1_ARC_SEGMENT {
        point: D2D1_POINT_2F { x: right - r, y: bottom },
        size: D2D_SIZE_F { width: r, height: r },
        rotationAngle: 0.0,
        sweepDirection: D2D1_SWEEP_DIRECTION_CLOCKWISE,
        arcSize: D2D1_ARC_SIZE_SMALL,
    });

    // Bottom edge (with optional downward pointer tip)
    if let (Some(px), false) = (geom.pointer_x, geom.points_up) {
        let px = px as f32 + SHADOW_PAD as f32;
        let base = bottom - 1.0;
        let apex = SHADOW_PAD as f32 + geom.size.height as f32 - 0.5;
        sink.AddLine(D2D1_POINT_2F {
            x: (px + 12.0).min(right - r),
            y: bottom,
        });
        sink.AddBezier(&D2D1_BEZIER_SEGMENT {
            point1: D2D1_POINT_2F { x: px + 8.0, y: base },
            point2: D2D1_POINT_2F { x: px + 5.0, y: apex - 4.0 },
            point3: D2D1_POINT_2F { x: px + 3.0, y: apex - 1.0 },
        });
        sink.AddBezier(&D2D1_BEZIER_SEGMENT {
            point1: D2D1_POINT_2F { x: px + 1.0, y: apex },
            point2: D2D1_POINT_2F { x: px - 1.0, y: apex },
            point3: D2D1_POINT_2F { x: px - 3.0, y: apex - 1.0 },
        });
        sink.AddBezier(&D2D1_BEZIER_SEGMENT {
            point1: D2D1_POINT_2F { x: px - 5.0, y: apex - 4.0 },
            point2: D2D1_POINT_2F { x: px - 8.0, y: base },
            point3: D2D1_POINT_2F { x: (px - 12.0).max(left + r), y: bottom },
        });
    }
    sink.AddLine(D2D1_POINT_2F { x: left + r, y: bottom });

    // Bottom-left corner
    sink.AddArc(&D2D1_ARC_SEGMENT {
        point: D2D1_POINT_2F { x: left, y: bottom - r },
        size: D2D_SIZE_F { width: r, height: r },
        rotationAngle: 0.0,
        sweepDirection: D2D1_SWEEP_DIRECTION_CLOCKWISE,
        arcSize: D2D1_ARC_SIZE_SMALL,
    });

    // Left edge
    sink.AddLine(D2D1_POINT_2F { x: left, y: top + r });

    // Top-left corner
    sink.AddArc(&D2D1_ARC_SEGMENT {
        point: D2D1_POINT_2F { x: left + r, y: top },
        size: D2D_SIZE_F { width: r, height: r },
        rotationAngle: 0.0,
        sweepDirection: D2D1_SWEEP_DIRECTION_CLOCKWISE,
        arcSize: D2D1_ARC_SIZE_SMALL,
    });

    sink.EndFigure(D2D1_FIGURE_END_CLOSED);
    sink.Close()?;
    Ok(path.into())
}

unsafe fn draw_button_bg(
    target: &ID2D1DCRenderTarget,
    rect: Rect,
    id: HitId,
    hovered: Option<HitId>,
    pressed: Option<HitId>,
    hov_brush: &windows::Win32::Graphics::Direct2D::ID2D1SolidColorBrush,
    prs_brush: &windows::Win32::Graphics::Direct2D::ID2D1SolidColorBrush,
) {
    let brush = if pressed == Some(id) {
        Some(prs_brush)
    } else if hovered == Some(id) {
        Some(hov_brush)
    } else {
        None
    };
    if let Some(b) = brush {
        let rr = D2D1_ROUNDED_RECT {
            rect: D2D1_RECT_F {
                left: rect.min_x() as f32,
                top: rect.min_y() as f32,
                right: rect.max_x() as f32,
                bottom: rect.max_y() as f32,
            },
            radiusX: 7.0,
            radiusY: 7.0,
        };
        target.FillRoundedRectangle(&rr, b);
    }
}

#[allow(clippy::too_many_arguments)]
unsafe fn draw_disclosure_row(
    target: &ID2D1DCRenderTarget,
    d2d: &D2DResources,
    rect: Rect,
    title: &str,
    progress: f64,
    id: HitId,
    hovered: Option<HitId>,
    pressed: Option<HitId>,
    hov_brush: &windows::Win32::Graphics::Direct2D::ID2D1SolidColorBrush,
    prs_brush: &windows::Win32::Graphics::Direct2D::ID2D1SolidColorBrush,
    sec_brush: &windows::Win32::Graphics::Direct2D::ID2D1SolidColorBrush,
) {
    draw_button_bg(target, rect, id, hovered, pressed, hov_brush, prs_brush);
    if let Ok(fmt) = d2d.create_text_format("Microsoft YaHei UI", 12.0, DWRITE_FONT_WEIGHT_SEMI_BOLD) {
        let wide: Vec<u16> = OsStr::new(title).encode_wide().collect();
        let r = D2D1_RECT_F {
            left: (rect.min_x() + 6.0) as f32,
            top: (rect.min_y() + 8.0) as f32,
            right: (rect.max_x() - 24.0) as f32,
            bottom: rect.max_y() as f32,
        };
        target.DrawText(&wide, &fmt, &r, sec_brush, D2D1_DRAW_TEXT_OPTIONS_CLIP, super::d2d::d2d_measuring_mode());
        let text_w = (title.chars().count() as f64 * 12.0 + 18.0).min(rect.width - 20.0);
        draw_chevron_glyph(target, rect.min_x() + text_w, rect.mid_y(), progress * 90.0, sec_brush);
    }
}

unsafe fn draw_x_glyph(
    target: &ID2D1DCRenderTarget,
    rect: Rect,
    brush: &windows::Win32::Graphics::Direct2D::ID2D1SolidColorBrush,
) {
    let cx = rect.mid_x() as f32;
    let cy = rect.mid_y() as f32;
    let d = 4.2_f32;
    target.DrawLine(
        D2D1_POINT_2F { x: cx - d, y: cy - d },
        D2D1_POINT_2F { x: cx + d, y: cy + d },
        brush,
        1.4,
        None,
    );
    target.DrawLine(
        D2D1_POINT_2F { x: cx + d, y: cy - d },
        D2D1_POINT_2F { x: cx - d, y: cy + d },
        brush,
        1.4,
        None,
    );
}

unsafe fn draw_chevron_glyph(
    target: &ID2D1DCRenderTarget,
    cx: f64,
    cy: f64,
    angle_deg: f64,
    brush: &windows::Win32::Graphics::Direct2D::ID2D1SolidColorBrush,
) {
    let rad = (angle_deg * std::f64::consts::PI / 180.0) as f32;
    let (s, c) = rad.sin_cos();
    let rot = |dx: f32, dy: f32| D2D1_POINT_2F {
        x: cx as f32 + dx * c - dy * s,
        y: cy as f32 + dx * s + dy * c,
    };
    let p1 = rot(-2.0, -3.5);
    let p2 = rot(2.0, 0.0);
    let p3 = rot(-2.0, 3.5);
    target.DrawLine(p1, p2, brush, 1.35, None);
    target.DrawLine(p2, p3, brush, 1.35, None);
}

unsafe fn draw_ellipsis_glyph(
    target: &ID2D1DCRenderTarget,
    rect: Rect,
    brush: &windows::Win32::Graphics::Direct2D::ID2D1SolidColorBrush,
) {
    let cy = rect.mid_y() as f32;
    let cx = rect.mid_x() as f32;
    for dx in [-4.5_f32, 0.0, 4.5] {
        let rr = D2D1_ROUNDED_RECT {
            rect: D2D1_RECT_F {
                left: cx + dx - 1.2,
                top: cy - 1.2,
                right: cx + dx + 1.2,
                bottom: cy + 1.2,
            },
            radiusX: 1.2,
            radiusY: 1.2,
        };
        target.FillRoundedRectangle(&rr, brush);
    }
}

unsafe fn draw_copy_glyph(
    target: &ID2D1DCRenderTarget,
    rect: Rect,
    brush: &windows::Win32::Graphics::Direct2D::ID2D1SolidColorBrush,
) {
    let cx = rect.mid_x() as f32;
    let cy = rect.mid_y() as f32;
    let back = D2D1_ROUNDED_RECT {
        rect: D2D1_RECT_F {
            left: cx - 5.0,
            top: cy - 6.0,
            right: cx + 3.0,
            bottom: cy + 3.0,
        },
        radiusX: 1.5,
        radiusY: 1.5,
    };
    let front = D2D1_ROUNDED_RECT {
        rect: D2D1_RECT_F {
            left: cx - 2.0,
            top: cy - 3.0,
            right: cx + 6.0,
            bottom: cy + 6.0,
        },
        radiusX: 1.5,
        radiusY: 1.5,
    };
    target.DrawRoundedRectangle(&back, brush, 1.2, None);
    target.DrawRoundedRectangle(&front, brush, 1.2, None);
}

unsafe extern "system" fn panel_wnd_proc(
    hwnd: HWND,
    msg: u32,
    wparam: WPARAM,
    lparam: LPARAM,
) -> LRESULT {
    let ptr = GetWindowLongPtrW(hwnd, GWLP_USERDATA);
    if ptr == 0 {
        return DefWindowProcW(hwnd, msg, wparam, lparam);
    }
    let inner_rc = &*(ptr as *const RefCell<PanelInner>);

    match msg {
        WM_MOUSEACTIVATE => LRESULT(MA_NOACTIVATE as isize),
        WM_ERASEBKGND => LRESULT(1),
        WM_NCHITTEST => LRESULT(HTCLIENT as isize),
        WM_TIMER => {
            if wparam.0 == ANIM_TIMER_ID {
                inner_rc.borrow_mut().advance_animation();
            }
            LRESULT(0)
        }
        WM_MOUSEMOVE => {
            let mut st = inner_rc.borrow_mut();
            let scale = st.scale.max(1.0);
            let x = (lparam.0 as i32 & 0xFFFF) as i16 as f64 / scale;
            let y = ((lparam.0 as i32 >> 16) & 0xFFFF) as i16 as f64 / scale;
            if !st.tracking_mouse {
                let mut tme = TRACKMOUSEEVENT {
                    cbSize: std::mem::size_of::<TRACKMOUSEEVENT>() as u32,
                    dwFlags: TME_LEAVE,
                    hwndTrack: hwnd,
                    dwHoverTime: 0,
                };
                let _ = TrackMouseEvent(&mut tme);
                st.tracking_mouse = true;
            }
            let hit = st.hit_test(x, y);
            let cursor_id = if hit.is_some() { IDC_HAND } else { IDC_ARROW };
            if let Ok(cur) = LoadCursorW(None, cursor_id) {
                SetCursor(cur);
            }
            if st.hovered != hit {
                st.hovered = hit;
                st.render();
            }
            LRESULT(0)
        }
        WM_MOUSELEAVE => {
            let mut st = inner_rc.borrow_mut();
            st.tracking_mouse = false;
            if st.hovered.is_some() || st.pressed.is_some() {
                st.hovered = None;
                st.pressed = None;
                st.render();
            }
            LRESULT(0)
        }
        WM_LBUTTONDOWN => {
            let mut st = inner_rc.borrow_mut();
            let scale = st.scale.max(1.0);
            let x = (lparam.0 as i32 & 0xFFFF) as i16 as f64 / scale;
            let y = ((lparam.0 as i32 >> 16) & 0xFFFF) as i16 as f64 / scale;
            let hit = st.hit_test(x, y);
            if st.pressed != hit {
                st.pressed = hit;
                st.render();
            }
            LRESULT(0)
        }
        WM_LBUTTONUP => {
            let action_or_menu = {
                let mut st = inner_rc.borrow_mut();
                let scale = st.scale.max(1.0);
                let x = (lparam.0 as i32 & 0xFFFF) as i16 as f64 / scale;
                let y = ((lparam.0 as i32 >> 16) & 0xFFFF) as i16 as f64 / scale;
                let hit = st.hit_test(x, y);
                let clicked = st.pressed.take().filter(|&p| Some(p) == hit);
                if clicked.is_some() {
                    st.render();
                }
                clicked
            };

            if let Some(id) = action_or_menu {
                if id == HitId::More {
                    // TrackPopupMenu pumps window messages. Release the RefCell before entering it.
                    let model = inner_rc.borrow().model.clone();
                    if let Some(action) = PanelInner::show_more_menu(hwnd, &model) {
                        if let Some(cb) = inner_rc.borrow_mut().on_action.as_mut() {
                            cb(action);
                        }
                    }
                } else {
                    let action = match id {
                        HitId::Close => LookupAction::Close,
                        HitId::Explain => LookupAction::ToggleDetails,
                        HitId::Favorite => LookupAction::ToggleFavorite,
                        HitId::Copy => LookupAction::CopyMeaning,
                        HitId::ToggleDictionary => LookupAction::ToggleDictionary,
                        HitId::ToggleContext => LookupAction::ToggleContext,
                        HitId::More => unreachable!(),
                    };
                    if let Some(cb) = inner_rc.borrow_mut().on_action.as_mut() {
                        cb(action);
                    }
                }
            }
            LRESULT(0)
        }
        WM_MOUSEWHEEL => {
            let delta = ((wparam.0 >> 16) as i16) as f64 / 120.0;
            let mut st = inner_rc.borrow_mut();
            if st.max_scroll > 0.0 {
                st.scroll_offset = (st.scroll_offset - delta * 36.0).clamp(0.0, st.max_scroll);
                st.render();
            }
            LRESULT(0)
        }
        _ => DefWindowProcW(hwnd, msg, wparam, lparam),
    }
}
