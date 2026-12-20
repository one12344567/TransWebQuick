use std::cell::RefCell;
use std::collections::HashSet;
use std::ffi::OsStr;
use std::os::windows::ffi::OsStrExt;
use std::rc::Rc;

use presstrans_core::{
    AccentKind, BlockRole, CanvasSize, FontWeight, LayoutTextBlock, MathNode, Point, Rect,
    RegionBlockMerger, RegionInlineSegment, RegionLayoutSolver, RegionMathParser,
    RegionTranslationDocument, RgbaImage, Size, SolvedBlock, SourceMode, StyleKind, SurfaceTheme,
    TextAlign,
};
use presstrans_platform::{PopupFont, PopupInk, PopupStyle};
use windows::core::w;
use windows::Foundation::Numerics::Matrix3x2;
use windows::Win32::Foundation::{HWND, LPARAM, LRESULT, POINT, WPARAM};
use windows::Win32::Graphics::Direct2D::Common::{
    D2D1_ALPHA_MODE_PREMULTIPLIED, D2D1_PIXEL_FORMAT, D2D_POINT_2F, D2D_RECT_F, D2D_SIZE_U,
};
use windows::Win32::Graphics::Direct2D::{
    ID2D1DCRenderTarget, ID2D1SolidColorBrush, D2D1_ANTIALIAS_MODE_PER_PRIMITIVE,
    D2D1_BITMAP_INTERPOLATION_MODE_LINEAR, D2D1_BITMAP_PROPERTIES, D2D1_DRAW_TEXT_OPTIONS_CLIP,
    D2D1_ROUNDED_RECT,
};
use windows::Win32::Graphics::DirectWrite::{
    DWRITE_FONT_WEIGHT_BOLD, DWRITE_FONT_WEIGHT_MEDIUM, DWRITE_FONT_WEIGHT_NORMAL,
    DWRITE_FONT_WEIGHT_SEMI_BOLD, DWRITE_TEXT_METRICS,
};
use windows::Win32::Graphics::Dxgi::Common::DXGI_FORMAT_B8G8R8A8_UNORM;
use windows::Win32::System::LibraryLoader::GetModuleHandleW;
use windows::Win32::UI::Input::KeyboardAndMouse::{
    ReleaseCapture, SetCapture, TrackMouseEvent, TME_LEAVE, TRACKMOUSEEVENT, VK_ESCAPE, VK_SPACE,
};
use windows::Win32::UI::WindowsAndMessaging::{
    CreateWindowExW, DefWindowProcW, DestroyWindow, GetCursorPos, GetWindowLongPtrW, LoadCursorW,
    RegisterClassExW, SetCursor, SetForegroundWindow, SetWindowLongPtrW, SetWindowPos,
    ShowWindow, GWLP_USERDATA, HWND_TOPMOST, HTCLIENT, IDC_ARROW, IDC_HAND, IDC_SIZEALL,
    SWP_NOACTIVATE, SWP_NOMOVE, SWP_NOSIZE, SW_HIDE, SW_SHOWNOACTIVATE, WM_ERASEBKGND,
    WM_KEYDOWN, WM_LBUTTONDOWN, WM_LBUTTONUP, WM_MOUSEMOVE, WM_NCHITTEST, WNDCLASSEXW,
    WS_EX_LAYERED, WS_EX_TOOLWINDOW, WS_EX_TOPMOST, WS_POPUP,
};

use super::d2d::{d2d_color, d2d_measuring_mode, D2DResources};

const WM_MOUSELEAVE: u32 = 0x02A3;
const TOOLBAR_HEIGHT: f64 = 32.0;
const TOOLBAR_GAP: f64 = 6.0;
const TOOLBAR_MIN_WIDTH: f64 = 510.0;
const SHADOW_PAD: f64 = 6.0;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum RegionPhase {
    Capturing,
    Recognizing,
    Translating {
        completed: usize,
        total: usize,
        via_vision: bool,
    },
    Error(String),
    Ready,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RegionSurfaceMode {
    InPlace,
    Canvas,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ActiveRegionRoute {
    OcrTextLlm,
    VisionLlm,
    OfflineDictionary,
    MockTemplate,
}

#[derive(Debug, Clone)]
pub enum RegionOverlayAction {
    Close,
    ToggleOriginal,
    ToggleSurfaceMode,
    TogglePin,
    SnapBack,
    CopyAll,
    ToggleFavorite,
    CopyProtocolJson,
    CopyBlock(Box<LayoutTextBlock>),
    RetryTextLlm,
    RetryVisionLlm,
    LoadMockDemo,
}

#[derive(Debug, Clone)]
pub struct RegionOverlayState {
    pub phase: RegionPhase,
    pub document: RegionTranslationDocument,
    pub captured_image: Option<RgbaImage>,
    pub surface_mode: RegionSurfaceMode,
    pub active_route: ActiveRegionRoute,
    pub show_original: bool,
    pub is_pinned: bool,
    pub is_detached: bool,
    pub translated_block_ids: HashSet<String>,
    pub hovered_block_id: Option<String>,
    pub copied_block_id: Option<String>,
    pub copied_all: bool,
    pub favorite: Option<bool>,
    pub status_notice: Option<String>,
    pub online_configured: bool,
    pub dark_mode: bool,
    pub popup_style: PopupStyle,
    pub popup_font: PopupFont,
    pub popup_ink: PopupInk,
    pub english_ui: bool,
}

impl Default for RegionOverlayState {
    fn default() -> Self {
        Self {
            phase: RegionPhase::Ready,
            document: RegionTranslationDocument::new(
                SourceMode::LocalOCRPreview,
                CanvasSize::new(360.0, 220.0),
                SurfaceTheme::Light,
                Vec::new(),
            ),
            captured_image: None,
            surface_mode: RegionSurfaceMode::InPlace,
            active_route: ActiveRegionRoute::OcrTextLlm,
            show_original: false,
            is_pinned: false,
            is_detached: false,
            translated_block_ids: HashSet::new(),
            hovered_block_id: None,
            copied_block_id: None,
            copied_all: false,
            favorite: None,
            status_notice: None,
            online_configured: false,
            dark_mode: false,
            popup_style: PopupStyle::Glass,
            popup_font: PopupFont::System,
            popup_ink: PopupInk::Automatic,
            english_ui: false,
        }
    }
}

impl RegionOverlayState {
    pub fn canvas_size(&self) -> Size {
        Size::new(
            self.document.canvas.width.max(40.0),
            self.document.canvas.height.max(40.0),
        )
    }

    pub fn solved_blocks(&self) -> Vec<SolvedBlock> {
        RegionLayoutSolver::solve(&self.document, self.canvas_size())
    }

    pub fn is_block_pending(&self, id: &str) -> bool {
        matches!(self.phase, RegionPhase::Translating { .. })
            && !self.translated_block_ids.contains(id)
    }

    pub fn status_badge(&self) -> String {
        let en = self.english_ui;
        match &self.phase {
            RegionPhase::Capturing => if en { "Capturing…" } else { "截图中…" }.to_string(),
            RegionPhase::Recognizing => if en { "Recognizing…" } else { "识别中…" }.to_string(),
            RegionPhase::Translating {
                completed,
                total,
                via_vision,
            } => {
                if *via_vision {
                    if *completed > 0 {
                        if en {
                            format!("Vision · {completed}")
                        } else {
                            format!("识图 · {completed}")
                        }
                    } else {
                        if en { "Vision OCR…" } else { "识图中…" }.to_string()
                    }
                } else if en {
                    format!("Translating {completed}/{total}")
                } else {
                    format!("翻译中 {completed}/{total}")
                }
            }
            RegionPhase::Error(_) => if en { "Failed" } else { "未能完成" }.to_string(),
            RegionPhase::Ready => match self.active_route {
                ActiveRegionRoute::OcrTextLlm => if en { "1:1 Translation" } else { "1:1 译文" },
                ActiveRegionRoute::VisionLlm => if en { "Vision" } else { "识图" },
                ActiveRegionRoute::OfflineDictionary => if en { "Offline Dict" } else { "本地词典" },
                ActiveRegionRoute::MockTemplate => if en { "1:1 Demo" } else { "1:1 模拟排版" },
            }
            .to_string(),
        }
    }
}

pub fn is_unchanged_block(block: &LayoutTextBlock) -> bool {
    if block.is_code_identifier || RegionBlockMerger::is_pure_math_or_numeric(&block.source) {
        return true;
    }
    fn norm(s: &str) -> String {
        LayoutTextBlock::plain_copy_text(s)
            .replace(['–', '—'], "-")
            .split_whitespace()
            .collect::<Vec<_>>()
            .join(" ")
            .to_lowercase()
    }
    let src = norm(&block.source);
    let dst = norm(&block.translation);
    !src.is_empty() && src == dst
}

#[derive(Debug, Clone, PartialEq)]
pub enum MathFlowToken {
    Text { text: String, bold: bool },
    MathRun { text: String, italic: bool, baseline_shift: f32, size_scale: f32 },
    Fraction { num: String, den: String },
}

pub fn tokenize_math_flow(raw: &str) -> Vec<MathFlowToken> {
    let segments = RegionMathParser::parse_inline(raw);
    let mut tokens = Vec::new();
    for seg in segments {
        match seg {
            RegionInlineSegment::Text { text, bold } => {
                let mut buf = String::new();
                for ch in text.chars() {
                    if ch == ' ' {
                        buf.push(ch);
                        tokens.push(MathFlowToken::Text {
                            text: std::mem::take(&mut buf),
                            bold,
                        });
                    } else if (ch as u32) >= 0x2E80 {
                        if !buf.is_empty() {
                            tokens.push(MathFlowToken::Text {
                                text: std::mem::take(&mut buf),
                                bold,
                            });
                        }
                        tokens.push(MathFlowToken::Text {
                            text: ch.to_string(),
                            bold,
                        });
                    } else {
                        buf.push(ch);
                    }
                }
                if !buf.is_empty() {
                    tokens.push(MathFlowToken::Text { text: buf, bold });
                }
            }
            RegionInlineSegment::Math(nodes) => {
                emit_math_nodes(&nodes, true, 0.0, 1.0, &mut tokens);
            }
        }
    }
    tokens
}

fn flatten_math_plain(nodes: &[MathNode]) -> String {
    let mut out = String::new();
    for node in nodes {
        match node {
            MathNode::Text(s) | MathNode::Symbol(s) => out.push_str(s),
            MathNode::Script { base, sub, sup } => {
                out.push_str(&flatten_math_plain(base));
                if let Some(s) = sub {
                    out.push('_');
                    out.push_str(&flatten_math_plain(s));
                }
                if let Some(s) = sup {
                    out.push('^');
                    out.push_str(&flatten_math_plain(s));
                }
            }
            MathNode::Fraction { num, den } => {
                out.push_str(&flatten_math_plain(num));
                out.push('/');
                out.push_str(&flatten_math_plain(den));
            }
            MathNode::Accent { kind, base } => {
                let mark = match kind {
                    AccentKind::Tilde => '\u{0303}',
                    AccentKind::Bar => '\u{0304}',
                    AccentKind::Hat => '\u{0302}',
                    AccentKind::Vec => '\u{20D7}',
                };
                let b = flatten_math_plain(base);
                let mut chars = b.chars();
                if let Some(first) = chars.next() {
                    out.push(first);
                    out.push(mark);
                    out.extend(chars);
                }
            }
            MathNode::Styled(_, inner) | MathNode::Group(inner) => {
                out.push_str(&flatten_math_plain(inner));
            }
        }
    }
    out
}

fn emit_math_nodes(
    nodes: &[MathNode],
    italic_default: bool,
    baseline_shift: f32,
    size_scale: f32,
    out: &mut Vec<MathFlowToken>,
) {
    for node in nodes {
        match node {
            MathNode::Text(s) => {
                if !s.is_empty() {
                    let italic = italic_default && s.chars().any(|c| c.is_ascii_alphabetic());
                    out.push(MathFlowToken::MathRun {
                        text: s.clone(),
                        italic,
                        baseline_shift,
                        size_scale,
                    });
                }
            }
            MathNode::Symbol(s) => {
                if !s.is_empty() {
                    out.push(MathFlowToken::MathRun {
                        text: s.clone(),
                        italic: false,
                        baseline_shift,
                        size_scale,
                    });
                }
            }
            MathNode::Script { base, sub, sup } => {
                emit_math_nodes(base, italic_default, baseline_shift, size_scale, out);
                let script_scale = size_scale * 0.72;
                if let Some(s) = sub {
                    if !s.is_empty() {
                        emit_math_nodes(s, italic_default, baseline_shift + 0.22, script_scale, out);
                    }
                }
                if let Some(s) = sup {
                    if !s.is_empty() {
                        emit_math_nodes(s, italic_default, baseline_shift - 0.34, script_scale, out);
                    }
                }
            }
            MathNode::Fraction { num, den } => {
                if (size_scale - 1.0).abs() < 0.05 && baseline_shift == 0.0 {
                    out.push(MathFlowToken::Fraction {
                        num: flatten_math_plain(num),
                        den: flatten_math_plain(den),
                    });
                } else {
                    emit_math_nodes(num, italic_default, baseline_shift, size_scale * 0.85, out);
                    out.push(MathFlowToken::MathRun {
                        text: "/".to_string(),
                        italic: false,
                        baseline_shift,
                        size_scale: size_scale * 0.85,
                    });
                    emit_math_nodes(den, italic_default, baseline_shift, size_scale * 0.85, out);
                }
            }
            MathNode::Accent { kind, base } => {
                let mark = match kind {
                    AccentKind::Tilde => '\u{0303}',
                    AccentKind::Bar => '\u{0304}',
                    AccentKind::Hat => '\u{0302}',
                    AccentKind::Vec => '\u{20D7}',
                };
                let b = flatten_math_plain(base);
                let mut decorated = String::new();
                let mut chars = b.chars();
                if let Some(first) = chars.next() {
                    decorated.push(first);
                    decorated.push(mark);
                    decorated.extend(chars);
                }
                if !decorated.is_empty() {
                    out.push(MathFlowToken::MathRun {
                        text: decorated,
                        italic: italic_default,
                        baseline_shift,
                        size_scale,
                    });
                }
            }
            MathNode::Styled(style, inner) => {
                let italic = matches!(style, StyleKind::Italic);
                emit_math_nodes(inner, italic, baseline_shift, size_scale, out);
            }
            MathNode::Group(inner) => {
                emit_math_nodes(inner, italic_default, baseline_shift, size_scale, out);
            }
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum ToolbarBtnId {
    Compare,
    SurfaceMode,
    Pin,
    SnapBack,
    RetryText,
    RetryVision,
    CopyAll,
    ToggleFavorite,
    CopyJson,
    Close,
    LoadDemo,
}

#[derive(Debug, Clone)]
enum HitTarget {
    ToolbarDrag,
    Button(ToolbarBtnId),
    Block(Box<LayoutTextBlock>),
}

#[derive(Debug, Clone)]
struct HitBox {
    rect: Rect,
    target: HitTarget,
}

type ActionCallback = Box<dyn FnMut(RegionOverlayAction)>;

struct OverlayInner {
    hwnd: HWND,
    d2d: Rc<D2DResources>,
    state: RegionOverlayState,
    origin_x: f64,
    origin_y: f64,
    win_x: f64,
    win_y: f64,
    win_w: f64,
    win_h: f64,
    toolbar_on_top: bool,
    canvas_leading_offset: f64,
    visible: bool,
    hits: Vec<HitBox>,
    hovered_btn: Option<ToolbarBtnId>,
    dragging: bool,
    drag_start_screen: POINT,
    drag_win_origin: (f64, f64),
    tracking_mouse: bool,
    on_action: Option<ActionCallback>,
}

/// Anchored 1:1 Direct2D Region Translation Overlay with floating toolbar & 2D math rendering.
pub struct RegionOverlayWindow {
    hwnd: HWND,
    inner: Rc<RefCell<OverlayInner>>,
}

impl RegionOverlayWindow {
    pub fn new(d2d: Rc<D2DResources>) -> Result<Self, windows::core::Error> {
        let inner = Rc::new(RefCell::new(OverlayInner {
            hwnd: HWND::default(),
            d2d,
            state: RegionOverlayState::default(),
            origin_x: 0.0,
            origin_y: 0.0,
            win_x: 0.0,
            win_y: 0.0,
            win_w: 400.0,
            win_h: 260.0,
            toolbar_on_top: true,
            canvas_leading_offset: 0.0,
            visible: false,
            hits: Vec::new(),
            hovered_btn: None,
            dragging: false,
            drag_start_screen: POINT::default(),
            drag_win_origin: (0.0, 0.0),
            tracking_mouse: false,
            on_action: None,
        }));

        unsafe {
            let hinstance = GetModuleHandleW(None)?;
            let class_name = w!("PressTransRegionOverlay");
            let wc = WNDCLASSEXW {
                cbSize: std::mem::size_of::<WNDCLASSEXW>() as u32,
                lpfnWndProc: Some(overlay_wnd_proc),
                hInstance: hinstance.into(),
                lpszClassName: class_name,
                ..Default::default()
            };
            let _ = RegisterClassExW(&wc);

            let hwnd = CreateWindowExW(
                WS_EX_LAYERED | WS_EX_TOOLWINDOW | WS_EX_TOPMOST,
                class_name,
                w!("PressTransRegionOverlay"),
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
            let raw = Rc::into_raw(Rc::clone(&inner)) as isize;
            SetWindowLongPtrW(hwnd, GWLP_USERDATA, raw);

            Ok(Self { hwnd, inner })
        }
    }

    pub fn hwnd(&self) -> HWND {
        self.hwnd
    }

    pub fn is_visible(&self) -> bool {
        self.inner.borrow().visible
    }

    pub fn is_pinned(&self) -> bool {
        self.inner.borrow().state.is_pinned
    }

    pub fn set_action_handler(&self, cb: impl FnMut(RegionOverlayAction) + 'static) {
        self.inner.borrow_mut().on_action = Some(Box::new(cb));
    }

    pub fn present(&self, selection: Rect, work_area: Rect, state: RegionOverlayState) {
        let mut st = self.inner.borrow_mut();
        st.state = state;
        st.state.document.canvas = CanvasSize::new(selection.width, selection.height);

        let extra = TOOLBAR_HEIGHT + TOOLBAR_GAP;
        let toolbar_on_top = selection.min_y() - extra >= work_area.min_y();
        let panel_width = selection
            .width
            .max(TOOLBAR_MIN_WIDTH.min(work_area.width.max(selection.width) - 16.0));
        let mut panel_x = selection.min_x();
        if panel_x + panel_width > work_area.max_x() - 8.0 {
            panel_x = (work_area.max_x() - 8.0 - panel_width).max(work_area.min_x() + 8.0);
        }
        panel_x = panel_x.max(work_area.min_x() + 8.0).min(selection.min_x());

        let canvas_leading_offset =
            (selection.min_x() - panel_x).clamp(0.0, (panel_width - selection.width).max(0.0));
        let panel_y = if toolbar_on_top {
            selection.min_y() - extra
        } else {
            selection.min_y()
        };
        let panel_h = selection.height + extra;

        st.origin_x = panel_x - SHADOW_PAD;
        st.origin_y = panel_y - SHADOW_PAD;
        st.win_x = st.origin_x;
        st.win_y = st.origin_y;
        st.win_w = panel_width + SHADOW_PAD * 2.0;
        st.win_h = panel_h + SHADOW_PAD * 2.0;
        st.toolbar_on_top = toolbar_on_top;
        st.canvas_leading_offset = canvas_leading_offset;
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
            let _ = SetForegroundWindow(st.hwnd);
        }
    }

    pub fn update_state(&self, f: impl FnOnce(&mut RegionOverlayState)) {
        let mut st = self.inner.borrow_mut();
        f(&mut st.state);
        if st.visible {
            st.render();
        }
    }

    pub fn state_snapshot(&self) -> RegionOverlayState {
        self.inner.borrow().state.clone()
    }

    pub fn snap_back(&self) {
        let mut st = self.inner.borrow_mut();
        st.win_x = st.origin_x;
        st.win_y = st.origin_y;
        st.state.is_detached = false;
        if st.visible {
            st.render();
        }
    }

    pub fn hide(&self) {
        let mut st = self.inner.borrow_mut();
        if !st.visible {
            return;
        }
        st.visible = false;
        st.dragging = false;
        unsafe {
            let _ = ReleaseCapture();
            let _ = ShowWindow(st.hwnd, SW_HIDE);
        }
    }
}

impl Drop for RegionOverlayWindow {
    fn drop(&mut self) {
        unsafe {
            let ptr = GetWindowLongPtrW(self.hwnd, GWLP_USERDATA) as *const RefCell<OverlayInner>;
            if !ptr.is_null() {
                SetWindowLongPtrW(self.hwnd, GWLP_USERDATA, 0);
                drop(Rc::from_raw(ptr));
            }
            let _ = DestroyWindow(self.hwnd);
        }
    }
}

fn parse_hex_color(hex: &str) -> Option<(f32, f32, f32)> {
    let rgb = RegionBlockMerger::parse_hex_rgb(hex)?;
    Some((
        rgb.0 as f32 / 255.0,
        rgb.1 as f32 / 255.0,
        rgb.2 as f32 / 255.0,
    ))
}

fn rotation_matrix(angle_deg: f64, cx: f32, cy: f32) -> Matrix3x2 {
    let rad = (angle_deg as f32).to_radians();
    let cos = rad.cos();
    let sin = rad.sin();
    Matrix3x2 {
        M11: cos,
        M12: sin,
        M21: -sin,
        M22: cos,
        M31: cx - cx * cos + cy * sin,
        M32: cy - cx * sin - cy * cos,
    }
}

const IDENTITY_MATRIX: Matrix3x2 = Matrix3x2 {
    M11: 1.0,
    M12: 0.0,
    M21: 0.0,
    M22: 1.0,
    M31: 0.0,
    M32: 0.0,
};

impl OverlayInner {
    fn font_family(&self) -> &'static str {
        match self.state.popup_font {
            PopupFont::System => "Microsoft YaHei UI",
            PopupFont::Serif => "Georgia",
            PopupFont::Rounded => "Segoe UI",
        }
    }

    fn effective_dark(&self) -> bool {
        self.state.popup_style == PopupStyle::Graphite
            || (self.state.document.theme == SurfaceTheme::Dark
                && self.state.popup_style != PopupStyle::Paper)
            || self.state.dark_mode
    }

    fn ink_rgb_for_block(&self, block: &LayoutTextBlock) -> (f32, f32, f32) {
        let use_appearance_ink =
            self.state.surface_mode == RegionSurfaceMode::Canvas && self.state.captured_image.is_none();
        let dark = self.effective_dark();
        if use_appearance_ink && block.role != BlockRole::Button && block.role != BlockRole::Badge {
            return match self.state.popup_ink {
                PopupInk::Automatic => if dark { (0.95, 0.95, 0.97) } else { (0.09, 0.09, 0.11) },
                PopupInk::Blue => if dark { (0.64, 0.80, 1.00) } else { (0.15, 0.30, 0.48) },
                PopupInk::Green => if dark { (0.65, 0.85, 0.72) } else { (0.16, 0.35, 0.25) },
                PopupInk::Plum => if dark { (0.85, 0.72, 0.94) } else { (0.38, 0.23, 0.46) },
            };
        }
        if let Some(ref fg) = block.fg_hex {
            if let Some(rgb) = parse_hex_color(fg) {
                return rgb;
            }
        }
        if let Some(ref bg) = block.bg_hex {
            if let Some((r, g, b)) = RegionBlockMerger::parse_hex_rgb(bg) {
                let lum = 0.299 * r as f64 + 0.587 * g as f64 + 0.114 * b as f64;
                return if lum < 138.0 { (1.0, 1.0, 1.0) } else { (0.10, 0.10, 0.12) };
            }
        }
        if dark { (0.96, 0.96, 0.98) } else { (0.10, 0.10, 0.12) }
    }

    fn patch_rgb_for_block(&self, block: &LayoutTextBlock) -> (f32, f32, f32) {
        if let Some(ref bg) = block.bg_hex {
            if let Some(rgb) = parse_hex_color(bg) {
                return rgb;
            }
        }
        if self.state.document.theme == SurfaceTheme::Dark {
            (0.15, 0.15, 0.16)
        } else {
            (0.98, 0.98, 0.98)
        }
    }

    fn render(&mut self) {
        let win_x = self.win_x.round() as i32;
        let win_y = self.win_y.round() as i32;
        let win_w = self.win_w.ceil().max(1.0) as i32;
        let win_h = self.win_h.ceil().max(1.0) as i32;

        let canvas_size = self.state.canvas_size();
        let canvas_x = SHADOW_PAD + self.canvas_leading_offset;
        let canvas_y = if self.toolbar_on_top {
            SHADOW_PAD + TOOLBAR_HEIGHT + TOOLBAR_GAP
        } else {
            SHADOW_PAD
        };
        let toolbar_y = if self.toolbar_on_top {
            SHADOW_PAD
        } else {
            SHADOW_PAD + canvas_size.height + TOOLBAR_GAP
        };
        let toolbar_w = (self.win_w - SHADOW_PAD * 2.0).max(TOOLBAR_MIN_WIDTH);
        let toolbar_x = SHADOW_PAD;

        let solved = self.state.solved_blocks();
        let d2d = Rc::clone(&self.d2d);
        let state = self.state.clone();
        let font_family = self.font_family();
        let dark = self.effective_dark();
        let hovered_btn = self.hovered_btn;
        let mut new_hits = Vec::new();

        let _ = d2d.update_layered_d2d(self.hwnd, win_x, win_y, win_w, win_h, 255, |target| unsafe {
            let draw_text = |text: &str,
                                 x: f32,
                                 y: f32,
                                 w: f32,
                                 h: f32,
                                 size: f32,
                                 bold: bool,
                                 italic: bool,
                                 align: TextAlign,
                                 brush: &ID2D1SolidColorBrush| {
                let weight = if bold {
                    DWRITE_FONT_WEIGHT_BOLD
                } else {
                    DWRITE_FONT_WEIGHT_NORMAL
                };
                let Ok(fmt) = d2d.create_text_format(font_family, size.max(6.5), weight) else {
                    return;
                };
                if italic {
                    // DirectWrite text format uses normal style by default; layout sets italic over range.
                    let wide: Vec<u16> = OsStr::new(text).encode_wide().collect();
                    if let Ok(layout) = d2d.dwrite_factory.CreateTextLayout(&wide, &fmt, w.max(4.0), h.max(4.0)) {
                        let _ = layout.SetFontStyle(
                            windows::Win32::Graphics::DirectWrite::DWRITE_FONT_STYLE_ITALIC,
                            windows::Win32::Graphics::DirectWrite::DWRITE_TEXT_RANGE {
                                startPosition: 0,
                                length: wide.len() as u32,
                            },
                        );
                        target.DrawTextLayout(
                            D2D_POINT_2F { x, y },
                            &layout,
                            brush,
                            D2D1_DRAW_TEXT_OPTIONS_CLIP,
                        );
                        return;
                    }
                }
                let dwrite_align = match align {
                    TextAlign::Leading => windows::Win32::Graphics::DirectWrite::DWRITE_TEXT_ALIGNMENT_LEADING,
                    TextAlign::Center => windows::Win32::Graphics::DirectWrite::DWRITE_TEXT_ALIGNMENT_CENTER,
                    TextAlign::Trailing => windows::Win32::Graphics::DirectWrite::DWRITE_TEXT_ALIGNMENT_TRAILING,
                };
                let _ = fmt.SetTextAlignment(dwrite_align);
                let wide: Vec<u16> = OsStr::new(text).encode_wide().collect();
                target.DrawText(
                    &wide,
                    &fmt,
                    &D2D_RECT_F {
                        left: x,
                        top: y,
                        right: x + w.max(4.0),
                        bottom: y + h.max(4.0),
                    },
                    brush,
                    D2D1_DRAW_TEXT_OPTIONS_CLIP,
                    d2d_measuring_mode(),
                );
            };

            // 1. Canvas shadow & background
            let cr = D2D_RECT_F {
                left: canvas_x as f32,
                top: canvas_y as f32,
                right: (canvas_x + canvas_size.width) as f32,
                bottom: (canvas_y + canvas_size.height) as f32,
            };
            let shadow_brush = target.CreateSolidColorBrush(&d2d_color(0.0, 0.0, 0.0, 0.18), None)?;
            target.FillRoundedRectangle(
                &D2D1_ROUNDED_RECT {
                    rect: D2D_RECT_F {
                        left: cr.left - 1.5,
                        top: cr.top + 1.5,
                        right: cr.right + 1.5,
                        bottom: cr.bottom + 3.5,
                    },
                    radiusX: 9.0,
                    radiusY: 9.0,
                },
                &shadow_brush,
            );

            target.PushAxisAlignedClip(&cr, D2D1_ANTIALIAS_MODE_PER_PRIMITIVE);

            let in_place_active =
                state.surface_mode == RegionSurfaceMode::InPlace && state.captured_image.is_some();
            if (state.show_original || state.surface_mode == RegionSurfaceMode::InPlace)
                && state.captured_image.is_some()
            {
                if let Some(ref img) = state.captured_image {
                    let bgra = rgba_to_premul_bgra(&img.data);
                    let props = D2D1_BITMAP_PROPERTIES {
                        pixelFormat: D2D1_PIXEL_FORMAT {
                            format: DXGI_FORMAT_B8G8R8A8_UNORM,
                            alphaMode: D2D1_ALPHA_MODE_PREMULTIPLIED,
                        },
                        dpiX: 96.0,
                        dpiY: 96.0,
                    };
                    if let Ok(bmp) = target.CreateBitmap(
                        D2D_SIZE_U {
                            width: img.width,
                            height: img.height,
                        },
                        Some(bgra.as_ptr().cast()),
                        img.width * 4,
                        &props,
                    ) {
                        target.DrawBitmap(
                            &bmp,
                            Some(&cr),
                            1.0,
                            D2D1_BITMAP_INTERPOLATION_MODE_LINEAR,
                            None,
                        );
                    }
                }
            } else {
                let bg = if dark {
                    d2d_color(0.14, 0.145, 0.16, if state.popup_style == PopupStyle::Glass { 0.90 } else { 1.0 })
                } else {
                    d2d_color(0.985, 0.985, 0.99, if state.popup_style == PopupStyle::Glass { 0.92 } else { 1.0 })
                };
                let bg_brush = target.CreateSolidColorBrush(&bg, None)?;
                target.FillRectangle(&cr, &bg_brush);
            }

            if !state.show_original {
                let clean_doc = in_place_active
                    && state.phase == RegionPhase::Ready
                    && RegionLayoutSolver::is_clean_document_page(&state.document, canvas_size)
                    && !solved.is_empty();

                if clean_doc {
                    let doc_rgb = state
                        .document
                        .canvas_bg_hex
                        .as_deref()
                        .and_then(parse_hex_color)
                        .unwrap_or_else(|| {
                            if state.document.theme == SurfaceTheme::Dark {
                                (0.14, 0.14, 0.15)
                            } else {
                                (0.99, 0.99, 0.99)
                            }
                        });
                    let doc_brush = target.CreateSolidColorBrush(
                        &d2d_color(doc_rgb.0, doc_rgb.1, doc_rgb.2, 1.0),
                        None,
                    )?;
                    target.FillRectangle(&cr, &doc_brush);
                }

                let visible_blocks: Vec<&SolvedBlock> = if clean_doc {
                    solved.iter().collect()
                } else if in_place_active {
                    solved
                        .iter()
                        .filter(|s| !state.is_block_pending(&s.block.id) && !is_unchanged_block(&s.block))
                        .collect()
                } else {
                    solved.iter().collect()
                };

                // Erase patches when in_place & not clean_doc
                if in_place_active && !clean_doc {
                    for sb in &visible_blocks {
                        let (pr, pg, pb) = self.patch_rgb_for_block(&sb.block);
                        let p_brush = target.CreateSolidColorBrush(&d2d_color(pr, pg, pb, 1.0), None)?;
                        let er = D2D_RECT_F {
                            left: (canvas_x + sb.erase_frame.min_x()) as f32,
                            top: (canvas_y + sb.erase_frame.min_y()) as f32,
                            right: (canvas_x + sb.erase_frame.max_x()) as f32,
                            bottom: (canvas_y + sb.erase_frame.max_y()) as f32,
                        };
                        if sb.angle_deg.abs() > 4.0 {
                            let m = rotation_matrix(
                                sb.angle_deg,
                                (er.left + er.right) * 0.5,
                                (er.top + er.bottom) * 0.5,
                            );
                            target.SetTransform(&m);
                        }
                        target.FillRoundedRectangle(
                            &D2D1_ROUNDED_RECT {
                                rect: er,
                                radiusX: 3.0,
                                radiusY: 3.0,
                            },
                            &p_brush,
                        );
                        if sb.angle_deg.abs() > 4.0 {
                            target.SetTransform(&IDENTITY_MATRIX);
                        }
                    }
                }

                // Render block text + interactive boxes
                for sb in &visible_blocks {
                    let block = &sb.block;
                    let bx = canvas_x + sb.frame.min_x();
                    let by = canvas_y + sb.frame.min_y();
                    let bw = sb.frame.width;
                    let bh = sb.frame.height;

                    new_hits.push(HitBox {
                        rect: Rect::new(bx, by, bw, bh),
                        target: HitTarget::Block(Box::new(block.clone())),
                    });

                    let is_hovered = state.hovered_block_id.as_deref() == Some(block.id.as_str());
                    let is_copied = state.copied_block_id.as_deref() == Some(block.id.as_str());
                    let pending = state.is_block_pending(&block.id);

                    let br = D2D_RECT_F {
                        left: bx as f32,
                        top: by as f32,
                        right: (bx + bw) as f32,
                        bottom: (by + bh) as f32,
                    };

                    if sb.angle_deg.abs() > 4.0 {
                        let m = rotation_matrix(
                            sb.angle_deg,
                            (br.left + br.right) * 0.5,
                            (br.top + br.bottom) * 0.5,
                        );
                        target.SetTransform(&m);
                    }

                    let is_pill =
                        matches!(block.role, BlockRole::Button | BlockRole::Badge) && bw >= 40.0;
                    if is_pill && !in_place_active {
                        let (pr, pg, pb) = self.patch_rgb_for_block(block);
                        let pb_brush = target.CreateSolidColorBrush(&d2d_color(pr, pg, pb, 0.92), None)?;
                        target.FillRoundedRectangle(
                            &D2D1_ROUNDED_RECT {
                                rect: br,
                                radiusX: 6.0,
                                radiusY: 6.0,
                            },
                            &pb_brush,
                        );
                    } else if is_hovered {
                        let hb = target.CreateSolidColorBrush(&d2d_color(0.15, 0.45, 0.96, 0.10), None)?;
                        target.FillRoundedRectangle(
                            &D2D1_ROUNDED_RECT {
                                rect: br,
                                radiusX: 5.0,
                                radiusY: 5.0,
                            },
                            &hb,
                        );
                    }

                    let (ir, ig, ib) = self.ink_rgb_for_block(block);
                    let ink_alpha = if pending { 0.45 } else { 1.0 };
                    let ink_brush =
                        target.CreateSolidColorBrush(&d2d_color(ir, ig, ib, ink_alpha), None)?;

                    let pad_x = if is_pill { 6.0 } else { 1.0 };
                    let text_rect = Rect::new(
                        bx + pad_x,
                        by,
                        (bw - pad_x * 2.0).max(6.0),
                        bh,
                    );

                    if RegionMathParser::contains_fraction(&block.translation)
                        || block.translation.contains('$')
                        || block.translation.contains("**")
                    {
                        draw_rich_math_block(
                            target,
                            &d2d,
                            font_family,
                            &block.translation,
                            text_rect,
                            sb.font_size as f32,
                            sb.line_spacing as f32,
                            matches!(block.weight, FontWeight::Bold | FontWeight::Semibold),
                            block.align,
                            sb.center_vertically,
                            &ink_brush,
                        )?;
                    } else {
                        draw_text(
                            &block.translation,
                            text_rect.min_x() as f32,
                            text_rect.min_y() as f32,
                            text_rect.width as f32,
                            text_rect.height as f32,
                            sb.font_size as f32,
                            matches!(block.weight, FontWeight::Bold | FontWeight::Semibold),
                            false,
                            block.align,
                            &ink_brush,
                        );
                    }

                    if is_hovered {
                        let hb_border =
                            target.CreateSolidColorBrush(&d2d_color(0.15, 0.45, 0.96, 0.85), None)?;
                        target.DrawRoundedRectangle(
                            &D2D1_ROUNDED_RECT {
                                rect: br,
                                radiusX: 5.0,
                                radiusY: 5.0,
                            },
                            &hb_border,
                            1.0,
                            None,
                        );
                    }

                    if is_copied {
                        let pill_w = 46.0_f32;
                        let pill_h = 18.0_f32;
                        let pr = D2D1_ROUNDED_RECT {
                            rect: D2D_RECT_F {
                                left: br.right - pill_w - 3.0,
                                top: br.top + 3.0,
                                right: br.right - 3.0,
                                bottom: br.top + pill_h + 3.0,
                            },
                            radiusX: 9.0,
                            radiusY: 9.0,
                        };
                        let acc = target.CreateSolidColorBrush(&d2d_color(0.15, 0.45, 0.96, 0.96), None)?;
                        let wht = target.CreateSolidColorBrush(&d2d_color(1.0, 1.0, 1.0, 1.0), None)?;
                        target.FillRoundedRectangle(&pr, &acc);
                        let copied_lbl = if state.english_ui { "Copied" } else { "已复制" };
                        draw_text(
                            copied_lbl,
                            pr.rect.left,
                            pr.rect.top + 1.0,
                            pill_w,
                            pill_h,
                            10.0,
                            true,
                            false,
                            TextAlign::Center,
                            &wht,
                        );
                    }

                    if sb.angle_deg.abs() > 4.0 {
                        target.SetTransform(&IDENTITY_MATRIX);
                    }
                }

                // Feedback / status overlays
                draw_feedback_banner(
                    target,
                    &d2d,
                    font_family,
                    &state,
                    canvas_x,
                    canvas_y,
                    canvas_size,
                    &mut new_hits,
                )?;
            }

            target.PopAxisAlignedClip();

            // Canvas rounded border
            let border_col = if state.show_original {
                d2d_color(0.95, 0.55, 0.12, 0.70)
            } else {
                d2d_color(0.3, 0.3, 0.35, 0.25)
            };
            let border_brush = target.CreateSolidColorBrush(&border_col, None)?;
            target.DrawRoundedRectangle(
                &D2D1_ROUNDED_RECT {
                    rect: cr,
                    radiusX: 8.0,
                    radiusY: 8.0,
                },
                &border_brush,
                1.0,
                None,
            );

            // 2. Floating Toolbar
            let tb_rect = D2D_RECT_F {
                left: toolbar_x as f32,
                top: toolbar_y as f32,
                right: (toolbar_x + toolbar_w) as f32,
                bottom: (toolbar_y + TOOLBAR_HEIGHT) as f32,
            };
            let tb_bg = target.CreateSolidColorBrush(
                &if dark {
                    d2d_color(0.16, 0.17, 0.19, 0.95)
                } else {
                    d2d_color(0.98, 0.98, 0.99, 0.95)
                },
                None,
            )?;
            let tb_border = target.CreateSolidColorBrush(
                &if dark {
                    d2d_color(1.0, 1.0, 1.0, 0.14)
                } else {
                    d2d_color(0.0, 0.0, 0.0, 0.14)
                },
                None,
            )?;
            target.FillRoundedRectangle(
                &D2D1_ROUNDED_RECT {
                    rect: tb_rect,
                    radiusX: 10.0,
                    radiusY: 10.0,
                },
                &tb_bg,
            );
            target.DrawRoundedRectangle(
                &D2D1_ROUNDED_RECT {
                    rect: tb_rect,
                    radiusX: 10.0,
                    radiusY: 10.0,
                },
                &tb_border,
                0.75,
                None,
            );

            let fg_col = if dark {
                d2d_color(0.92, 0.92, 0.95, 0.92)
            } else {
                d2d_color(0.12, 0.12, 0.14, 0.90)
            };
            let muted_col = if dark {
                d2d_color(0.72, 0.72, 0.76, 0.85)
            } else {
                d2d_color(0.40, 0.40, 0.45, 0.85)
            };
            let acc_col = d2d_color(0.15, 0.45, 0.96, 1.0);
            let fg_brush = target.CreateSolidColorBrush(&fg_col, None)?;
            let muted_brush = target.CreateSolidColorBrush(&muted_col, None)?;
            let acc_brush = target.CreateSolidColorBrush(&acc_col, None)?;
            let hov_brush = target.CreateSolidColorBrush(&d2d_color(0.5, 0.5, 0.55, 0.14), None)?;
            let act_bg = target.CreateSolidColorBrush(&d2d_color(0.15, 0.45, 0.96, 0.16), None)?;

            // Drag handle + status badge on left
            let status_txt = format!("⋮⋮ {}", state.status_badge());
            let drag_w = 104.0_f64;
            new_hits.push(HitBox {
                rect: Rect::new(toolbar_x + 4.0, toolbar_y + 2.0, drag_w, TOOLBAR_HEIGHT - 4.0),
                target: HitTarget::ToolbarDrag,
            });
            draw_text(
                &status_txt,
                toolbar_x as f32 + 10.0,
                toolbar_y as f32 + 7.0,
                drag_w as f32 - 8.0,
                20.0,
                11.0,
                true,
                false,
                TextAlign::Leading,
                &muted_brush,
            );

            // Action buttons from right to left
            let mut rx = toolbar_x + toolbar_w - 6.0;
            let btn_h = 24.0_f64;
            let btn_y = toolbar_y + (TOOLBAR_HEIGHT - btn_h) * 0.5;
            let en = state.english_ui;
            let buttons: Vec<(ToolbarBtnId, &str, bool, f64)> = {
                let mut v = vec![
                    (ToolbarBtnId::Close, "✕", false, 26.0),
                    (ToolbarBtnId::CopyJson, "{ }", false, 28.0),
                    (
                        ToolbarBtnId::CopyAll,
                        if state.copied_all {
                            if en { "Copied" } else { "已复制" }
                        } else if en {
                            "Copy"
                        } else {
                            "复制"
                        },
                        state.copied_all,
                        44.0,
                    ),
                ];
                if state.phase == RegionPhase::Ready && !state.document.blocks.is_empty() {
                    let label = match (en, state.favorite) {
                        (true, Some(true)) => "Saved",
                        (false, Some(true)) => "已收藏",
                        (true, Some(false)) => "Save",
                        (false, Some(false)) => "收藏",
                        (true, None) => "Retry",
                        (false, None) => "重试",
                    };
                    v.push((ToolbarBtnId::ToggleFavorite, label, state.favorite == Some(true), 54.0));
                }
                if state.online_configured {
                    v.push((
                        ToolbarBtnId::RetryVision,
                        if en { "Vision" } else { "识图" },
                        state.active_route == ActiveRegionRoute::VisionLlm,
                        38.0,
                    ));
                    v.push((
                        ToolbarBtnId::RetryText,
                        if en { "Text" } else { "文本" },
                        false,
                        36.0,
                    ));
                }
                v.push((
                    ToolbarBtnId::SurfaceMode,
                    if state.surface_mode == RegionSurfaceMode::InPlace {
                        if en { "InPlace" } else { "原地" }
                    } else if en {
                        "Card"
                    } else {
                        "卡片"
                    },
                    state.surface_mode == RegionSurfaceMode::Canvas,
                    38.0,
                ));
                v.push((
                    ToolbarBtnId::Compare,
                    if en { "Orig" } else { "原图" },
                    state.show_original,
                    38.0,
                ));
                v.push((ToolbarBtnId::Pin, "📌", state.is_pinned, 26.0));
                if state.is_detached {
                    v.push((
                        ToolbarBtnId::SnapBack,
                        if en { "Snap" } else { "归位" },
                        false,
                        36.0,
                    ));
                }
                v
            };

            for (id, label, active, w) in buttons {
                rx -= w;
                if rx < toolbar_x + drag_w {
                    break;
                }
                let rect = Rect::new(rx, btn_y, w, btn_h);
                new_hits.push(HitBox {
                    rect,
                    target: HitTarget::Button(id),
                });
                let dr = D2D1_ROUNDED_RECT {
                    rect: D2D_RECT_F {
                        left: rect.min_x() as f32,
                        top: rect.min_y() as f32,
                        right: rect.max_x() as f32,
                        bottom: rect.max_y() as f32,
                    },
                    radiusX: 6.0,
                    radiusY: 6.0,
                };
                if active {
                    target.FillRoundedRectangle(&dr, &act_bg);
                } else if hovered_btn == Some(id) {
                    target.FillRoundedRectangle(&dr, &hov_brush);
                }
                let text_brush = if active { &acc_brush } else { &fg_brush };
                draw_text(
                    label,
                    rect.min_x() as f32,
                    rect.min_y() as f32 + 4.0,
                    rect.width as f32,
                    rect.height as f32 - 4.0,
                    11.0,
                    active,
                    false,
                    TextAlign::Center,
                    text_brush,
                );
                rx -= 3.0;
            }

            Ok(())
        });

        self.hits = new_hits;
    }
}

#[allow(clippy::too_many_arguments)]
unsafe fn draw_feedback_banner(
    target: &ID2D1DCRenderTarget,
    d2d: &D2DResources,
    font_family: &str,
    state: &RegionOverlayState,
    canvas_x: f64,
    canvas_y: f64,
    canvas_size: Size,
    hits: &mut Vec<HitBox>,
) -> Result<(), windows::core::Error> {
    let pill_text: Option<&str> = match &state.phase {
        RegionPhase::Recognizing if state.document.blocks.is_empty() => {
            Some(if state.english_ui { "Recognizing layout…" } else { "正在识别排版结构…" })
        }
        RegionPhase::Translating { via_vision: true, .. } if state.document.blocks.is_empty() => {
            Some(if state.english_ui { "Analyzing with Vision…" } else { "正在多模态识图并定位排版…" })
        }
        RegionPhase::Error(msg) => Some(msg.as_str()),
        RegionPhase::Ready => state.status_notice.as_deref(),
        _ => None,
    };
    let Some(msg) = pill_text else {
        return Ok(());
    };

    let max_w = (canvas_size.width - 28.0).clamp(120.0, 360.0) as f32;
    let Ok(fmt) = d2d.create_text_format(font_family, 11.5, DWRITE_FONT_WEIGHT_MEDIUM) else {
        return Ok(());
    };
    let text_h = (d2d.measure_text_height(msg, max_w - 20.0, &fmt) as f32).clamp(18.0, 96.0);
    let box_w = max_w;
    let is_err = matches!(state.phase, RegionPhase::Error(_));
    let box_h = text_h + if is_err { 42.0 } else { 14.0 };
    let bx = (canvas_x + (canvas_size.width - box_w as f64) * 0.5) as f32;
    let by = if is_err || state.document.blocks.is_empty() {
        (canvas_y + (canvas_size.height - box_h as f64) * 0.5) as f32
    } else {
        (canvas_y + canvas_size.height - box_h as f64 - 8.0) as f32
    };

    let rr = D2D1_ROUNDED_RECT {
        rect: D2D_RECT_F {
            left: bx,
            top: by,
            right: bx + box_w,
            bottom: by + box_h,
        },
        radiusX: 10.0,
        radiusY: 10.0,
    };
    let bg = target.CreateSolidColorBrush(&d2d_color(0.08, 0.08, 0.10, 0.88), None)?;
    let fg = target.CreateSolidColorBrush(&d2d_color(0.96, 0.96, 0.98, 1.0), None)?;
    target.FillRoundedRectangle(&rr, &bg);

    let wide: Vec<u16> = OsStr::new(msg).encode_wide().collect();
    target.DrawText(
        &wide,
        &fmt,
        &D2D_RECT_F {
            left: bx + 10.0,
            top: by + 7.0,
            right: bx + box_w - 10.0,
            bottom: by + text_h + 10.0,
        },
        &fg,
        D2D1_DRAW_TEXT_OPTIONS_CLIP,
        d2d_measuring_mode(),
    );

    if is_err {
        let btn_w = 78.0_f64;
        let btn_h = 22.0_f64;
        let demo_rect = Rect::new(
            (bx + (box_w - btn_w as f32) * 0.5) as f64,
            (by + text_h + 14.0) as f64,
            btn_w,
            btn_h,
        );
        hits.push(HitBox {
            rect: demo_rect,
            target: HitTarget::Button(ToolbarBtnId::LoadDemo),
        });
        let btn_bg = target.CreateSolidColorBrush(&d2d_color(0.15, 0.45, 0.96, 0.92), None)?;
        target.FillRoundedRectangle(
            &D2D1_ROUNDED_RECT {
                rect: D2D_RECT_F {
                    left: demo_rect.min_x() as f32,
                    top: demo_rect.min_y() as f32,
                    right: demo_rect.max_x() as f32,
                    bottom: demo_rect.max_y() as f32,
                },
                radiusX: 6.0,
                radiusY: 6.0,
            },
            &btn_bg,
        );
        let lbl = if state.english_ui { "Demo" } else { "模拟演示" };
        let w_lbl: Vec<u16> = OsStr::new(lbl).encode_wide().collect();
        target.DrawText(
            &w_lbl,
            &fmt,
            &D2D_RECT_F {
                left: demo_rect.min_x() as f32 + 10.0,
                top: demo_rect.min_y() as f32 + 3.0,
                right: demo_rect.max_x() as f32 - 4.0,
                bottom: demo_rect.max_y() as f32,
            },
            &fg,
            D2D1_DRAW_TEXT_OPTIONS_CLIP,
            d2d_measuring_mode(),
        );
    }

    Ok(())
}

#[allow(clippy::too_many_arguments)]
unsafe fn draw_rich_math_block(
    target: &ID2D1DCRenderTarget,
    d2d: &D2DResources,
    font_family: &str,
    raw: &str,
    frame: Rect,
    base_size: f32,
    line_spacing: f32,
    base_bold: bool,
    align: TextAlign,
    center_vertically: bool,
    brush: &ID2D1SolidColorBrush,
) -> Result<(), windows::core::Error> {
    let tokens = tokenize_math_flow(raw);
    if tokens.is_empty() {
        return Ok(());
    }

    struct MeasuredToken {
        token: MathFlowToken,
        width: f32,
        height: f32,
        frac_num_w: f32,
        frac_den_w: f32,
        frac_h: f32,
    }

    let measure_str = |text: &str, size: f32, bold: bool, italic: bool| -> (f32, f32) {
        let weight = if bold {
            DWRITE_FONT_WEIGHT_BOLD
        } else {
            DWRITE_FONT_WEIGHT_NORMAL
        };
        let Ok(fmt) = d2d.create_text_format(font_family, size.max(6.5), weight) else {
            return (text.chars().count() as f32 * size * 0.6, size * 1.2);
        };
        let wide: Vec<u16> = OsStr::new(text).encode_wide().collect();
        let Ok(layout) = d2d.dwrite_factory.CreateTextLayout(&wide, &fmt, 2000.0, 200.0) else {
            return (text.chars().count() as f32 * size * 0.6, size * 1.2);
        };
        if italic {
            let _ = layout.SetFontStyle(
                windows::Win32::Graphics::DirectWrite::DWRITE_FONT_STYLE_ITALIC,
                windows::Win32::Graphics::DirectWrite::DWRITE_TEXT_RANGE {
                    startPosition: 0,
                    length: wide.len() as u32,
                },
            );
        }
        let mut metrics = DWRITE_TEXT_METRICS::default();
        if layout.GetMetrics(&mut metrics).is_ok() {
            (
                metrics.widthIncludingTrailingWhitespace.max(metrics.width).max(1.0),
                metrics.height.max(size * 1.15),
            )
        } else {
            (text.chars().count() as f32 * size * 0.6, size * 1.2)
        }
    };

    let mut measured = Vec::with_capacity(tokens.len());
    for tok in tokens {
        match tok {
            MathFlowToken::Text { ref text, bold } => {
                let (w, h) = measure_str(text, base_size, bold || base_bold, false);
                measured.push(MeasuredToken {
                    token: tok,
                    width: w,
                    height: h,
                    frac_num_w: 0.0,
                    frac_den_w: 0.0,
                    frac_h: 0.0,
                });
            }
            MathFlowToken::MathRun {
                ref text,
                italic,
                size_scale,
                ..
            } => {
                let (w, h) = measure_str(text, (base_size * size_scale).max(6.5), base_bold, italic);
                measured.push(MeasuredToken {
                    token: tok,
                    width: w,
                    height: h,
                    frac_num_w: 0.0,
                    frac_den_w: 0.0,
                    frac_h: 0.0,
                });
            }
            MathFlowToken::Fraction { ref num, ref den } => {
                let fs = (base_size * 0.78).max(6.5);
                let (nw, nh) = measure_str(num, fs, base_bold, true);
                let (dw, dh) = measure_str(den, fs, base_bold, true);
                let w = nw.max(dw) + 6.0;
                let h = nh + dh + 3.0;
                measured.push(MeasuredToken {
                    token: tok,
                    width: w,
                    height: h,
                    frac_num_w: nw,
                    frac_den_w: dw,
                    frac_h: nh,
                });
            }
        }
    }

    let max_w = frame.width as f32;
    let mut rows: Vec<(Vec<&MeasuredToken>, f32, f32)> = Vec::new();
    let mut cur_items: Vec<&MeasuredToken> = Vec::new();
    let mut cur_w = 0.0_f32;
    let mut cur_h = 0.0_f32;
    for item in &measured {
        if !cur_items.is_empty() && cur_w + item.width > max_w {
            rows.push((cur_items, cur_w, cur_h));
            cur_items = Vec::new();
            cur_w = 0.0;
            cur_h = 0.0;
        }
        cur_w += item.width;
        cur_h = cur_h.max(item.height);
        cur_items.push(item);
    }
    if !cur_items.is_empty() {
        rows.push((cur_items, cur_w, cur_h));
    }

    let gap_y = line_spacing.max(1.0);
    let total_h: f32 =
        rows.iter().map(|r| r.2).sum::<f32>() + (rows.len().saturating_sub(1) as f32) * gap_y;
    let mut y = if center_vertically && frame.height as f32 > total_h {
        frame.min_y() as f32 + (frame.height as f32 - total_h) * 0.5
    } else {
        frame.min_y() as f32
    };

    for (items, row_w, row_h) in rows {
        let x_off = match align {
            TextAlign::Leading => 0.0,
            TextAlign::Center => ((max_w - row_w) * 0.5).max(0.0),
            TextAlign::Trailing => (max_w - row_w).max(0.0),
        };
        let mut x = frame.min_x() as f32 + x_off;
        for item in items {
            let item_y = y + (row_h - item.height) * 0.5;
            match &item.token {
                MathFlowToken::Text { text, bold } => {
                    let weight = if *bold || base_bold {
                        DWRITE_FONT_WEIGHT_SEMI_BOLD
                    } else {
                        DWRITE_FONT_WEIGHT_NORMAL
                    };
                    if let Ok(fmt) = d2d.create_text_format(font_family, base_size.max(6.5), weight) {
                        let wide: Vec<u16> = OsStr::new(text).encode_wide().collect();
                        target.DrawText(
                            &wide,
                            &fmt,
                            &D2D_RECT_F {
                                left: x,
                                top: item_y,
                                right: x + item.width + 4.0,
                                bottom: item_y + item.height + 2.0,
                            },
                            brush,
                            D2D1_DRAW_TEXT_OPTIONS_CLIP,
                            d2d_measuring_mode(),
                        );
                    }
                }
                MathFlowToken::MathRun {
                    text,
                    italic,
                    baseline_shift,
                    size_scale,
                } => {
                    let fs = (base_size * size_scale).max(6.5);
                    if let Ok(fmt) = d2d.create_text_format(font_family, fs, DWRITE_FONT_WEIGHT_NORMAL) {
                        let wide: Vec<u16> = OsStr::new(text).encode_wide().collect();
                        if let Ok(layout) = d2d.dwrite_factory.CreateTextLayout(
                            &wide,
                            &fmt,
                            item.width + 6.0,
                            item.height + 4.0,
                        ) {
                            if *italic {
                                let _ = layout.SetFontStyle(
                                    windows::Win32::Graphics::DirectWrite::DWRITE_FONT_STYLE_ITALIC,
                                    windows::Win32::Graphics::DirectWrite::DWRITE_TEXT_RANGE {
                                        startPosition: 0,
                                        length: wide.len() as u32,
                                    },
                                );
                            }
                            let shifted_y = item_y + baseline_shift * base_size;
                            target.DrawTextLayout(
                                D2D_POINT_2F { x, y: shifted_y },
                                &layout,
                                brush,
                                D2D1_DRAW_TEXT_OPTIONS_CLIP,
                            );
                        }
                    }
                }
                MathFlowToken::Fraction { num, den } => {
                    let fs = (base_size * 0.78).max(6.5);
                    if let Ok(fmt) = d2d.create_text_format(font_family, fs, DWRITE_FONT_WEIGHT_NORMAL) {
                        let num_w_wide: Vec<u16> = OsStr::new(num).encode_wide().collect();
                        let den_w_wide: Vec<u16> = OsStr::new(den).encode_wide().collect();
                        let nx = x + (item.width - item.frac_num_w) * 0.5;
                        let dx = x + (item.width - item.frac_den_w) * 0.5;
                        if let Ok(nl) = d2d.dwrite_factory.CreateTextLayout(&num_w_wide, &fmt, item.width + 4.0, item.frac_h + 2.0) {
                            let _ = nl.SetFontStyle(
                                windows::Win32::Graphics::DirectWrite::DWRITE_FONT_STYLE_ITALIC,
                                windows::Win32::Graphics::DirectWrite::DWRITE_TEXT_RANGE {
                                    startPosition: 0,
                                    length: num_w_wide.len() as u32,
                                },
                            );
                            target.DrawTextLayout(
                                D2D_POINT_2F { x: nx, y: item_y },
                                &nl,
                                brush,
                                D2D1_DRAW_TEXT_OPTIONS_CLIP,
                            );
                        }
                        let bar_y = item_y + item.frac_h + 1.0;
                        target.DrawLine(
                            D2D_POINT_2F { x: x + 2.0, y: bar_y },
                            D2D_POINT_2F { x: x + item.width - 2.0, y: bar_y },
                            brush,
                            0.9,
                            None,
                        );
                        if let Ok(dl) = d2d.dwrite_factory.CreateTextLayout(&den_w_wide, &fmt, item.width + 4.0, item.height) {
                            let _ = dl.SetFontStyle(
                                windows::Win32::Graphics::DirectWrite::DWRITE_FONT_STYLE_ITALIC,
                                windows::Win32::Graphics::DirectWrite::DWRITE_TEXT_RANGE {
                                    startPosition: 0,
                                    length: den_w_wide.len() as u32,
                                },
                            );
                            target.DrawTextLayout(
                                D2D_POINT_2F { x: dx, y: bar_y + 1.5 },
                                &dl,
                                brush,
                                D2D1_DRAW_TEXT_OPTIONS_CLIP,
                            );
                        }
                    }
                }
            }
            x += item.width;
        }
        y += row_h + gap_y;
    }
    Ok(())
}

fn rgba_to_premul_bgra(rgba: &[u8]) -> Vec<u8> {
    let mut out = vec![0u8; rgba.len()];
    for (src, dst) in rgba
        .as_chunks::<4>()
        .0
        .iter()
        .zip(out.as_chunks_mut::<4>().0.iter_mut())
    {
        let a = src[3] as u16;
        dst[0] = ((src[2] as u16 * a) / 255) as u8;
        dst[1] = ((src[1] as u16 * a) / 255) as u8;
        dst[2] = ((src[0] as u16 * a) / 255) as u8;
        dst[3] = src[3];
    }
    out
}

unsafe extern "system" fn overlay_wnd_proc(
    hwnd: HWND,
    msg: u32,
    wparam: WPARAM,
    lparam: LPARAM,
) -> LRESULT {
    let ptr = GetWindowLongPtrW(hwnd, GWLP_USERDATA) as *const RefCell<OverlayInner>;
    if ptr.is_null() {
        return DefWindowProcW(hwnd, msg, wparam, lparam);
    }
    let inner = Rc::from_raw(ptr);
    let _keep = Rc::clone(&inner);
    std::mem::forget(inner);

    match msg {
        WM_ERASEBKGND => LRESULT(1),
        WM_NCHITTEST => LRESULT(HTCLIENT as isize),
        WM_KEYDOWN => {
            if wparam.0 == VK_ESCAPE.0 as usize {
                if let Some(cb) = _keep.borrow_mut().on_action.as_mut() {
                    cb(RegionOverlayAction::Close);
                }
            } else if wparam.0 == VK_SPACE.0 as usize {
                if let Some(cb) = _keep.borrow_mut().on_action.as_mut() {
                    cb(RegionOverlayAction::ToggleOriginal);
                }
            }
            LRESULT(0)
        }
        WM_MOUSEMOVE => {
            let lx = (lparam.0 as i32 & 0xFFFF) as i16 as f64;
            let ly = ((lparam.0 as i32 >> 16) & 0xFFFF) as i16 as f64;
            let mut st = _keep.borrow_mut();
            if st.dragging {
                let mut cur = POINT::default();
                let _ = GetCursorPos(&mut cur);
                let dx = (cur.x - st.drag_start_screen.x) as f64;
                let dy = (cur.y - st.drag_start_screen.y) as f64;
                st.win_x = st.drag_win_origin.0 + dx;
                st.win_y = st.drag_win_origin.1 + dy;
                let dist = ((st.win_x - st.origin_x).powi(2) + (st.win_y - st.origin_y).powi(2)).sqrt();
                if dist > 6.0 && (!st.state.is_detached || !st.state.is_pinned) {
                    st.state.is_detached = true;
                    st.state.is_pinned = true;
                }
                st.render();
                return LRESULT(0);
            }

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

            let pt = Point::new(lx, ly);
            let mut hit_btn = None;
            let mut hit_block = None;
            let mut on_drag = false;
            for hb in st.hits.iter().rev() {
                if hb.rect.contains_point(pt) {
                    match &hb.target {
                        HitTarget::ToolbarDrag => on_drag = true,
                        HitTarget::Button(id) => hit_btn = Some(*id),
                        HitTarget::Block(b) => hit_block = Some(b.id.clone()),
                    }
                    break;
                }
            }
            let cur_id = if on_drag {
                IDC_SIZEALL
            } else if hit_btn.is_some() || hit_block.is_some() {
                IDC_HAND
            } else {
                IDC_ARROW
            };
            if let Ok(cur) = LoadCursorW(None, cur_id) {
                SetCursor(cur);
            }
            if st.hovered_btn != hit_btn || st.state.hovered_block_id != hit_block {
                st.hovered_btn = hit_btn;
                st.state.hovered_block_id = hit_block;
                st.render();
            }
            LRESULT(0)
        }
        WM_MOUSELEAVE => {
            let mut st = _keep.borrow_mut();
            st.tracking_mouse = false;
            if st.hovered_btn.is_some() || st.state.hovered_block_id.is_some() {
                st.hovered_btn = None;
                st.state.hovered_block_id = None;
                st.render();
            }
            LRESULT(0)
        }
        WM_LBUTTONDOWN => {
            let lx = (lparam.0 as i32 & 0xFFFF) as i16 as f64;
            let ly = ((lparam.0 as i32 >> 16) & 0xFFFF) as i16 as f64;
            let pt = Point::new(lx, ly);
            let hit = _keep
                .borrow()
                .hits
                .iter()
                .rev()
                .find(|hb| hb.rect.contains_point(pt))
                .map(|hb| hb.target.clone());
            match hit {
                Some(HitTarget::ToolbarDrag) => {
                    let mut st = _keep.borrow_mut();
                    let mut cur = POINT::default();
                    let _ = GetCursorPos(&mut cur);
                    st.dragging = true;
                    st.drag_start_screen = cur;
                    st.drag_win_origin = (st.win_x, st.win_y);
                    SetCapture(hwnd);
                }
                Some(HitTarget::Button(id)) => {
                    let action = match id {
                        ToolbarBtnId::Close => RegionOverlayAction::Close,
                        ToolbarBtnId::Compare => RegionOverlayAction::ToggleOriginal,
                        ToolbarBtnId::SurfaceMode => RegionOverlayAction::ToggleSurfaceMode,
                        ToolbarBtnId::Pin => RegionOverlayAction::TogglePin,
                        ToolbarBtnId::SnapBack => RegionOverlayAction::SnapBack,
                        ToolbarBtnId::RetryText => RegionOverlayAction::RetryTextLlm,
                        ToolbarBtnId::RetryVision => RegionOverlayAction::RetryVisionLlm,
                        ToolbarBtnId::ToggleFavorite => RegionOverlayAction::ToggleFavorite,
                        ToolbarBtnId::CopyAll => RegionOverlayAction::CopyAll,
                        ToolbarBtnId::CopyJson => RegionOverlayAction::CopyProtocolJson,
                        ToolbarBtnId::LoadDemo => RegionOverlayAction::LoadMockDemo,
                    };
                    if let Some(cb) = _keep.borrow_mut().on_action.as_mut() {
                        cb(action);
                    }
                }
                Some(HitTarget::Block(block)) => {
                    if let Some(cb) = _keep.borrow_mut().on_action.as_mut() {
                        cb(RegionOverlayAction::CopyBlock(block));
                    }
                }
                None => {}
            }
            LRESULT(0)
        }
        WM_LBUTTONUP => {
            let was_dragging = _keep.borrow().dragging;
            if was_dragging {
                _keep.borrow_mut().dragging = false;
                let _ = ReleaseCapture();
            }
            LRESULT(0)
        }
        _ => DefWindowProcW(hwnd, msg, wparam, lparam),
    }
}
