use std::cell::RefCell;
use std::collections::{HashMap, HashSet};
use std::ffi::OsStr;
use std::os::windows::ffi::OsStrExt;
use std::rc::Rc;

use presstrans_core::{
    AccentKind, BlockRole, CanvasSize, FontWeight, LayoutTextBlock, MathNode, Point, Rect,
    RegionBlockMerger, RegionInlineSegment, RegionLayoutSolver, RegionMathParser,
    RegionTranslationDocument, RgbaImage, Size, SolvedBlock, SourceMode, StyleKind, SurfaceTheme,
    TextAlign,
};
use presstrans_platform::{
    set_dismissal_paused, PopupFont, PopupInk, PopupStyle, RegionInteractionMode,
};
use windows::core::w;
use windows::Foundation::Numerics::Matrix3x2;
use windows::Win32::Foundation::{BOOL, HWND, LPARAM, LRESULT, POINT, WPARAM};
use windows::Win32::Graphics::Direct2D::Common::{
    D2D1_ALPHA_MODE_PREMULTIPLIED, D2D1_PIXEL_FORMAT, D2D_POINT_2F, D2D_RECT_F, D2D_SIZE_U,
};
use windows::Win32::Graphics::Direct2D::{
    ID2D1DCRenderTarget, ID2D1SolidColorBrush, D2D1_ANTIALIAS_MODE_PER_PRIMITIVE,
    D2D1_BITMAP_INTERPOLATION_MODE_LINEAR, D2D1_BITMAP_PROPERTIES, D2D1_DRAW_TEXT_OPTIONS_CLIP,
    D2D1_ROUNDED_RECT,
};
use windows::Win32::Graphics::DirectWrite::{
    IDWriteTextFormat, IDWriteTextLayout, DWRITE_FONT_STYLE_ITALIC, DWRITE_FONT_WEIGHT,
    DWRITE_FONT_WEIGHT_BOLD, DWRITE_FONT_WEIGHT_MEDIUM, DWRITE_FONT_WEIGHT_NORMAL,
    DWRITE_FONT_WEIGHT_SEMI_BOLD, DWRITE_HIT_TEST_METRICS, DWRITE_LINE_SPACING_METHOD_UNIFORM,
    DWRITE_PARAGRAPH_ALIGNMENT_CENTER, DWRITE_PARAGRAPH_ALIGNMENT_NEAR,
    DWRITE_TEXT_ALIGNMENT_CENTER, DWRITE_TEXT_ALIGNMENT_LEADING, DWRITE_TEXT_ALIGNMENT_TRAILING,
    DWRITE_TEXT_METRICS, DWRITE_TEXT_RANGE, DWRITE_WORD_WRAPPING_NO_WRAP,
    DWRITE_WORD_WRAPPING_WRAP,
};
use windows::Win32::Graphics::Dxgi::Common::DXGI_FORMAT_B8G8R8A8_UNORM;
use windows::Win32::System::LibraryLoader::GetModuleHandleW;
use windows::Win32::UI::Input::KeyboardAndMouse::{
    GetDoubleClickTime, GetKeyState, ReleaseCapture, SetCapture, SetFocus, TrackMouseEvent,
    TME_LEAVE, TRACKMOUSEEVENT, VK_CONTROL, VK_ESCAPE, VK_SPACE,
};
use windows::Win32::UI::WindowsAndMessaging::{
    AppendMenuW, CreatePopupMenu, CreateWindowExW, DefWindowProcW, DestroyMenu, DestroyWindow,
    GetCursorPos, GetWindowLongPtrW, LoadCursorW, RegisterClassExW, SetCursor, SetForegroundWindow,
    SetWindowLongPtrW, SetWindowPos, ShowWindow, TrackPopupMenu, GWLP_USERDATA, HWND_TOPMOST,
    HTCLIENT, IDC_ARROW, IDC_HAND, IDC_IBEAM, IDC_SIZEALL, MF_SEPARATOR, MF_STRING,
    SWP_NOACTIVATE, SWP_NOMOVE, SWP_NOSIZE, SW_HIDE, SW_SHOWNOACTIVATE, TPM_LEFTALIGN,
    TPM_RETURNCMD, TPM_RIGHTBUTTON, WM_ERASEBKGND, WM_KEYDOWN, WM_LBUTTONDOWN, WM_LBUTTONUP,
    WM_MOUSEMOVE, WM_NCHITTEST, WM_RBUTTONUP, WNDCLASSEXW, WS_EX_LAYERED, WS_EX_TOOLWINDOW,
    WS_EX_TOPMOST, WS_POPUP,
};

use super::d2d::{d2d_color, d2d_measuring_mode, D2DResources};

const WM_MOUSELEAVE: u32 = 0x02A3;
const TOOLBAR_HEIGHT: f64 = 36.0;
const TOOLBAR_GAP: f64 = 6.0;
const TOOLBAR_MIN_WIDTH: f64 = 446.0;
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
    ToggleInteractionMode,
    TogglePin,
    SnapBack,
    CopyAll,
    CopyText(String),
    ToggleFavorite,
    CopyProtocolJson,
    CopyBlock(Box<LayoutTextBlock>),
    RetryTextLlm,
    RetryVisionLlm,
    Reselect,
    OpenSettings,
    LoadMockDemo,
}

#[derive(Debug, Clone)]
pub struct RegionOverlayState {
    pub phase: RegionPhase,
    pub document: RegionTranslationDocument,
    pub captured_image: Option<RgbaImage>,
    pub surface_mode: RegionSurfaceMode,
    pub interaction_mode: RegionInteractionMode,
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
            interaction_mode: RegionInteractionMode::ClickCopy,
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

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub struct TextCaret {
    pub block_idx: usize,
    pub utf16_pos: u32,
}

/// Strips matched `**...**` bold markers and returns `(plain_text, utf16_bold_spans)`.
pub fn parse_bold_spans(raw: &str) -> (String, Vec<(u32, u32)>) {
    let mut plain = String::with_capacity(raw.len());
    let mut spans: Vec<(u32, u32)> = Vec::new();
    let mut utf16_pos: u32 = 0;
    let mut rest = raw;
    let mut bold_start: Option<u32> = None;

    while let Some(idx) = rest.find("**") {
        let before = &rest[..idx];
        plain.push_str(before);
        utf16_pos += before.encode_utf16().count() as u32;
        rest = &rest[idx + 2..];
        if let Some(start) = bold_start.take() {
            let len = utf16_pos.saturating_sub(start);
            if len > 0 {
                spans.push((start, len));
            }
        } else if rest.contains("**") {
            bold_start = Some(utf16_pos);
        } else {
            plain.push_str("**");
            utf16_pos += 2;
        }
    }
    plain.push_str(rest);
    (plain, spans)
}

/// Safely slices `text` using UTF-16 code-unit offsets (matching DirectWrite indices).
pub fn extract_utf16_slice(text: &str, start_u16: u32, end_u16: u32) -> String {
    let units: Vec<u16> = text.encode_utf16().collect();
    let total = units.len();
    let s = (start_u16 as usize).min(total);
    let e = (end_u16 as usize).min(total);
    if e <= s {
        return String::new();
    }
    String::from_utf16_lossy(&units[s..e])
}

fn char_select_kind(c: char) -> u8 {
    if c.is_ascii_alphanumeric() || c == '_' {
        1
    } else if c.is_whitespace() {
        2
    } else if (c as u32) >= 0x2E80 {
        3
    } else {
        4
    }
}

/// Returns `(start_u16, end_u16)` for double-click word selection at `pos_u16`.
pub fn select_word_bounds_utf16(text: &str, pos_u16: u32) -> (u32, u32) {
    let mut chars: Vec<(char, u32, u32)> = Vec::new();
    let mut off: u32 = 0;
    for c in text.chars() {
        let len = c.len_utf16() as u32;
        chars.push((c, off, off + len));
        off += len;
    }
    if chars.is_empty() {
        return (0, 0);
    }
    let idx = chars
        .iter()
        .position(|&(_, s, e)| pos_u16 >= s && pos_u16 < e)
        .unwrap_or(chars.len() - 1);
    let kind = char_select_kind(chars[idx].0);
    if kind == 3 {
        // Double-clicking a CJK character selects that single character predictably.
        return (chars[idx].1, chars[idx].2);
    }
    if kind == 4 {
        return (chars[idx].1, chars[idx].2);
    }
    let mut lo = idx;
    while lo > 0 && char_select_kind(chars[lo - 1].0) == kind {
        lo -= 1;
    }
    let mut hi = idx;
    while hi + 1 < chars.len() && char_select_kind(chars[hi + 1].0) == kind {
        hi += 1;
    }
    (chars[lo].1, chars[hi].2)
}

/// Collects selected plain text across blocks between `anchor` and `focus` (forward or backward).
pub fn collect_selected_text(
    texts: &[&str],
    anchor: TextCaret,
    focus: TextCaret,
) -> Option<String> {
    if texts.is_empty() || anchor == focus {
        return None;
    }
    let (start, end) = if anchor <= focus {
        (anchor, focus)
    } else {
        (focus, anchor)
    };
    let last_idx = texts.len() - 1;
    let s_blk = start.block_idx.min(last_idx);
    let e_blk = end.block_idx.min(last_idx);
    let mut parts: Vec<String> = Vec::new();
    for (idx, text) in texts.iter().enumerate().take(e_blk + 1).skip(s_blk) {
        let len_u16 = text.encode_utf16().count() as u32;
        let s = if idx == s_blk { start.utf16_pos } else { 0 };
        let e = if idx == e_blk { end.utf16_pos } else { len_u16 };
        let slice = extract_utf16_slice(text, s, e);
        if !slice.is_empty() {
            parts.push(slice);
        }
    }
    let joined = parts.join("\n");
    (!joined.is_empty()).then_some(joined)
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum ToolbarBtnId {
    Compare,
    SelectMode,
    Pin,
    SnapBack,
    Reselect,
    RetryText,
    OpenSettings,
    CopyAll,
    ToggleFavorite,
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
    angle_deg: f64,
    target: HitTarget,
}

impl HitBox {
    fn contains_point(&self, pt: Point) -> bool {
        if self.angle_deg.abs() <= 4.0 {
            return self.rect.contains_point(pt);
        }
        let cx = self.rect.mid_x();
        let cy = self.rect.mid_y();
        let dx = pt.x - cx;
        let dy = pt.y - cy;
        let rad = (-self.angle_deg).to_radians();
        let (sin, cos) = rad.sin_cos();
        let local = Point::new(cx + dx * cos - dy * sin, cy + dx * sin + dy * cos);
        self.rect.contains_point(local)
    }
}

type ImageCacheKey = (u32, u32, usize, u64);

fn img_cache_key(img: &RgbaImage) -> ImageCacheKey {
    let mut h: u64 = 0xcbf29ce484222325;
    let feed = |h: &mut u64, slice: &[u8]| {
        for &b in slice {
            *h ^= b as u64;
            *h = h.wrapping_mul(0x100000001b3);
        }
    };
    let len = img.data.len();
    let head = len.min(64);
    feed(&mut h, &img.data[..head]);
    if len > 128 {
        let mid = len / 2;
        feed(&mut h, &img.data[mid..mid + 64]);
        feed(&mut h, &img.data[len - 64..]);
    }
    (img.width, img.height, len, h)
}

fn dwrite_weight(w: FontWeight) -> DWRITE_FONT_WEIGHT {
    match w {
        FontWeight::Regular => DWRITE_FONT_WEIGHT_NORMAL,
        FontWeight::Medium => DWRITE_FONT_WEIGHT_MEDIUM,
        FontWeight::Semibold => DWRITE_FONT_WEIGHT_SEMI_BOLD,
        FontWeight::Bold => DWRITE_FONT_WEIGHT_BOLD,
    }
}

fn dwrite_align(align: TextAlign) -> windows::Win32::Graphics::DirectWrite::DWRITE_TEXT_ALIGNMENT {
    match align {
        TextAlign::Leading => DWRITE_TEXT_ALIGNMENT_LEADING,
        TextAlign::Center => DWRITE_TEXT_ALIGNMENT_CENTER,
        TextAlign::Trailing => DWRITE_TEXT_ALIGNMENT_TRAILING,
    }
}

struct SelectableBlock {
    plain_text: String,
    utf16_len: u32,
    text_rect: Rect,
    angle_deg: f64,
    layout: IDWriteTextLayout,
}

impl SelectableBlock {
    fn to_local_point(&self, pt: Point) -> Point {
        if self.angle_deg.abs() <= 4.0 {
            return Point::new(pt.x - self.text_rect.min_x(), pt.y - self.text_rect.min_y());
        }
        let cx = self.text_rect.mid_x();
        let cy = self.text_rect.mid_y();
        let dx = pt.x - cx;
        let dy = pt.y - cy;
        let rad = (-self.angle_deg).to_radians();
        let (sin, cos) = rad.sin_cos();
        let unrot_x = cx + dx * cos - dy * sin;
        let unrot_y = cy + dx * sin + dy * cos;
        Point::new(unrot_x - self.text_rect.min_x(), unrot_y - self.text_rect.min_y())
    }

    fn contains_padded(&self, pt: Point, pad: f64) -> bool {
        let local = self.to_local_point(pt);
        local.x >= -pad
            && local.x <= self.text_rect.width + pad
            && local.y >= -pad
            && local.y <= self.text_rect.height + pad
    }
}

type ActionCallback = Box<dyn FnMut(RegionOverlayAction)>;

struct OverlayInner {
    hwnd: HWND,
    d2d: Rc<D2DResources>,
    state: RegionOverlayState,
    scale: f64,
    cached_bgra: Option<(ImageCacheKey, Vec<u8>)>,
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
    selectable_blocks: Vec<SelectableBlock>,
    sel_anchor: Option<TextCaret>,
    sel_focus: Option<TextCaret>,
    selecting_text: bool,
    last_click_at: Option<std::time::Instant>,
    last_click_pt: Point,
    click_count: u8,
    hovered_btn: Option<ToolbarBtnId>,
    hovering_toolbar: bool,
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
            scale: 1.0,
            cached_bgra: None,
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
            selectable_blocks: Vec::new(),
            sel_anchor: None,
            sel_focus: None,
            selecting_text: false,
            last_click_at: None,
            last_click_pt: Point::ZERO,
            click_count: 0,
            hovered_btn: None,
            hovering_toolbar: false,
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

    pub fn present(
        &self,
        selection_px: Rect,
        work_area_px: Rect,
        scale: f64,
        state: RegionOverlayState,
    ) {
        let scale = scale.max(1.0);
        let selection = Rect::new(
            selection_px.x / scale,
            selection_px.y / scale,
            selection_px.width / scale,
            selection_px.height / scale,
        );
        let work_area = Rect::new(
            work_area_px.x / scale,
            work_area_px.y / scale,
            work_area_px.width / scale,
            work_area_px.height / scale,
        );

        let mut st = self.inner.borrow_mut();
        st.scale = scale;
        st.state = state;
        st.state.document.canvas = CanvasSize::new(selection.width, selection.height);
        st.cached_bgra = None;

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

        st.origin_x = (panel_x - SHADOW_PAD) * scale;
        st.origin_y = (panel_y - SHADOW_PAD) * scale;
        st.win_x = st.origin_x;
        st.win_y = st.origin_y;
        st.win_w = panel_width + SHADOW_PAD * 2.0;
        st.win_h = panel_h + SHADOW_PAD * 2.0;
        st.toolbar_on_top = toolbar_on_top;
        st.canvas_leading_offset = canvas_leading_offset;
        st.clear_selection();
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
        let prev_mode = st.state.interaction_mode;
        let prev_orig = st.state.show_original;
        f(&mut st.state);
        if st.state.interaction_mode != prev_mode
            || (st.state.show_original && !prev_orig)
        {
            st.clear_selection();
        }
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
        st.clear_selection();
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
    fn clear_selection(&mut self) {
        self.sel_anchor = None;
        self.sel_focus = None;
        self.selecting_text = false;
    }

    fn selected_text(&self) -> Option<String> {
        let anchor = self.sel_anchor?;
        let focus = self.sel_focus?;
        let texts: Vec<&str> = self
            .selectable_blocks
            .iter()
            .map(|b| b.plain_text.as_str())
            .collect();
        collect_selected_text(&texts, anchor, focus)
    }

    fn hit_test_layout(sb: &SelectableBlock, block_idx: usize, local: Point) -> TextCaret {
        let mut is_trailing = BOOL(0);
        let mut is_inside = BOOL(0);
        let mut metrics = DWRITE_HIT_TEST_METRICS::default();
        let lx = (local.x as f32).clamp(0.0, sb.text_rect.width.max(1.0) as f32);
        let ly = (local.y as f32).clamp(0.0, sb.text_rect.height.max(1.0) as f32);
        let ok = unsafe {
            sb.layout
                .HitTestPoint(lx, ly, &mut is_trailing, &mut is_inside, &mut metrics)
                .is_ok()
        };
        let pos = if ok {
            let base = metrics.textPosition;
            let extra = if is_trailing.as_bool() {
                metrics.length.max(1)
            } else {
                0
            };
            base.saturating_add(extra).min(sb.utf16_len)
        } else if local.x <= 0.0 {
            0
        } else {
            sb.utf16_len
        };
        TextCaret {
            block_idx,
            utf16_pos: pos,
        }
    }

    fn hit_test_caret(&self, pt: Point, nearest_fallback: bool) -> Option<TextCaret> {
        if self.selectable_blocks.is_empty() {
            return None;
        }
        for (idx, sb) in self.selectable_blocks.iter().enumerate().rev() {
            if sb.contains_padded(pt, 4.0) {
                return Some(Self::hit_test_layout(sb, idx, sb.to_local_point(pt)));
            }
        }
        if !nearest_fallback {
            return None;
        }
        // Dragging across margins/gaps selects the closest block vertically.
        let mut best: Option<(usize, f64)> = None;
        for (idx, sb) in self.selectable_blocks.iter().enumerate() {
            let r = sb.text_rect;
            let dy = if pt.y < r.min_y() {
                r.min_y() - pt.y
            } else if pt.y > r.max_y() {
                pt.y - r.max_y()
            } else {
                0.0
            };
            let dx = if pt.x < r.min_x() {
                r.min_x() - pt.x
            } else if pt.x > r.max_x() {
                pt.x - r.max_x()
            } else {
                0.0
            };
            let score = dy * 1000.0 + dx;
            if best.is_none_or(|(_, b)| score < b) {
                best = Some((idx, score));
            }
        }
        let (idx, _) = best?;
        let sb = &self.selectable_blocks[idx];
        let local = sb.to_local_point(pt);
        if pt.y < sb.text_rect.min_y() - 6.0 {
            return Some(TextCaret {
                block_idx: idx,
                utf16_pos: 0,
            });
        }
        if pt.y > sb.text_rect.max_y() + 6.0 {
            return Some(TextCaret {
                block_idx: idx,
                utf16_pos: sb.utf16_len,
            });
        }
        Some(Self::hit_test_layout(sb, idx, local))
    }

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
        let scale = self.scale.max(1.0);
        let win_x = self.win_x.round() as i32;
        let win_y = self.win_y.round() as i32;
        let win_w = (self.win_w * scale).ceil().max(1.0) as i32;
        let win_h = (self.win_h * scale).ceil().max(1.0) as i32;
        let dpi = (96.0 * scale) as f32;

        if let Some(ref img) = self.state.captured_image {
            let key = img_cache_key(img);
            if self.cached_bgra.as_ref().map(|(k, _)| *k) != Some(key) {
                self.cached_bgra = Some((key, rgba_to_premul_bgra(&img.data)));
            }
        } else {
            self.cached_bgra = None;
        }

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
        let hovering_toolbar = self.hovering_toolbar;
        let cached_bgra_ref = self.cached_bgra.as_ref().map(|(_, buf)| buf.as_slice());
        let select_mode = state.interaction_mode == RegionInteractionMode::SelectText;
        let has_selected_text = select_mode && self.selected_text().is_some();
        let sel_anchor = self.sel_anchor;
        let sel_focus = self.sel_focus;
        let mut new_hits = Vec::new();
        let mut new_selectable: Vec<SelectableBlock> = Vec::new();

        let _ = d2d.update_layered_d2d_dpi(self.hwnd, win_x, win_y, win_w, win_h, dpi, 255, |target| unsafe {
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
                if let (Some(ref img), Some(bgra)) = (&state.captured_image, cached_bgra_ref) {
                    let props = D2D1_BITMAP_PROPERTIES {
                        pixelFormat: D2D1_PIXEL_FORMAT {
                            format: DXGI_FORMAT_B8G8R8A8_UNORM,
                            alphaMode: D2D1_ALPHA_MODE_PREMULTIPLIED,
                        },
                        dpiX: dpi,
                        dpiY: dpi,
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
                let sel_brush = target.CreateSolidColorBrush(
                    &if dark {
                        d2d_color(0.24, 0.56, 0.98, 0.42)
                    } else {
                        d2d_color(0.15, 0.45, 0.96, 0.28)
                    },
                    None,
                )?;
                let sel_range_for = |block_idx: usize, utf16_len: u32| -> Option<(u32, u32)> {
                    if !select_mode {
                        return None;
                    }
                    let a = sel_anchor?;
                    let f = sel_focus?;
                    if a == f {
                        return None;
                    }
                    let (start, end) = if a <= f { (a, f) } else { (f, a) };
                    if block_idx < start.block_idx || block_idx > end.block_idx {
                        return None;
                    }
                    let s = if block_idx == start.block_idx {
                        start.utf16_pos.min(utf16_len)
                    } else {
                        0
                    };
                    let e = if block_idx == end.block_idx {
                        end.utf16_pos.min(utf16_len)
                    } else {
                        utf16_len
                    };
                    (e > s).then_some((s, e))
                };

                for sb in &visible_blocks {
                    let block = &sb.block;
                    let bx = canvas_x + sb.frame.min_x();
                    let by = canvas_y + sb.frame.min_y();
                    let bw = sb.frame.width;
                    let bh = sb.frame.height;

                    new_hits.push(HitBox {
                        rect: Rect::new(bx, by, bw, bh),
                        angle_deg: sb.angle_deg,
                        target: HitTarget::Block(Box::new(block.clone())),
                    });

                    let is_hovered = !select_mode
                        && state.hovered_block_id.as_deref() == Some(block.id.as_str());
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
                    let block_idx = new_selectable.len();

                    if RegionMathParser::contains_fraction(&block.translation)
                        || block.translation.contains('$')
                    {
                        let plain_math = LayoutTextBlock::plain_copy_text(&block.translation);
                        let utf16_len = plain_math.encode_utf16().count() as u32;
                        let sel_range = sel_range_for(block_idx, utf16_len);
                        if let Some(layout) = build_fitted_text_layout(
                            &d2d,
                            font_family,
                            &plain_math,
                            &[],
                            text_rect,
                            sb.font_size as f32,
                            sb.line_spacing as f32,
                            block.weight,
                            block.align,
                            sb.center_vertically || sb.angle_deg.abs() > 4.0,
                            sb.angle_deg.abs() > 4.0,
                        ) {
                            if let Some((s, e)) = sel_range {
                                draw_selection_rects(target, &layout, text_rect, s, e, &sel_brush);
                            }
                            new_selectable.push(SelectableBlock {
                                plain_text: plain_math,
                                utf16_len,
                                text_rect,
                                angle_deg: sb.angle_deg,
                                layout,
                            });
                        }
                        draw_rich_math_block(
                            target,
                            &d2d,
                            font_family,
                            &block.translation,
                            text_rect,
                            sb.font_size as f32,
                            sb.line_spacing as f32,
                            block.weight,
                            block.align,
                            sb.center_vertically || sb.angle_deg.abs() > 4.0,
                            &ink_brush,
                        )?;
                    } else {
                        let (plain_text, bold_spans) = parse_bold_spans(&block.translation);
                        let utf16_len = plain_text.encode_utf16().count() as u32;
                        let sel_range = sel_range_for(block_idx, utf16_len);
                        if let Some(layout) = draw_block_text(
                            target,
                            &d2d,
                            font_family,
                            &plain_text,
                            &bold_spans,
                            text_rect,
                            sb.font_size as f32,
                            sb.line_spacing as f32,
                            block.weight,
                            block.align,
                            sb.center_vertically,
                            sb.angle_deg.abs() > 4.0,
                            sel_range,
                            &sel_brush,
                            &ink_brush,
                        ) {
                            new_selectable.push(SelectableBlock {
                                plain_text,
                                utf16_len,
                                text_rect,
                                angle_deg: sb.angle_deg,
                                layout,
                            });
                        }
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

            // 2. Floating Toolbar (subtle shadow + full-bar drag + streamlined buttons + hover hint)
            let tb_rect = D2D_RECT_F {
                left: toolbar_x as f32,
                top: toolbar_y as f32,
                right: (toolbar_x + toolbar_w) as f32,
                bottom: (toolbar_y + TOOLBAR_HEIGHT) as f32,
            };
            target.FillRoundedRectangle(
                &D2D1_ROUNDED_RECT {
                    rect: D2D_RECT_F {
                        left: tb_rect.left - 1.0,
                        top: tb_rect.top + 1.5,
                        right: tb_rect.right + 1.0,
                        bottom: tb_rect.bottom + 3.0,
                    },
                    radiusX: 11.0,
                    radiusY: 11.0,
                },
                &shadow_brush,
            );
            let tb_bg = target.CreateSolidColorBrush(
                &if dark {
                    d2d_color(0.16, 0.17, 0.19, 0.96)
                } else {
                    d2d_color(0.985, 0.985, 0.992, 0.96)
                },
                None,
            )?;
            let tb_border = target.CreateSolidColorBrush(
                &if dark {
                    d2d_color(1.0, 1.0, 1.0, 0.14)
                } else {
                    d2d_color(0.0, 0.0, 0.0, 0.13)
                },
                None,
            )?;
            target.FillRoundedRectangle(
                &D2D1_ROUNDED_RECT {
                    rect: tb_rect,
                    radiusX: 11.0,
                    radiusY: 11.0,
                },
                &tb_bg,
            );
            target.DrawRoundedRectangle(
                &D2D1_ROUNDED_RECT {
                    rect: tb_rect,
                    radiusX: 11.0,
                    radiusY: 11.0,
                },
                &tb_border,
                0.75,
                None,
            );

            let fg_col = if dark {
                d2d_color(0.92, 0.92, 0.95, 0.94)
            } else {
                d2d_color(0.12, 0.12, 0.14, 0.92)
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

            // Full-toolbar drag hitbox pushed FIRST so any non-button area drags the overlay.
            new_hits.push(HitBox {
                rect: Rect::new(toolbar_x, toolbar_y, toolbar_w, TOOLBAR_HEIGHT),
                angle_deg: 0.0,
                target: HitTarget::ToolbarDrag,
            });

            // Action buttons from right to left (rendered before left hint so hint never overlaps).
            let mut rx = toolbar_x + toolbar_w - 6.0;
            let btn_h = 26.0_f64;
            let btn_y = toolbar_y + (TOOLBAR_HEIGHT - btn_h) * 0.5;
            let min_left_status_w = 88.0_f64;
            let en = state.english_ui;
            let buttons: Vec<(ToolbarBtnId, &str, bool, f64)> = {
                let mut v = vec![
                    (ToolbarBtnId::Close, "✕", false, 28.0),
                    (
                        ToolbarBtnId::CopyAll,
                        if state.copied_all {
                            if en { "Copied" } else { "已复制" }
                        } else if has_selected_text {
                            if en { "Copy Sel" } else { "复制选中" }
                        } else if en {
                            "Copy"
                        } else {
                            "复制"
                        },
                        state.copied_all || has_selected_text,
                        if has_selected_text { 58.0 } else { 46.0 },
                    ),
                ];
                if state.phase == RegionPhase::Ready && !state.document.blocks.is_empty() {
                    let label = match state.favorite {
                        Some(true) => "★",
                        Some(false) => "☆",
                        None => "!",
                    };
                    v.push((ToolbarBtnId::ToggleFavorite, label, state.favorite == Some(true), 28.0));
                }
                if state.online_configured {
                    v.push((
                        ToolbarBtnId::RetryText,
                        if en { "Retry" } else { "重译" },
                        false,
                        42.0,
                    ));
                } else {
                    v.push((
                        ToolbarBtnId::OpenSettings,
                        if en { "API Key" } else { "配 API" },
                        true,
                        52.0,
                    ));
                }
                v.push((
                    ToolbarBtnId::Reselect,
                    if en { "Reselect" } else { "重选" },
                    false,
                    if en { 54.0 } else { 42.0 },
                ));
                v.push((
                    ToolbarBtnId::SelectMode,
                    if en { "Select" } else { "划词" },
                    select_mode,
                    42.0,
                ));
                v.push((
                    ToolbarBtnId::Compare,
                    if en { "Orig" } else { "原图" },
                    state.show_original,
                    42.0,
                ));
                v.push((ToolbarBtnId::Pin, "📌", state.is_pinned, 28.0));
                if state.is_detached {
                    v.push((
                        ToolbarBtnId::SnapBack,
                        if en { "Snap" } else { "归位" },
                        false,
                        42.0,
                    ));
                }
                v
            };

            for (id, label, active, w) in buttons {
                rx -= w;
                if rx < toolbar_x + min_left_status_w {
                    rx += w;
                    break;
                }
                let rect = Rect::new(rx, btn_y, w, btn_h);
                new_hits.push(HitBox {
                    rect,
                    angle_deg: 0.0,
                    target: HitTarget::Button(id),
                });
                let dr = D2D1_ROUNDED_RECT {
                    rect: D2D_RECT_F {
                        left: rect.min_x() as f32,
                        top: rect.min_y() as f32,
                        right: rect.max_x() as f32,
                        bottom: rect.max_y() as f32,
                    },
                    radiusX: 7.0,
                    radiusY: 7.0,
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
                    rect.min_y() as f32 + 5.0,
                    rect.width as f32,
                    rect.height as f32 - 5.0,
                    11.5,
                    active,
                    false,
                    TextAlign::Center,
                    text_brush,
                );
                rx -= 4.0;
            }

            // Dynamic left status / hover hint occupying remaining width without colliding with buttons.
            let hint_w = (rx - toolbar_x - 14.0).max(52.0) as f32;
            let (status_txt, status_brush) = if let Some(btn) = hovered_btn {
                let txt = match btn {
                    ToolbarBtnId::Pin => {
                        if state.is_pinned {
                            if en { "Unpin overlay" } else { "取消固定" }
                        } else if en {
                            "Pin overlay open"
                        } else {
                            "固定浮窗（点外部不关闭）"
                        }
                    }
                    ToolbarBtnId::Compare => {
                        if state.show_original {
                            if en { "Show translation (Space)" } else { "返回译文 (Space)" }
                        } else if en {
                            "Compare original (Space)"
                        } else {
                            "对照原图 (Space)"
                        }
                    }
                    ToolbarBtnId::SelectMode => {
                        if select_mode {
                            if en { "Select mode (click for blocks)" } else { "划选模式（点击切整块）" }
                        } else if en {
                            "Webpage drag-select mode"
                        } else {
                            "切换为网页式划选"
                        }
                    }
                    ToolbarBtnId::Reselect => if en { "Reselect region" } else { "重新框选区域" },
                    ToolbarBtnId::RetryText => if en { "Retry online translation" } else { "重新在线翻译" },
                    ToolbarBtnId::OpenSettings => {
                        if en { "Configure API Key" } else { "打开设置配置 API Key" }
                    }
                    ToolbarBtnId::CopyAll => {
                        if has_selected_text {
                            if en { "Copy selection (Ctrl+C)" } else { "复制选中 (Ctrl+C)" }
                        } else if en {
                            "Copy all text"
                        } else {
                            "复制全部译文"
                        }
                    }
                    ToolbarBtnId::ToggleFavorite => match state.favorite {
                        Some(true) => if en { "Remove bookmark" } else { "取消收藏" },
                        Some(false) => if en { "Save to Favorites" } else { "收藏译文到收藏夹" },
                        None => if en { "Retry saving bookmark" } else { "重试收藏" },
                    },
                    ToolbarBtnId::SnapBack => if en { "Snap to origin" } else { "回到原选区位置" },
                    ToolbarBtnId::Close => if en { "Close (Esc)" } else { "关闭 (Esc)" },
                    ToolbarBtnId::LoadDemo => if en { "Open layout demo" } else { "查看模拟排版演示" },
                };
                (txt.to_string(), &acc_brush)
            } else if hovering_toolbar {
                (
                    if en {
                        "⋮⋮ Drag to move"
                    } else {
                        "⋮⋮ 拖动移动浮窗"
                    }
                    .to_string(),
                    &fg_brush,
                )
            } else {
                (format!("⋮⋮ {}", state.status_badge()), &muted_brush)
            };
            draw_text(
                &status_txt,
                toolbar_x as f32 + 10.0,
                toolbar_y as f32 + 10.0,
                hint_w,
                20.0,
                11.0,
                hovered_btn.is_some(),
                false,
                TextAlign::Leading,
                status_brush,
            );

            Ok(())
        });

        self.hits = new_hits;
        self.selectable_blocks = new_selectable;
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
    let show_api_cta = !is_err
        && !state.online_configured
        && state.active_route == ActiveRegionRoute::OfflineDictionary;
    let box_h = text_h + if is_err || show_api_cta { 42.0 } else { 14.0 };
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

    if is_err || show_api_cta {
        let btn_w = if is_err { 78.0_f64 } else { 96.0_f64 };
        let btn_h = 22.0_f64;
        let cta_rect = Rect::new(
            (bx + (box_w - btn_w as f32) * 0.5) as f64,
            (by + text_h + 14.0) as f64,
            btn_w,
            btn_h,
        );
        hits.push(HitBox {
            rect: cta_rect,
            angle_deg: 0.0,
            target: HitTarget::Button(if is_err {
                ToolbarBtnId::LoadDemo
            } else {
                ToolbarBtnId::OpenSettings
            }),
        });
        let btn_bg = target.CreateSolidColorBrush(&d2d_color(0.15, 0.45, 0.96, 0.92), None)?;
        target.FillRoundedRectangle(
            &D2D1_ROUNDED_RECT {
                rect: D2D_RECT_F {
                    left: cta_rect.min_x() as f32,
                    top: cta_rect.min_y() as f32,
                    right: cta_rect.max_x() as f32,
                    bottom: cta_rect.max_y() as f32,
                },
                radiusX: 6.0,
                radiusY: 6.0,
            },
            &btn_bg,
        );
        let lbl = if is_err {
            if state.english_ui { "Demo" } else { "模拟演示" }
        } else if state.english_ui {
            "Configure API"
        } else {
            "去配置 API"
        };
        let w_lbl: Vec<u16> = OsStr::new(lbl).encode_wide().collect();
        target.DrawText(
            &w_lbl,
            &fmt,
            &D2D_RECT_F {
                left: cta_rect.min_x() as f32 + 10.0,
                top: cta_rect.min_y() as f32 + 3.0,
                right: cta_rect.max_x() as f32 - 4.0,
                bottom: cta_rect.max_y() as f32,
            },
            &fg,
            D2D1_DRAW_TEXT_OPTIONS_CLIP,
            d2d_measuring_mode(),
        );
    }

    Ok(())
}

#[allow(clippy::too_many_arguments)]
unsafe fn build_fitted_text_layout(
    d2d: &D2DResources,
    font_family: &str,
    text: &str,
    bold_spans: &[(u32, u32)],
    rect: Rect,
    base_size: f32,
    line_spacing: f32,
    weight: FontWeight,
    align: TextAlign,
    center_vertically: bool,
    is_rotated: bool,
) -> Option<IDWriteTextLayout> {
    if text.is_empty() {
        return None;
    }
    let dw_weight = dwrite_weight(weight);
    let bold_override = match weight {
        FontWeight::Bold => DWRITE_FONT_WEIGHT_BOLD,
        _ => DWRITE_FONT_WEIGHT_SEMI_BOLD,
    };
    let dw_align = dwrite_align(align);
    let max_w = rect.width.max(4.0) as f32;
    let max_h = rect.height.max(4.0) as f32;
    let min_scale = if is_rotated { 0.68_f32 } else { 0.72_f32 };
    let wide: Vec<u16> = OsStr::new(text).encode_wide().collect();
    let utf16_len = wide.len() as u32;

    let mut factor = 1.0_f32;
    let chosen_layout = loop {
        let size = (base_size * factor).max(6.5);
        let fmt = d2d.create_text_format(font_family, size, dw_weight).ok()?;
        let _ = fmt.SetTextAlignment(dw_align);
        let _ = fmt.SetParagraphAlignment(if center_vertically || is_rotated {
            DWRITE_PARAGRAPH_ALIGNMENT_CENTER
        } else {
            DWRITE_PARAGRAPH_ALIGNMENT_NEAR
        });
        let _ = fmt.SetWordWrapping(if is_rotated {
            DWRITE_WORD_WRAPPING_NO_WRAP
        } else {
            DWRITE_WORD_WRAPPING_WRAP
        });
        if !is_rotated && line_spacing > 0.0 && text.contains('\n') {
            let ls = size * 1.18 + line_spacing;
            let _ = fmt.SetLineSpacing(DWRITE_LINE_SPACING_METHOD_UNIFORM, ls, ls * 0.80);
        }
        let layout = d2d
            .dwrite_factory
            .CreateTextLayout(&wide, &fmt, max_w, max_h)
            .ok()?;
        for &(start, len) in bold_spans {
            if start < utf16_len && len > 0 {
                let _ = layout.SetFontWeight(
                    bold_override,
                    DWRITE_TEXT_RANGE {
                        startPosition: start,
                        length: len.min(utf16_len - start),
                    },
                );
            }
        }
        let mut metrics = DWRITE_TEXT_METRICS::default();
        let fits = if layout.GetMetrics(&mut metrics).is_ok() {
            if is_rotated {
                metrics.width <= max_w + 1.5
            } else {
                metrics.height <= max_h + 1.5 && metrics.width <= max_w + 1.5
            }
        } else {
            true
        };
        if fits || factor <= min_scale || size <= 6.5 {
            break layout;
        }
        factor = (factor - 0.06).max(min_scale);
    };
    Some(chosen_layout)
}

unsafe fn draw_selection_rects(
    target: &ID2D1DCRenderTarget,
    layout: &IDWriteTextLayout,
    rect: Rect,
    sel_start: u32,
    sel_end: u32,
    sel_brush: &ID2D1SolidColorBrush,
) {
    if sel_end <= sel_start {
        return;
    }
    let ox = rect.min_x() as f32;
    let oy = rect.min_y() as f32;
    let len = sel_end - sel_start;
    let mut actual_count: u32 = 0;
    let _ = layout.HitTestTextRange(sel_start, len, ox, oy, None, &mut actual_count);
    if actual_count == 0 {
        return;
    }
    let mut metrics = vec![DWRITE_HIT_TEST_METRICS::default(); actual_count as usize];
    if layout
        .HitTestTextRange(sel_start, len, ox, oy, Some(&mut metrics), &mut actual_count)
        .is_ok()
    {
        for m in metrics.into_iter().take(actual_count as usize) {
            if m.width <= 0.0 || m.height <= 0.0 {
                continue;
            }
            target.FillRoundedRectangle(
                &D2D1_ROUNDED_RECT {
                    rect: D2D_RECT_F {
                        left: m.left,
                        top: m.top,
                        right: m.left + m.width,
                        bottom: m.top + m.height,
                    },
                    radiusX: 2.0,
                    radiusY: 2.0,
                },
                sel_brush,
            );
        }
    }
}

#[allow(clippy::too_many_arguments)]
unsafe fn draw_block_text(
    target: &ID2D1DCRenderTarget,
    d2d: &D2DResources,
    font_family: &str,
    text: &str,
    bold_spans: &[(u32, u32)],
    rect: Rect,
    base_size: f32,
    line_spacing: f32,
    weight: FontWeight,
    align: TextAlign,
    center_vertically: bool,
    is_rotated: bool,
    sel_range: Option<(u32, u32)>,
    sel_brush: &ID2D1SolidColorBrush,
    brush: &ID2D1SolidColorBrush,
) -> Option<IDWriteTextLayout> {
    let layout = build_fitted_text_layout(
        d2d,
        font_family,
        text,
        bold_spans,
        rect,
        base_size,
        line_spacing,
        weight,
        align,
        center_vertically,
        is_rotated,
    )?;
    if let Some((s, e)) = sel_range {
        draw_selection_rects(target, &layout, rect, s, e, sel_brush);
    }
    target.DrawTextLayout(
        D2D_POINT_2F {
            x: rect.min_x() as f32,
            y: rect.min_y() as f32,
        },
        &layout,
        brush,
        D2D1_DRAW_TEXT_OPTIONS_CLIP,
    );
    Some(layout)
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
    base_weight: FontWeight,
    align: TextAlign,
    center_vertically: bool,
    brush: &ID2D1SolidColorBrush,
) -> Result<(), windows::core::Error> {
    let tokens = tokenize_math_flow(raw);
    if tokens.is_empty() {
        return Ok(());
    }

    enum FlowItem {
        Token(MathFlowToken),
        NewLine,
    }
    let mut flow_items: Vec<FlowItem> = Vec::with_capacity(tokens.len());
    for tok in tokens {
        if let MathFlowToken::Text { ref text, bold } = tok {
            if text.contains('\n') {
                for (i, part) in text.split('\n').enumerate() {
                    if i > 0 {
                        flow_items.push(FlowItem::NewLine);
                    }
                    if !part.is_empty() {
                        flow_items.push(FlowItem::Token(MathFlowToken::Text {
                            text: part.to_string(),
                            bold,
                        }));
                    }
                }
                continue;
            }
        }
        flow_items.push(FlowItem::Token(tok));
    }

    struct MeasuredToken<'a> {
        token: &'a MathFlowToken,
        width: f32,
        height: f32,
        frac_num_w: f32,
        frac_den_w: f32,
        frac_h: f32,
    }

    let mut fmt_cache: HashMap<(u32, u32), IDWriteTextFormat> = HashMap::new();
    let get_fmt = |cache: &mut HashMap<(u32, u32), IDWriteTextFormat>,
                   size: f32,
                   weight: FontWeight|
     -> Option<IDWriteTextFormat> {
        let clamped = size.max(6.5);
        let key = (weight as u32, (clamped * 10.0).round() as u32);
        if let Some(f) = cache.get(&key) {
            return Some(f.clone());
        }
        let f = d2d.create_text_format(font_family, clamped, dwrite_weight(weight)).ok()?;
        cache.insert(key, f.clone());
        Some(f)
    };

    let measure_str = |cache: &mut HashMap<(u32, u32), IDWriteTextFormat>,
                       text: &str,
                       size: f32,
                       weight: FontWeight,
                       italic: bool|
     -> (f32, f32) {
        let Some(fmt) = get_fmt(cache, size, weight) else {
            return (text.chars().count() as f32 * size * 0.6, size * 1.2);
        };
        let wide: Vec<u16> = OsStr::new(text).encode_wide().collect();
        let Ok(layout) = d2d.dwrite_factory.CreateTextLayout(&wide, &fmt, 2000.0, 200.0) else {
            return (text.chars().count() as f32 * size * 0.6, size * 1.2);
        };
        if italic {
            let _ = layout.SetFontStyle(
                DWRITE_FONT_STYLE_ITALIC,
                DWRITE_TEXT_RANGE {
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

    let bold_override = match base_weight {
        FontWeight::Bold => FontWeight::Bold,
        _ => FontWeight::Semibold,
    };

    let max_w = frame.width.max(4.0) as f32;
    let max_h = frame.height.max(4.0) as f32;
    let gap_y = line_spacing.max(1.0);

    type MathRow<'a> = (Vec<MeasuredToken<'a>>, f32, f32);

    let layout_at = |cache: &mut HashMap<(u32, u32), IDWriteTextFormat>,
                     size: f32|
     -> (Vec<MathRow<'_>>, f32, f32) {
        let mut rows: Vec<MathRow<'_>> = Vec::new();
        let mut cur_items: Vec<MeasuredToken<'_>> = Vec::new();
        let mut cur_w = 0.0_f32;
        let mut cur_h = 0.0_f32;

        for fi in &flow_items {
            match fi {
                FlowItem::NewLine => {
                    rows.push((cur_items, cur_w, cur_h.max(size * 1.15)));
                    cur_items = Vec::new();
                    cur_w = 0.0;
                    cur_h = 0.0;
                }
                FlowItem::Token(tok) => {
                    let mt = match tok {
                        MathFlowToken::Text { ref text, bold } => {
                            let w_enum = if *bold { bold_override } else { base_weight };
                            let (w, h) = measure_str(cache, text, size, w_enum, false);
                            MeasuredToken {
                                token: tok,
                                width: w,
                                height: h,
                                frac_num_w: 0.0,
                                frac_den_w: 0.0,
                                frac_h: 0.0,
                            }
                        }
                        MathFlowToken::MathRun {
                            ref text,
                            italic,
                            size_scale,
                            ..
                        } => {
                            let (w, h) = measure_str(
                                cache,
                                text,
                                (size * size_scale).max(6.5),
                                base_weight,
                                *italic,
                            );
                            MeasuredToken {
                                token: tok,
                                width: w,
                                height: h,
                                frac_num_w: 0.0,
                                frac_den_w: 0.0,
                                frac_h: 0.0,
                            }
                        }
                        MathFlowToken::Fraction { ref num, ref den } => {
                            let fs = (size * 0.78).max(6.5);
                            let (nw, nh) = measure_str(cache, num, fs, base_weight, true);
                            let (dw, dh) = measure_str(cache, den, fs, base_weight, true);
                            let w = nw.max(dw) + 6.0;
                            let h = nh + dh + 3.0;
                            MeasuredToken {
                                token: tok,
                                width: w,
                                height: h,
                                frac_num_w: nw,
                                frac_den_w: dw,
                                frac_h: nh,
                            }
                        }
                    };
                    if !cur_items.is_empty() && cur_w + mt.width > max_w {
                        rows.push((cur_items, cur_w, cur_h));
                        cur_items = Vec::new();
                        cur_w = 0.0;
                        cur_h = 0.0;
                    }
                    cur_w += mt.width;
                    cur_h = cur_h.max(mt.height);
                    cur_items.push(mt);
                }
            }
        }
        if !cur_items.is_empty() {
            rows.push((cur_items, cur_w, cur_h));
        }
        let total_h: f32 =
            rows.iter().map(|r| r.2).sum::<f32>() + (rows.len().saturating_sub(1) as f32) * gap_y;
        (rows, total_h, size)
    };

    // Shrink-to-fit down to 0.70 (floor 6.5 pt).
    let mut factor = 1.0_f32;
    let (rows, total_h, fit_size) = loop {
        let size = (base_size * factor).max(6.5);
        let (rows, total_h, s) = layout_at(&mut fmt_cache, size);
        if total_h <= max_h + 1.5 || factor <= 0.70 || size <= 6.5 {
            break (rows, total_h, s);
        }
        factor = (factor - 0.06).max(0.70);
    };

    let mut y = if center_vertically && max_h > total_h {
        frame.min_y() as f32 + (max_h - total_h) * 0.5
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
            match item.token {
                MathFlowToken::Text { text, bold } => {
                    let w_enum = if *bold { bold_override } else { base_weight };
                    if let Some(fmt) = get_fmt(&mut fmt_cache, fit_size, w_enum) {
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
                    let fs = (fit_size * size_scale).max(6.5);
                    if let Some(fmt) = get_fmt(&mut fmt_cache, fs, base_weight) {
                        let wide: Vec<u16> = OsStr::new(text).encode_wide().collect();
                        if let Ok(layout) = d2d.dwrite_factory.CreateTextLayout(
                            &wide,
                            &fmt,
                            item.width + 6.0,
                            item.height + 4.0,
                        ) {
                            if *italic {
                                let _ = layout.SetFontStyle(
                                    DWRITE_FONT_STYLE_ITALIC,
                                    DWRITE_TEXT_RANGE {
                                        startPosition: 0,
                                        length: wide.len() as u32,
                                    },
                                );
                            }
                            let shifted_y = item_y + baseline_shift * fit_size;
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
                    let fs = (fit_size * 0.78).max(6.5);
                    if let Some(fmt) = get_fmt(&mut fmt_cache, fs, base_weight) {
                        let num_w_wide: Vec<u16> = OsStr::new(num).encode_wide().collect();
                        let den_w_wide: Vec<u16> = OsStr::new(den).encode_wide().collect();
                        let nx = x + (item.width - item.frac_num_w) * 0.5;
                        let dx = x + (item.width - item.frac_den_w) * 0.5;
                        if let Ok(nl) = d2d.dwrite_factory.CreateTextLayout(&num_w_wide, &fmt, item.width + 4.0, item.frac_h + 2.0) {
                            let _ = nl.SetFontStyle(
                                DWRITE_FONT_STYLE_ITALIC,
                                DWRITE_TEXT_RANGE {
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
                                DWRITE_FONT_STYLE_ITALIC,
                                DWRITE_TEXT_RANGE {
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
            let ctrl_down = (GetKeyState(VK_CONTROL.0 as i32) as u16 & 0x8000) != 0;
            if ctrl_down && wparam.0 == b'C' as usize {
                let sel = _keep.borrow().selected_text();
                let action = match sel {
                    Some(text) => RegionOverlayAction::CopyText(text),
                    None => RegionOverlayAction::CopyAll,
                };
                if let Some(cb) = _keep.borrow_mut().on_action.as_mut() {
                    cb(action);
                }
            } else if ctrl_down && wparam.0 == b'A' as usize {
                let mut st = _keep.borrow_mut();
                if st.state.interaction_mode == RegionInteractionMode::SelectText
                    && !st.selectable_blocks.is_empty()
                {
                    let last_idx = st.selectable_blocks.len() - 1;
                    let last_len = st.selectable_blocks[last_idx].utf16_len;
                    st.sel_anchor = Some(TextCaret {
                        block_idx: 0,
                        utf16_pos: 0,
                    });
                    st.sel_focus = Some(TextCaret {
                        block_idx: last_idx,
                        utf16_pos: last_len,
                    });
                    st.render();
                }
            } else if wparam.0 == VK_ESCAPE.0 as usize {
                let cleared = {
                    let mut st = _keep.borrow_mut();
                    let has_sel = st.state.interaction_mode == RegionInteractionMode::SelectText
                        && st.sel_anchor.is_some()
                        && st.sel_anchor != st.sel_focus;
                    if has_sel {
                        st.clear_selection();
                        st.render();
                        true
                    } else {
                        false
                    }
                };
                if !cleared {
                    if let Some(cb) = _keep.borrow_mut().on_action.as_mut() {
                        cb(RegionOverlayAction::Close);
                    }
                }
            } else if wparam.0 == VK_SPACE.0 as usize {
                if let Some(cb) = _keep.borrow_mut().on_action.as_mut() {
                    cb(RegionOverlayAction::ToggleOriginal);
                }
            }
            LRESULT(0)
        }
        WM_MOUSEMOVE => {
            let mut st = _keep.borrow_mut();
            if st.dragging {
                let mut cur = POINT::default();
                let _ = GetCursorPos(&mut cur);
                let dx = (cur.x - st.drag_start_screen.x) as f64;
                let dy = (cur.y - st.drag_start_screen.y) as f64;
                st.win_x = st.drag_win_origin.0 + dx;
                st.win_y = st.drag_win_origin.1 + dy;
                let dist = ((st.win_x - st.origin_x).powi(2) + (st.win_y - st.origin_y).powi(2)).sqrt();
                let mut state_changed = false;
                if dist > 6.0 && (!st.state.is_detached || !st.state.is_pinned) {
                    st.state.is_detached = true;
                    st.state.is_pinned = true;
                    state_changed = true;
                }
                if state_changed {
                    st.render();
                } else {
                    let _ = SetWindowPos(
                        hwnd,
                        HWND_TOPMOST,
                        st.win_x.round() as i32,
                        st.win_y.round() as i32,
                        0,
                        0,
                        SWP_NOSIZE | SWP_NOACTIVATE,
                    );
                }
                return LRESULT(0);
            }

            let scale = st.scale.max(1.0);
            let lx = (lparam.0 as i32 & 0xFFFF) as i16 as f64 / scale;
            let ly = ((lparam.0 as i32 >> 16) & 0xFFFF) as i16 as f64 / scale;
            let pt = Point::new(lx, ly);

            if st.selecting_text {
                if let Ok(cur) = LoadCursorW(None, IDC_IBEAM) {
                    SetCursor(cur);
                }
                let focus = st.hit_test_caret(pt, true);
                if focus.is_some() && st.sel_focus != focus {
                    st.sel_focus = focus;
                    st.render();
                }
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

            let select_mode = st.state.interaction_mode == RegionInteractionMode::SelectText;
            let mut hit_btn = None;
            let mut hit_block = None;
            let mut on_drag = false;
            for hb in st.hits.iter().rev() {
                if hb.contains_point(pt) {
                    match &hb.target {
                        HitTarget::ToolbarDrag => on_drag = true,
                        HitTarget::Button(id) => hit_btn = Some(*id),
                        HitTarget::Block(b) => hit_block = Some(b.id.clone()),
                    }
                    break;
                }
            }
            let over_text = select_mode
                && hit_btn.is_none()
                && !on_drag
                && st
                    .selectable_blocks
                    .iter()
                    .any(|sb| sb.contains_padded(pt, 4.0));
            let cur_id = if on_drag {
                IDC_SIZEALL
            } else if hit_btn.is_some() {
                IDC_HAND
            } else if select_mode {
                if over_text {
                    IDC_IBEAM
                } else {
                    IDC_ARROW
                }
            } else if hit_block.is_some() {
                IDC_HAND
            } else {
                IDC_ARROW
            };
            if let Ok(cur) = LoadCursorW(None, cur_id) {
                SetCursor(cur);
            }
            let visual_hover_block = if select_mode { None } else { hit_block };
            let hovering_tb = on_drag && hit_btn.is_none();
            if st.hovered_btn != hit_btn
                || st.hovering_toolbar != hovering_tb
                || st.state.hovered_block_id != visual_hover_block
            {
                st.hovered_btn = hit_btn;
                st.hovering_toolbar = hovering_tb;
                st.state.hovered_block_id = visual_hover_block;
                st.render();
            }
            LRESULT(0)
        }
        WM_MOUSELEAVE => {
            let mut st = _keep.borrow_mut();
            st.tracking_mouse = false;
            if st.hovered_btn.is_some()
                || st.hovering_toolbar
                || st.state.hovered_block_id.is_some()
            {
                st.hovered_btn = None;
                st.hovering_toolbar = false;
                st.state.hovered_block_id = None;
                st.render();
            }
            LRESULT(0)
        }
        WM_LBUTTONDOWN => {
            let _ = SetForegroundWindow(hwnd);
            let _ = SetFocus(hwnd);
            let (pt, hit, select_mode, selected_text) = {
                let st = _keep.borrow();
                let scale = st.scale.max(1.0);
                let lx = (lparam.0 as i32 & 0xFFFF) as i16 as f64 / scale;
                let ly = ((lparam.0 as i32 >> 16) & 0xFFFF) as i16 as f64 / scale;
                let pt = Point::new(lx, ly);
                let hit = st
                    .hits
                    .iter()
                    .rev()
                    .find(|hb| hb.contains_point(pt))
                    .map(|hb| hb.target.clone());
                let select_mode = st.state.interaction_mode == RegionInteractionMode::SelectText;
                let selected_text = if select_mode { st.selected_text() } else { None };
                (pt, hit, select_mode, selected_text)
            };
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
                        ToolbarBtnId::SelectMode => RegionOverlayAction::ToggleInteractionMode,
                        ToolbarBtnId::Pin => RegionOverlayAction::TogglePin,
                        ToolbarBtnId::SnapBack => RegionOverlayAction::SnapBack,
                        ToolbarBtnId::Reselect => RegionOverlayAction::Reselect,
                        ToolbarBtnId::RetryText => RegionOverlayAction::RetryTextLlm,
                        ToolbarBtnId::OpenSettings => RegionOverlayAction::OpenSettings,
                        ToolbarBtnId::ToggleFavorite => RegionOverlayAction::ToggleFavorite,
                        ToolbarBtnId::CopyAll => {
                            if let Some(sel) = selected_text {
                                RegionOverlayAction::CopyText(sel)
                            } else {
                                RegionOverlayAction::CopyAll
                            }
                        }
                        ToolbarBtnId::LoadDemo => RegionOverlayAction::LoadMockDemo,
                    };
                    if let Some(cb) = _keep.borrow_mut().on_action.as_mut() {
                        cb(action);
                    }
                }
                _ if select_mode => {
                    let mut st = _keep.borrow_mut();
                    let now = std::time::Instant::now();
                    let dbl_ms = GetDoubleClickTime().max(200) as u128;
                    let is_repeat = st
                        .last_click_at
                        .is_some_and(|t| t.elapsed().as_millis() <= dbl_ms)
                        && (pt.x - st.last_click_pt.x).hypot(pt.y - st.last_click_pt.y) <= 4.0;
                    st.click_count = if is_repeat {
                        (st.click_count % 3) + 1
                    } else {
                        1
                    };
                    st.last_click_at = Some(now);
                    st.last_click_pt = pt;

                    if let Some(caret) = st.hit_test_caret(pt, false) {
                        let click_count = st.click_count;
                        if click_count == 1 {
                            st.sel_anchor = Some(caret);
                            st.sel_focus = Some(caret);
                            st.selecting_text = true;
                            SetCapture(hwnd);
                        } else if click_count == 2 {
                            let (w0, w1) = select_word_bounds_utf16(
                                &st.selectable_blocks[caret.block_idx].plain_text,
                                caret.utf16_pos,
                            );
                            st.sel_anchor = Some(TextCaret {
                                block_idx: caret.block_idx,
                                utf16_pos: w0,
                            });
                            st.sel_focus = Some(TextCaret {
                                block_idx: caret.block_idx,
                                utf16_pos: w1,
                            });
                            st.selecting_text = false;
                        } else {
                            let full_len = st.selectable_blocks[caret.block_idx].utf16_len;
                            st.sel_anchor = Some(TextCaret {
                                block_idx: caret.block_idx,
                                utf16_pos: 0,
                            });
                            st.sel_focus = Some(TextCaret {
                                block_idx: caret.block_idx,
                                utf16_pos: full_len,
                            });
                            st.selecting_text = false;
                        }
                        st.render();
                    } else if st.sel_anchor.is_some() || st.sel_focus.is_some() {
                        st.clear_selection();
                        st.render();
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
            let mut st = _keep.borrow_mut();
            if st.dragging {
                st.dragging = false;
                let _ = ReleaseCapture();
            }
            if st.selecting_text {
                st.selecting_text = false;
                let _ = ReleaseCapture();
                st.render();
            }
            LRESULT(0)
        }
        WM_RBUTTONUP => {
            let (
                en,
                select_mode,
                surface_in_place,
                show_orig,
                online_cfg,
                favorite_state,
                selected_text,
                block_under_cursor,
                has_selectable,
            ) = {
                let st = _keep.borrow();
                let scale = st.scale.max(1.0);
                let lx = (lparam.0 as i32 & 0xFFFF) as i16 as f64 / scale;
                let ly = ((lparam.0 as i32 >> 16) & 0xFFFF) as i16 as f64 / scale;
                let pt = Point::new(lx, ly);
                let block = st.hits.iter().rev().find_map(|hb| {
                    if hb.contains_point(pt) {
                        if let HitTarget::Block(ref b) = hb.target {
                            return Some(b.clone());
                        }
                    }
                    None
                });
                (
                    st.state.english_ui,
                    st.state.interaction_mode == RegionInteractionMode::SelectText,
                    st.state.surface_mode == RegionSurfaceMode::InPlace,
                    st.state.show_original,
                    st.state.online_configured,
                    (st.state.phase == RegionPhase::Ready && !st.state.document.blocks.is_empty())
                        .then_some(st.state.favorite),
                    st.selected_text(),
                    block,
                    !st.selectable_blocks.is_empty(),
                )
            };

            let Ok(hmenu) = CreatePopupMenu() else {
                return LRESULT(0);
            };
            let append_item = |id: usize, label: &str| {
                let mut wide: Vec<u16> = OsStr::new(label).encode_wide().collect();
                wide.push(0);
                let _ = AppendMenuW(
                    hmenu,
                    MF_STRING,
                    id,
                    windows::core::PCWSTR(wide.as_ptr()),
                );
            };
            if selected_text.is_some() {
                append_item(1, if en { "Copy (Ctrl+C)" } else { "复制 (Ctrl+C)" });
            }
            if block_under_cursor.is_some() {
                append_item(2, if en { "Copy Block" } else { "复制整段" });
            }
            if select_mode && has_selectable {
                append_item(3, if en { "Select All (Ctrl+A)" } else { "全选 (Ctrl+A)" });
            }
            append_item(4, if en { "Copy All" } else { "复制全部" });
            let _ = AppendMenuW(hmenu, MF_SEPARATOR, 0, None);
            append_item(
                5,
                if select_mode {
                    if en {
                        "Switch to Click-Block Copy"
                    } else {
                        "切换为点击整块复制"
                    }
                } else if en {
                    "Switch to Drag-Select Mode"
                } else {
                    "切换为网页划词模式"
                },
            );
            append_item(
                6,
                if surface_in_place {
                    if en { "Switch to Card View" } else { "切换为卡片视图" }
                } else if en {
                    "Switch to In-Place View"
                } else {
                    "切换为原地覆盖"
                },
            );
            append_item(
                7,
                if show_orig {
                    if en { "Show Translation (Space)" } else { "返回译文 (Space)" }
                } else if en {
                    "Compare Original (Space)"
                } else {
                    "对照原图 (Space)"
                },
            );
            let _ = AppendMenuW(hmenu, MF_SEPARATOR, 0, None);
            append_item(8, if en { "Reselect Region" } else { "重新框选区域" });
            if online_cfg {
                append_item(9, if en { "Retry Translation" } else { "重新翻译" });
                append_item(
                    10,
                    if en { "Retry with Vision Model" } else { "多模态识图重译" },
                );
            }
            append_item(11, if en { "Open Settings…" } else { "打开设置…" });
            if let Some(fav) = favorite_state {
                let label = match (en, fav) {
                    (true, Some(true)) => "Remove Bookmark",
                    (false, Some(true)) => "取消收藏",
                    (true, Some(false)) => "Save to Favorites",
                    (false, Some(false)) => "收藏此译文",
                    (true, None) => "Retry Bookmark",
                    (false, None) => "重试收藏",
                };
                append_item(12, label);
            }

            let mut cur = POINT::default();
            let _ = GetCursorPos(&mut cur);
            set_dismissal_paused(true);
            let _ = SetForegroundWindow(hwnd);
            let cmd = TrackPopupMenu(
                hmenu,
                TPM_LEFTALIGN | TPM_RIGHTBUTTON | TPM_RETURNCMD,
                cur.x,
                cur.y,
                0,
                hwnd,
                None,
            );
            set_dismissal_paused(false);
            let _ = DestroyMenu(hmenu);

            match cmd.0 {
                1 => {
                    if let Some(text) = selected_text {
                        if let Some(cb) = _keep.borrow_mut().on_action.as_mut() {
                            cb(RegionOverlayAction::CopyText(text));
                        }
                    }
                }
                2 => {
                    if let Some(block) = block_under_cursor {
                        if let Some(cb) = _keep.borrow_mut().on_action.as_mut() {
                            cb(RegionOverlayAction::CopyBlock(block));
                        }
                    }
                }
                3 => {
                    let mut st = _keep.borrow_mut();
                    if !st.selectable_blocks.is_empty() {
                        let last_idx = st.selectable_blocks.len() - 1;
                        let last_len = st.selectable_blocks[last_idx].utf16_len;
                        st.sel_anchor = Some(TextCaret {
                            block_idx: 0,
                            utf16_pos: 0,
                        });
                        st.sel_focus = Some(TextCaret {
                            block_idx: last_idx,
                            utf16_pos: last_len,
                        });
                        st.render();
                    }
                }
                4 => {
                    if let Some(cb) = _keep.borrow_mut().on_action.as_mut() {
                        cb(RegionOverlayAction::CopyAll);
                    }
                }
                5 => {
                    if let Some(cb) = _keep.borrow_mut().on_action.as_mut() {
                        cb(RegionOverlayAction::ToggleInteractionMode);
                    }
                }
                6 => {
                    if let Some(cb) = _keep.borrow_mut().on_action.as_mut() {
                        cb(RegionOverlayAction::ToggleSurfaceMode);
                    }
                }
                7 => {
                    if let Some(cb) = _keep.borrow_mut().on_action.as_mut() {
                        cb(RegionOverlayAction::ToggleOriginal);
                    }
                }
                8 => {
                    if let Some(cb) = _keep.borrow_mut().on_action.as_mut() {
                        cb(RegionOverlayAction::Reselect);
                    }
                }
                9 => {
                    if let Some(cb) = _keep.borrow_mut().on_action.as_mut() {
                        cb(RegionOverlayAction::RetryTextLlm);
                    }
                }
                10 => {
                    if let Some(cb) = _keep.borrow_mut().on_action.as_mut() {
                        cb(RegionOverlayAction::RetryVisionLlm);
                    }
                }
                11 => {
                    if let Some(cb) = _keep.borrow_mut().on_action.as_mut() {
                        cb(RegionOverlayAction::OpenSettings);
                    }
                }
                12 => {
                    if let Some(cb) = _keep.borrow_mut().on_action.as_mut() {
                        cb(RegionOverlayAction::ToggleFavorite);
                    }
                }
                _ => {}
            }
            LRESULT(0)
        }
        _ => DefWindowProcW(hwnd, msg, wparam, lparam),
    }
}
