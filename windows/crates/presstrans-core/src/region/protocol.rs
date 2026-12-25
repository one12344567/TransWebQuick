use std::collections::HashSet;
use std::sync::LazyLock;

use regex::Regex;
use serde::{Deserialize, Serialize};

use crate::geometry::{Point, Rect, Size};
use super::RegionMathParser;

static CODE_IDENT_RE: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"^[a-z][a-z0-9]*(?:[-_][a-z0-9]+)+$").expect("valid regex"));
static SCREAMING_SNAKE_RE: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"^[A-Z][A-Z0-9]*(?:_[A-Z0-9]+)+$").expect("valid regex"));
static CAMEL_CASE_RE: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"^[a-z]+[A-Z][A-Za-z0-9]*$").expect("valid regex"));
static PASCAL_MULTI_HUMP_RE: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"^[A-Z][a-z0-9]+[A-Z][A-Za-z0-9]*$").expect("valid regex"));
static HEX_LITERAL_RE: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"^0[xX][0-9a-fA-F]+$").expect("valid regex"));
static VERSION_TAG_RE: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"^v\d+\.\d+(?:\.\d+)?(?:-[A-Za-z0-9.]+)?$").expect("valid regex"));
static CLI_FLAG_RE: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"^--?[A-Za-z][A-Za-z0-9_-]*(?:=[^\s]+)?$").expect("valid regex"));
static DOTTED_CODE_RE: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r"^[a-z_][a-z0-9_]*(?:\.[a-z_][a-z0-9_]*)+(?:\(\))?$").expect("valid regex")
});
static SHORT_INDEX_RE: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"^\([a-zA-Z0-9]{1,3}\)$").expect("valid regex"));
static CITE_BRACKET_RE: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"^\[\d+(?:\s*[-,–]\s*\d+)*\]$").expect("valid regex"));
static TECH_UNIT_RE: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(
        r"^(?:\d+(?:\.\d+)?\s*(?:ms|us|µs|ns|Hz|kHz|MHz|GHz|B|KB|MB|GB|TB|KiB|MiB|GiB|px|pt|dp|sp|em|rem|fps|bps|kbps|Mbps|Gbps|-bit)|\d+(?:\.\d+)?[eE][+-]?\d+|\d+(?:\.\d+)?[BMKT]|\d+(?:\.\d+)?x)$",
    )
    .expect("valid regex")
});
static PURE_CELL_RE: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r"^[\d\.\-\+%~≈≤≥<>]+\s*(?:\([Δ∆A4]\s*=\s*[\d\.]+\))?$").expect("valid regex")
});
static SUBSCRIPT_TAG_RE: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"^[A-Za-z]+_[A-Za-z0-9]+$").expect("valid regex"));
static MEMENTO_TAG_RE: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"^MeMento[PTU]$").expect("valid regex"));
static NUMBERED_LIST_RE: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"^(?:\(\d+\)|\d+\.)\s+").expect("valid regex"));

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum SourceMode {
    #[serde(rename = "local_ocr_preview")]
    LocalOCRPreview,
    #[serde(rename = "mock_template")]
    MockTemplate,
    #[serde(rename = "text_llm")]
    TextLLM,
    #[serde(rename = "vision_llm")]
    VisionLLM,
}

#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct CanvasSize {
    pub width: f64,
    pub height: f64,
}

impl CanvasSize {
    pub fn new(width: f64, height: f64) -> Self {
        Self { width, height }
    }

    pub fn from_size(size: Size) -> Self {
        Self {
            width: size.width,
            height: size.height,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "lowercase")]
pub enum SurfaceTheme {
    #[default]
    Light,
    Dark,
}

/// Versioned wire protocol describing 1:1 spatially positioned text blocks inside a selected screen region.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct RegionTranslationDocument {
    pub version: i32,
    pub mode: SourceMode,
    pub canvas: CanvasSize,
    #[serde(default)]
    pub theme: SurfaceTheme,
    #[serde(rename = "canvasBgHex", default, skip_serializing_if = "Option::is_none")]
    pub canvas_bg_hex: Option<String>,
    #[serde(rename = "bgUniformity", default, skip_serializing_if = "Option::is_none")]
    pub bg_uniformity: Option<f64>,
    pub blocks: Vec<LayoutTextBlock>,
}

impl RegionTranslationDocument {
    pub const CURRENT_VERSION: i32 = 1;

    pub fn new(mode: SourceMode, canvas: CanvasSize, theme: SurfaceTheme, blocks: Vec<LayoutTextBlock>) -> Self {
        Self {
            version: Self::CURRENT_VERSION,
            mode,
            canvas,
            theme,
            canvas_bg_hex: None,
            bg_uniformity: None,
            blocks,
        }
    }

    /// Formats the protocol payload as deterministic, human-readable JSON with sorted keys.
    pub fn pretty_json(&self) -> String {
        let Ok(value) = serde_json::to_value(self) else {
            return "{}".to_string();
        };
        serde_json::to_string_pretty(&value).unwrap_or_else(|_| "{}".to_string())
    }
}

/// Top-left normalized bounding box on a 0...1000 integer grid.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct NormalizedBox {
    pub x: i32,
    pub y: i32,
    pub w: i32,
    pub h: i32,
}

impl NormalizedBox {
    pub fn new(x: i32, y: i32, w: i32, h: i32) -> Self {
        let clamped_x = x.clamp(0, 999);
        let clamped_y = y.clamp(0, 999);
        Self {
            x: clamped_x,
            y: clamped_y,
            w: w.clamp(1, 1000 - clamped_x),
            h: h.clamp(1, 1000 - clamped_y),
        }
    }

    pub fn right(self) -> i32 {
        (self.x + self.w).min(1000)
    }

    pub fn bottom(self) -> i32 {
        (self.y + self.h).min(1000)
    }

    pub fn mid_x(self) -> i32 {
        self.x + self.w / 2
    }

    pub fn mid_y(self) -> i32 {
        self.y + self.h / 2
    }

    /// Converts bottom-left normalized rect (0...1, Vision convention) into top-left 0...1000 coordinates.
    pub fn from_vision(rect: Rect) -> Self {
        let Some(clamped) = rect.intersection(Rect::new(0.0, 0.0, 1.0, 1.0)) else {
            return Self::new(0, 0, 1, 1);
        };
        let x = (clamped.min_x() * 1000.0).round() as i32;
        let y = ((1.0 - clamped.max_y()) * 1000.0).round() as i32;
        let w = (clamped.width * 1000.0).round() as i32;
        let h = (clamped.height * 1000.0).round() as i32;
        Self::new(x, y, w, h)
    }

    /// Converts top-left normalized rect (0...1) into top-left 0...1000 coordinates.
    pub fn from_top_left_unit(rect: Rect) -> Self {
        let Some(clamped) = rect.intersection(Rect::new(0.0, 0.0, 1.0, 1.0)) else {
            return Self::new(0, 0, 1, 1);
        };
        let x = (clamped.min_x() * 1000.0).round() as i32;
        let y = (clamped.min_y() * 1000.0).round() as i32;
        let w = (clamped.width * 1000.0).round() as i32;
        let h = (clamped.height * 1000.0).round() as i32;
        Self::new(x, y, w, h)
    }

    /// Projects this normalized box into top-left point coordinates inside `size`.
    pub fn rect(self, size: Size) -> Rect {
        Rect::new(
            self.x as f64 / 1000.0 * size.width,
            self.y as f64 / 1000.0 * size.height,
            self.w as f64 / 1000.0 * size.width,
            self.h as f64 / 1000.0 * size.height,
        )
    }

    pub fn union(self, other: Self) -> Self {
        let min_x = self.x.min(other.x);
        let min_y = self.y.min(other.y);
        let max_x = self.right().max(other.right());
        let max_y = self.bottom().max(other.bottom());
        Self::new(min_x, min_y, max_x - min_x, max_y - min_y)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize, Default)]
#[serde(rename_all = "lowercase")]
pub enum TextAlign {
    #[default]
    Leading,
    Center,
    Trailing,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize, Default)]
#[serde(rename_all = "lowercase")]
pub enum FontWeight {
    #[default]
    Regular,
    Medium,
    Semibold,
    Bold,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize, Default)]
#[serde(rename_all = "lowercase")]
pub enum BlockRole {
    Heading,
    #[default]
    Body,
    Caption,
    Badge,
    Button,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct StyledRun {
    pub text: String,
    #[serde(default)]
    pub weight: FontWeight,
    #[serde(rename = "fgHex", default, skip_serializing_if = "Option::is_none")]
    pub fg_hex: Option<String>,
}

fn default_lines() -> usize {
    1
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct LayoutTextBlock {
    pub id: String,
    #[serde(rename = "box")]
    pub box_rect: NormalizedBox,
    pub source: String,
    #[serde(rename = "styledSource", default, skip_serializing_if = "Option::is_none")]
    pub styled_source: Option<String>,
    pub translation: String,
    #[serde(default)]
    pub align: TextAlign,
    #[serde(default)]
    pub weight: FontWeight,
    #[serde(default)]
    pub role: BlockRole,
    #[serde(default = "default_lines")]
    pub lines: usize,
    #[serde(rename = "bgHex", default, skip_serializing_if = "Option::is_none")]
    pub bg_hex: Option<String>,
    #[serde(rename = "fgHex", default, skip_serializing_if = "Option::is_none")]
    pub fg_hex: Option<String>,
    #[serde(rename = "fontPt", default, skip_serializing_if = "Option::is_none")]
    pub font_pt: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub clearance: Option<NormalizedBox>,
    #[serde(rename = "isVertical", default)]
    pub is_vertical: bool,
    #[serde(rename = "angleDeg", default)]
    pub angle_deg: f64,
    #[serde(rename = "orientedWidthPt", default, skip_serializing_if = "Option::is_none")]
    pub oriented_width_pt: Option<f64>,
    #[serde(rename = "orientedHeightPt", default, skip_serializing_if = "Option::is_none")]
    pub oriented_height_pt: Option<f64>,
    #[serde(rename = "hasLeftIcon", default)]
    pub has_left_icon: bool,
    #[serde(rename = "isCodeIdentifier", default)]
    pub is_code_identifier: bool,
    #[serde(default)]
    pub concise: bool,
    #[serde(rename = "needsMathVLM", default)]
    pub needs_math_vlm: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub runs: Option<Vec<StyledRun>>,
}

impl LayoutTextBlock {
    pub fn new(
        id: impl Into<String>,
        box_rect: NormalizedBox,
        source: impl Into<String>,
        translation: impl Into<String>,
    ) -> Self {
        Self {
            id: id.into(),
            box_rect,
            source: source.into(),
            styled_source: None,
            translation: translation.into(),
            align: TextAlign::Leading,
            weight: FontWeight::Regular,
            role: BlockRole::Body,
            lines: 1,
            bg_hex: None,
            fg_hex: None,
            font_pt: None,
            clearance: None,
            is_vertical: false,
            angle_deg: 0.0,
            oriented_width_pt: None,
            oriented_height_pt: None,
            has_left_icon: false,
            is_code_identifier: false,
            concise: false,
            needs_math_vlm: false,
            runs: None,
        }
    }

    pub fn strip_bold_markers(text: &str) -> String {
        text.replace("**", "")
    }

    pub fn plain_copy_text(text: &str) -> String {
        RegionMathParser::plain_text(text)
    }
}

#[derive(Debug, Clone, PartialEq)]
pub struct RawLine {
    pub box_rect: NormalizedBox,
    pub text: String,
    pub bg_hex: Option<String>,
    pub fg_hex: Option<String>,
    pub font_pt: Option<f64>,
    pub vision_rect: Option<Rect>,
    pub vision_quad: Option<[Point; 4]>,
    pub has_visual_companion: bool,
    pub clearance: Option<NormalizedBox>,
    pub is_bold_line: bool,
    pub has_bold_lead_in: bool,
    pub relative_stroke: Option<f64>,
    pub styled_text: Option<String>,
    pub is_vertical: bool,
    pub angle_deg: f64,
    pub oriented_width_pt: Option<f64>,
    pub oriented_height_pt: Option<f64>,
    pub has_left_icon: bool,
    pub is_code_identifier: bool,
    pub runs: Option<Vec<StyledRun>>,
}

impl RawLine {
    pub fn new(box_rect: NormalizedBox, text: impl Into<String>) -> Self {
        Self {
            box_rect,
            text: text.into(),
            bg_hex: None,
            fg_hex: None,
            font_pt: None,
            vision_rect: None,
            vision_quad: None,
            has_visual_companion: false,
            clearance: None,
            is_bold_line: false,
            has_bold_lead_in: false,
            relative_stroke: None,
            styled_text: None,
            is_vertical: false,
            angle_deg: 0.0,
            oriented_width_pt: None,
            oriented_height_pt: None,
            has_left_icon: false,
            is_code_identifier: false,
            runs: None,
        }
    }
}

struct Cluster {
    box_rect: NormalizedBox,
    last_line: RawLine,
    has_companion: bool,
    has_numeric_companion: bool,
    lines: Vec<RawLine>,
}

pub type DividerCheck<'a> = &'a dyn Fn(&RawLine, &RawLine) -> bool;

/// Merges vertically stacked OCR lines into paragraphs while preserving spatially distinct UI zones.
pub struct RegionBlockMerger;

impl RegionBlockMerger {
    /// Returns true for pure numbers, punctuation, symbols, and ranges (no alphabetic letters).
    pub fn is_numeric_or_symbolic(text: &str) -> bool {
        let cleaned = text.trim().replace('¿', "");
        let cleaned = cleaned.trim();
        if cleaned.is_empty() {
            return false;
        }
        cleaned.chars().all(|c| !c.is_alphabetic())
    }

    pub fn is_code_identifier(text: &str) -> bool {
        let trimmed = text.trim();
        if trimmed.is_empty()
            || trimmed.chars().any(char::is_whitespace)
            || trimmed.chars().any(Self::is_cjk)
        {
            return false;
        }
        if CODE_IDENT_RE.is_match(trimmed)
            || SCREAMING_SNAKE_RE.is_match(trimmed)
            || CAMEL_CASE_RE.is_match(trimmed)
            || PASCAL_MULTI_HUMP_RE.is_match(trimmed)
            || HEX_LITERAL_RE.is_match(trimmed)
            || VERSION_TAG_RE.is_match(trimmed)
            || CLI_FLAG_RE.is_match(trimmed)
            || DOTTED_CODE_RE.is_match(trimmed)
        {
            return true;
        }
        if trimmed.starts_with("http://") || trimmed.starts_with("https://") {
            return true;
        }
        if trimmed.contains("::")
            && trimmed
                .chars()
                .all(|c| c.is_ascii_alphanumeric() || matches!(c, '_' | ':'))
        {
            return true;
        }
        let looks_like_path = trimmed.starts_with("./")
            || trimmed.starts_with("../")
            || trimmed.starts_with('/')
            || trimmed.contains('\\')
            || trimmed.matches('/').count() >= 2
            || (trimmed.contains('/') && trimmed.contains('.'));
        looks_like_path
            && trimmed.chars().any(|c| c.is_ascii_alphabetic())
            && trimmed
                .chars()
                .all(|c| c.is_ascii_alphanumeric() || matches!(c, '/' | '\\' | '.' | '_' | '-' | ':' | '~'))
    }

    fn is_math_or_greek_char(c: char) -> bool {
        let cp = c as u32;
        (0x0370..=0x03FF).contains(&cp)
            || matches!(
                c,
                'ℝ' | 'ℕ' | 'ℤ' | 'ℚ' | 'ℂ' | '𝔼' | 'ℙ' | '∑' | '∏' | '∫' | '∂' | '∇'
                    | '√' | '±' | '∓' | '×' | '÷' | '∩' | '∪' | '∀' | '∃' | '∄' | '∞'
                    | '∝' | '≡' | '∼' | '≈' | '≠' | '≤' | '≥' | '∈' | '∉' | '⊂' | '⊆'
                    | '⊃' | '⊇' | '→' | '←' | '↔' | '⇒' | '⇐' | '⇔' | '⟨' | '⟩' | '‖'
                    | '·' | '−'
            )
    }

    pub fn is_pure_math_or_numeric(text: &str) -> bool {
        if Self::is_numeric_or_symbolic(text) {
            return true;
        }
        let trimmed = text.trim();
        if trimmed.is_empty() {
            return false;
        }
        if PURE_CELL_RE.is_match(trimmed)
            || SHORT_INDEX_RE.is_match(trimmed)
            || CITE_BRACKET_RE.is_match(trimmed)
            || TECH_UNIT_RE.is_match(trimmed)
        {
            return true;
        }
        if !trimmed.chars().any(char::is_whitespace)
            && (trimmed == "MeMento"
                || SUBSCRIPT_TAG_RE.is_match(trimmed)
                || MEMENTO_TAG_RE.is_match(trimmed)
                || Self::is_code_identifier(trimmed))
        {
            return true;
        }
        // Standalone LaTeX math block covering the full trimmed string.
        if (trimmed.starts_with("$$")
            && trimmed.ends_with("$$")
            && trimmed.len() > 4
            && !trimmed[2..trimmed.len() - 2].contains("$$"))
            || (trimmed.starts_with('$')
                && trimmed.ends_with('$')
                && trimmed.len() > 2
                && !trimmed[1..trimmed.len() - 1].contains('$'))
            || (trimmed.starts_with("\\(")
                && trimmed.ends_with("\\)")
                && trimmed.len() > 4
                && !trimmed[2..trimmed.len() - 2].contains("\\)"))
            || (trimmed.starts_with("\\[")
                && trimmed.ends_with("\\]")
                && trimmed.len() > 4
                && !trimmed[2..trimmed.len() - 2].contains("\\]"))
        {
            return true;
        }

        if trimmed.chars().count() <= 180 && !trimmed.chars().any(Self::is_cjk) {
            let has_math_syntax = trimmed.chars().any(|c| {
                matches!(
                    c,
                    '=' | '^' | '_' | '\\' | '+' | '<' | '>' | '{' | '}' | '∑' | '∏' | '∫'
                        | '∂' | '∇' | '√' | '±' | '∓' | '×' | '÷' | '∩' | '∪' | '∀' | '∃'
                        | '∄' | '∞' | '∝' | '≡' | '∼' | '≈' | '≠' | '≤' | '≥' | '∈' | '∉'
                        | '⊂' | '⊆' | '⊃' | '⊇' | '→' | '←' | '↔' | '⇒' | '⇔' | '|'
                ) || Self::is_math_or_greek_char(c)
            }) || {
                let bytes = trimmed.as_bytes();
                bytes.windows(2).any(|w| {
                    w[0].is_ascii_alphabetic() && (w[1] == b'(' || w[1] == b'[')
                })
            };

            if has_math_syntax {
                let math_tokens: HashSet<&'static str> = [
                    "sin", "cos", "tan", "cot", "sec", "csc", "arcsin", "arccos", "arctan",
                    "sinh", "cosh", "tanh", "log", "exp", "lim", "max", "min", "sup", "inf",
                    "arg", "argmax", "argmin", "softmax", "softmin", "sigmoid", "relu", "gelu",
                    "silu", "norm", "det", "dim", "ker", "rank", "diag", "mod", "gcd", "lcm",
                    "var", "cov", "std", "mean", "prob", "loss", "sgn", "sign", "const", "def",
                    "grad", "span", "supp", "dom", "iff", "frac", "sqrt", "sum", "prod", "int",
                    "mathbf", "mathrm", "mathcal", "mathbb", "text", "tilde", "bar", "hat", "vec",
                    "left", "right", "cdot", "times", "approx", "leq", "geq", "neq", "infty",
                    "partial", "nabla", "forall", "exists", "alpha", "beta", "gamma", "delta",
                    "epsilon", "theta", "lambda", "sigma", "omega", "phi", "psi", "tau", "rho",
                    "eta", "zeta", "kappa", "fenc", "jenc", "ptime", "penv", "nsat", "kmax",
                    "rgold", "rchosen", "chosen", "gold", "time", "env",
                ]
                .into_iter()
                .collect();
                let has_prose_word = trimmed
                    .split(|c: char| !c.is_alphabetic())
                    .filter(|w| !w.is_empty())
                    .filter(|w| !w.chars().all(Self::is_math_or_greek_char))
                    .map(str::to_lowercase)
                    .any(|w| w.chars().count() >= 3 && !math_tokens.contains(w.as_str()));
                if !has_prose_word {
                    return true;
                }
            }
        }
        false
    }

    pub fn detect_needs_math_vlm(text: &str) -> bool {
        if Self::is_pure_math_or_numeric(text) {
            return false;
        }
        let trimmed = text.trim();
        if trimmed.is_empty() {
            return false;
        }
        let garbled_hints = [
            "Rehosen",
            "Rchosen",
            "Rgold",
            "Kmax",
            "fenc",
            "Jenc",
            "ptime",
            "penv",
            "A to Oracle",
            "4 to Oracle",
            "ẽ",
            "embedding 2.",
            "[R",
            "|R",
        ];
        if garbled_hints.iter().any(|h| trimmed.contains(h)) {
            return true;
        }
        Self::is_formula_or_fraction_line(trimmed) && trimmed.split_whitespace().count() >= 4
    }

    pub fn is_formula_or_fraction_line(text: &str) -> bool {
        let trimmed = text.trim();
        if trimmed.is_empty() {
            return false;
        }
        if trimmed.contains('=') {
            let math_hints = [
                "∩", "×", "∈", "∑", "{", "}", "|", "_", "^", "+", "−", "nSAT", "EE", "ẽ", "xt =",
                "et =", "fenc", "Kmax", "Rgold",
            ];
            if math_hints.iter().any(|h| trimmed.contains(h)) {
                return true;
            }
        }
        trimmed.chars().count() <= 18
            && !trimmed.contains('.')
            && !trimmed.contains(':')
            && (trimmed.starts_with('|') || trimmed.starts_with("[R") || trimmed.starts_with("R_"))
    }

    pub fn starts_list_item(text: &str) -> bool {
        let trimmed = text.trim();
        let Some(first) = trimmed.chars().next() else {
            return false;
        };
        if matches!(first, '•' | '◦' | '▪' | '▫' | '‣' | '–' | '—') {
            return true;
        }
        if trimmed.starts_with("- ") || trimmed.starts_with("* ") {
            return true;
        }
        NUMBERED_LIST_RE.is_match(trimmed)
    }

    pub fn merge(
        raw_lines: &[RawLine],
        canvas_bg_hex: Option<&str>,
        canvas_height: Option<f64>,
        divider_check: Option<DividerCheck<'_>>,
    ) -> Vec<LayoutTextBlock> {
        let cleaned_raw: Vec<RawLine> = raw_lines
            .iter()
            .filter_map(|line| {
                let text = line.text.trim().to_string();
                if text.is_empty() {
                    return None;
                }
                let mut cloned = line.clone();
                cloned.text = text;
                Some(cloned)
            })
            .collect();

        // Drop tall vertical OCR splice artifacts (e.g. stacked years across multiple rows).
        let cleaned: Vec<RawLine> = cleaned_raw
            .iter()
            .enumerate()
            .filter_map(|(idx, item)| {
                if Self::is_numeric_or_symbolic(&item.text) && item.box_rect.h > item.box_rect.w {
                    let overlapping_rows = cleaned_raw
                        .iter()
                        .enumerate()
                        .filter(|&(other_idx, other)| {
                            if other_idx == idx {
                                return false;
                            }
                            let v_over = item.box_rect.bottom().min(other.box_rect.bottom())
                                - item.box_rect.y.max(other.box_rect.y);
                            let h_over = item.box_rect.right().min(other.box_rect.right())
                                - item.box_rect.x.max(other.box_rect.x);
                            v_over > 2
                                && h_over > 2
                                && !Self::is_numeric_or_symbolic(&other.text)
                        })
                        .count();
                    if overlapping_rows >= 2 {
                        return None;
                    }
                }
                Some(item.clone())
            })
            .collect();

        if cleaned.is_empty() {
            return Vec::new();
        }

        let mut initial_sorted = cleaned;
        Self::reading_order(&mut initial_sorted, |line| line.box_rect, i32::MAX);
        let sorted = Self::stitch_inline_fragments(initial_sorted);

        let mut has_row_companion = HashSet::new();
        let mut has_numeric_companion = HashSet::new();
        for (i, si) in sorted.iter().enumerate() {
            if si.has_visual_companion {
                has_row_companion.insert(i);
            }
            for (j, sj) in sorted.iter().enumerate() {
                if i == j {
                    continue;
                }
                let a = si.box_rect;
                let b = sj.box_rect;
                let min_h = a.h.min(b.h).max(1);
                let v_overlap = a.bottom().min(b.bottom()) - a.y.max(b.y);
                let h_overlap = a.right().min(b.right()) - a.x.max(b.x);
                if (v_overlap as f64) / (min_h as f64) >= 0.38 && h_overlap <= 0 {
                    has_row_companion.insert(i);
                    if Self::is_numeric_or_symbolic(&sj.text) || (b.right() >= 880 && b.w <= 220) {
                        has_numeric_companion.insert(i);
                    }
                }
            }
        }

        let mut clusters: Vec<Cluster> = Vec::new();
        for (line_idx, line) in sorted.into_iter().enumerate() {
            let line_has_companion = has_row_companion.contains(&line_idx);
            let line_has_numeric_companion = has_numeric_companion.contains(&line_idx);
            if let Some(index) = Self::best_cluster_index(
                &line,
                line_has_companion,
                line_has_numeric_companion,
                &clusters,
                divider_check,
            ) {
                clusters[index].box_rect = clusters[index].box_rect.union(line.box_rect);
                clusters[index].last_line = line.clone();
                clusters[index].has_companion |= line_has_companion;
                clusters[index].has_numeric_companion |= line_has_numeric_companion;
                clusters[index].lines.push(line);
            } else {
                clusters.push(Cluster {
                    box_rect: line.box_rect,
                    last_line: line.clone(),
                    has_companion: line_has_companion,
                    has_numeric_companion: line_has_numeric_companion,
                    lines: vec![line],
                });
            }
        }

        let mut ordered = clusters;
        Self::reading_order(&mut ordered, |cluster| cluster.box_rect, 24);

        let mut heights: Vec<i32> = ordered
            .iter()
            .flat_map(|c| c.lines.iter().map(|l| l.box_rect.h))
            .collect();
        heights.sort_unstable();
        let median_h = heights[heights.len() / 2];

        let cluster_texts: Vec<String> = ordered
            .iter()
            .map(|c| {
                let parts: Vec<&str> = c.lines.iter().map(|l| l.text.as_str()).collect();
                Self::join_lines(&parts)
            })
            .collect();

        let cluster_styled_texts: Vec<Option<String>> = ordered
            .iter()
            .map(|c| {
                if !c.lines.iter().any(|l| l.styled_text.is_some()) {
                    return None;
                }
                let parts: Vec<&str> = c
                    .lines
                    .iter()
                    .map(|l| l.styled_text.as_deref().unwrap_or(&l.text))
                    .collect();
                let joined = Self::join_lines(&parts)
                    .replace("** **", " ")
                    .replace("**  **", " ");
                Some(joined)
            })
            .collect();

        let cluster_avg_heights: Vec<i32> = ordered
            .iter()
            .map(|c| {
                let sum: i32 = c.lines.iter().map(|l| l.box_rect.h).sum();
                sum / (c.lines.len().max(1) as i32)
            })
            .collect();

        let mut cluster_measured_pts: Vec<Option<f64>> = ordered
            .iter()
            .enumerate()
            .map(|(idx, cluster)| {
                let mut pts: Vec<f64> = cluster.lines.iter().filter_map(|l| l.font_pt).collect();
                if !pts.is_empty() {
                    pts.sort_by(f64::total_cmp);
                    return Some(pts[pts.len() / 2]);
                }
                if let Some(ch) = canvas_height {
                    let h_pt = (cluster_avg_heights[idx] as f64) / 1000.0 * ch;
                    return Some((h_pt * 0.72).clamp(8.5, 48.0));
                }
                None
            })
            .collect();

        let body_ref_pt: Option<f64> = {
            let wide_prose: Vec<usize> = (0..ordered.len())
                .filter(|&idx| {
                    let c = &ordered[idx];
                    let t = &cluster_texts[idx];
                    c.box_rect.w >= 450
                        && t.chars().count() >= 35
                        && !c.lines.iter().all(|l| l.is_vertical)
                        && !c.lines.iter().any(|l| l.angle_deg.abs() > 4.0)
                        && !Self::is_formula_or_fraction_line(t)
                        && !Self::is_numeric_or_symbolic(t)
                        && cluster_measured_pts[idx].is_some()
                })
                .collect();
            let non_numeric: Vec<usize> = (0..ordered.len())
                .filter(|&idx| {
                    !Self::is_numeric_or_symbolic(&cluster_texts[idx])
                        && cluster_measured_pts[idx].is_some()
                })
                .collect();
            let long_non_numeric: Vec<usize> = non_numeric
                .iter()
                .copied()
                .filter(|&idx| cluster_texts[idx].chars().count() >= 16)
                .collect();
            let chosen = if !wide_prose.is_empty() {
                wide_prose
            } else if !long_non_numeric.is_empty() {
                long_non_numeric
            } else {
                non_numeric
            };
            let mut weighted_pts: Vec<f64> = Vec::new();
            for idx in chosen {
                if let Some(pt) = cluster_measured_pts[idx] {
                    let rep = (cluster_texts[idx].chars().count() / 12).clamp(1, 8);
                    for _ in 0..rep {
                        weighted_pts.push(pt);
                    }
                }
            }
            if weighted_pts.is_empty() {
                weighted_pts = cluster_measured_pts.iter().filter_map(|&p| p).collect();
            }
            if weighted_pts.is_empty() {
                None
            } else {
                weighted_pts.sort_by(f64::total_cmp);
                Some(weighted_pts[weighted_pts.len() / 2])
            }
        };

        if let Some(ref_pt) = body_ref_pt {
            for idx in 0..ordered.len() {
                if Self::is_formula_or_fraction_line(&cluster_texts[idx]) {
                    if let Some(pt) = cluster_measured_pts[idx] {
                        if pt > ref_pt * 1.15 {
                            cluster_measured_pts[idx] = Some(ref_pt);
                        }
                    }
                }
            }
        }

        let cluster_bgs: Vec<Option<String>> = ordered
            .iter()
            .map(|c| {
                let hexes: Vec<&str> = c.lines.iter().filter_map(|l| l.bg_hex.as_deref()).collect();
                Self::median_hex(&hexes)
            })
            .collect();

        let raw_distinct_surface: Vec<bool> = (0..ordered.len())
            .map(|idx| match (canvas_bg_hex, cluster_bgs[idx].as_deref()) {
                (Some(c_bg), Some(bg)) => !Self::colors_similar(bg, c_bg, 40),
                _ => false,
            })
            .collect();

        ordered
            .iter()
            .enumerate()
            .map(|(index, cluster)| {
                let text = &cluster_texts[index];
                let styled_text = cluster_styled_texts[index].clone();
                let avg_line_h = cluster_avg_heights[index];
                let cluster_pt = cluster_measured_pts[index];
                let cluster_is_vertical = cluster
                    .lines
                    .iter()
                    .all(|l| l.is_vertical || (l.angle_deg.abs() >= 75.0 && l.angle_deg.abs() <= 105.0));
                let cluster_angle_deg = if cluster.lines.len() == 1 {
                    let a = cluster.lines[0].angle_deg;
                    if a.abs() > 4.0 {
                        a
                    } else if cluster_is_vertical {
                        -90.0
                    } else {
                        0.0
                    }
                } else {
                    let mut angles: Vec<f64> = cluster
                        .lines
                        .iter()
                        .map(|l| l.angle_deg)
                        .filter(|a| a.abs() > 4.0)
                        .collect();
                    angles.sort_by(f64::total_cmp);
                    if !angles.is_empty() && angles.len() == cluster.lines.len() {
                        angles[angles.len() / 2]
                    } else if cluster_is_vertical {
                        -90.0
                    } else {
                        0.0
                    }
                };
                let cluster_oriented_w = if cluster.lines.len() == 1 {
                    cluster.lines[0].oriented_width_pt
                } else {
                    None
                };
                let cluster_oriented_h = if cluster.lines.len() == 1 {
                    cluster.lines[0].oriented_height_pt
                } else {
                    None
                };
                let cluster_has_left_icon = cluster.lines.iter().any(|l| l.has_left_icon);
                let cluster_is_code_id =
                    cluster.lines.len() == 1 && cluster.lines[0].is_code_identifier;
                let cluster_is_bold = cluster.lines.iter().all(|l| l.is_bold_line);
                let mut rel_strokes: Vec<f64> =
                    cluster.lines.iter().filter_map(|l| l.relative_stroke).collect();
                rel_strokes.sort_by(f64::total_cmp);
                let cluster_rel_stroke = if rel_strokes.is_empty() {
                    None
                } else {
                    Some(rel_strokes[rel_strokes.len() / 2])
                };
                let is_formula = Self::is_formula_or_fraction_line(text);
                let ends_with_sentence_punct = text
                    .trim()
                    .chars()
                    .last()
                    .is_some_and(|c| matches!(c, '.' | '。' | '!' | '！' | '?' | '？'));

                let bg_hex = cluster_bgs[index].clone();
                let fg_hex = {
                    let hexes: Vec<&str> =
                        cluster.lines.iter().filter_map(|l| l.fg_hex.as_deref()).collect();
                    Self::median_hex(&hexes)
                };
                let plain_list_siblings = (0..ordered.len())
                    .filter(|&other_idx| {
                        other_idx != index
                            && !raw_distinct_surface[other_idx]
                            && (ordered[other_idx].box_rect.x - cluster.box_rect.x).abs() <= 20
                    })
                    .count();
                let has_distinct_surface = raw_distinct_surface[index] && plain_list_siblings < 2;
                let text_chars = text.chars().count();

                let is_heading = if cluster_is_vertical || is_formula || text.contains('=') {
                    false
                } else if let (Some(c_pt), Some(b_pt)) = (cluster_pt, body_ref_pt) {
                    let large_heading = cluster.lines.len() <= 2
                        && text_chars <= 95
                        && !ends_with_sentence_punct
                        && c_pt >= (b_pt * 1.24).max(14.5)
                        && (cluster_is_bold || c_pt >= (b_pt * 1.32).max(16.0));
                    let bold_subheading = cluster_is_bold
                        && cluster.lines.len() == 1
                        && text_chars <= 95
                        && !ends_with_sentence_punct
                        && !has_distinct_surface
                        && !cluster.has_companion
                        && c_pt >= b_pt * 0.94;
                    large_heading || bold_subheading
                } else {
                    cluster.lines.len() <= 2
                        && text_chars <= 90
                        && !ends_with_sentence_punct
                        && avg_line_h >= ((median_h as f64 * 1.35) as i32) + 4
                };

                let intra_centered = if cluster.lines.len() >= 2 {
                    let mids: Vec<i32> = cluster.lines.iter().map(|l| l.box_rect.mid_x()).collect();
                    let xs: Vec<i32> = cluster.lines.iter().map(|l| l.box_rect.x).collect();
                    let mid_spread = mids.iter().max().unwrap_or(&0) - mids.iter().min().unwrap_or(&0);
                    let x_spread = xs.iter().max().unwrap_or(&0) - xs.iter().min().unwrap_or(&0);
                    mid_spread <= 12 && x_spread >= 4 && mid_spread <= x_spread
                } else {
                    false
                };
                let is_centered = !cluster_is_vertical
                    && (intra_centered
                        || (cluster.box_rect.w < 700 && (cluster.box_rect.mid_x() - 500).abs() <= 35));
                let is_right_edge = !cluster_is_vertical
                    && cluster.lines.len() == 1
                    && cluster.box_rect.right() >= 880
                    && cluster.box_rect.w <= 220;
                let word_count = text.split_whitespace().count();

                let is_small = if let (Some(c_pt), Some(b_pt)) = (cluster_pt, body_ref_pt) {
                    c_pt <= b_pt * 0.84
                        || (is_right_edge && !has_distinct_surface && c_pt < b_pt * 0.96)
                } else {
                    avg_line_h <= (median_h as f64 * 0.78) as i32
                        || (is_right_edge && !has_distinct_surface && avg_line_h < median_h)
                };

                let (role, weight) = if is_heading {
                    (
                        BlockRole::Heading,
                        if cluster_is_bold || cluster_rel_stroke.unwrap_or(0.0) >= 1.28 {
                            FontWeight::Bold
                        } else {
                            FontWeight::Semibold
                        },
                    )
                } else if has_distinct_surface
                    && cluster.lines.len() == 1
                    && word_count <= 3
                    && cluster.box_rect.w <= 340
                {
                    (
                        if is_small {
                            BlockRole::Badge
                        } else {
                            BlockRole::Button
                        },
                        if cluster_is_bold {
                            FontWeight::Bold
                        } else {
                            FontWeight::Medium
                        },
                    )
                } else if cluster_is_bold {
                    (
                        if is_small {
                            BlockRole::Caption
                        } else {
                            BlockRole::Body
                        },
                        if cluster_rel_stroke.unwrap_or(1.25) >= 1.32 {
                            FontWeight::Bold
                        } else {
                            FontWeight::Semibold
                        },
                    )
                } else if is_small {
                    (BlockRole::Caption, FontWeight::Regular)
                } else {
                    (BlockRole::Body, FontWeight::Regular)
                };

                let align = if role == BlockRole::Badge || role == BlockRole::Button {
                    TextAlign::Center
                } else if is_right_edge {
                    TextAlign::Trailing
                } else if is_centered {
                    TextAlign::Center
                } else {
                    TextAlign::Leading
                };

                let clearance = {
                    let cs: Vec<NormalizedBox> =
                        cluster.lines.iter().filter_map(|l| l.clearance).collect();
                    if cs.is_empty() {
                        None
                    } else {
                        let min_x = cluster
                            .box_rect
                            .x
                            .min(cs.iter().map(|c| c.x).max().unwrap_or(cluster.box_rect.x));
                        let max_r = cluster.box_rect.right().max(
                            cs.iter()
                                .map(|c| c.right())
                                .min()
                                .unwrap_or(cluster.box_rect.right()),
                        );
                        let min_y = cluster
                            .box_rect
                            .y
                            .min(cs.first().map(|c| c.y).unwrap_or(cluster.box_rect.y));
                        let max_b = cluster.box_rect.bottom().max(
                            cs.last()
                                .map(|c| c.bottom())
                                .unwrap_or(cluster.box_rect.bottom()),
                        );
                        Some(NormalizedBox::new(
                            min_x,
                            min_y,
                            (max_r - min_x).max(1),
                            (max_b - min_y).max(1),
                        ))
                    }
                };

                let is_concise = cluster_angle_deg.abs() > 4.0
                    || cluster_is_vertical
                    || role == BlockRole::Badge
                    || role == BlockRole::Button
                    || cluster_has_left_icon
                    || text.ends_with("...")
                    || text.ends_with('…')
                    || (cluster.lines.len() <= 2
                        && cluster.box_rect.w < 420
                        && (cluster.has_companion || text_chars < 45));
                let needs_math_vlm = Self::detect_needs_math_vlm(text);
                let cluster_runs = if cluster.lines.len() == 1 {
                    cluster.lines[0].runs.clone()
                } else {
                    None
                };

                LayoutTextBlock {
                    id: format!("b{}", index + 1),
                    box_rect: cluster.box_rect,
                    source: text.clone(),
                    styled_source: styled_text,
                    translation: text.clone(),
                    align,
                    weight,
                    role,
                    lines: cluster.lines.len().max(1),
                    bg_hex,
                    fg_hex,
                    font_pt: cluster_pt,
                    clearance,
                    is_vertical: cluster_is_vertical,
                    angle_deg: cluster_angle_deg,
                    oriented_width_pt: cluster_oriented_w,
                    oriented_height_pt: cluster_oriented_h,
                    has_left_icon: cluster_has_left_icon,
                    is_code_identifier: cluster_is_code_id,
                    concise: is_concise,
                    needs_math_vlm,
                    runs: cluster_runs,
                }
            })
            .collect()
    }

    fn best_cluster_index(
        line: &RawLine,
        has_companion: bool,
        has_numeric_companion: bool,
        clusters: &[Cluster],
        divider_check: Option<DividerCheck<'_>>,
    ) -> Option<usize> {
        let mut best_index = None;
        let mut best_gap = i32::MAX;

        for (index, cluster) in clusters.iter().enumerate() {
            if cluster.last_line.is_vertical || line.is_vertical {
                continue;
            }
            if cluster.last_line.angle_deg.abs() > 4.0
                || line.angle_deg.abs() > 4.0
                || (cluster.last_line.angle_deg - line.angle_deg).abs() > 6.0
            {
                continue;
            }
            if cluster.last_line.text.ends_with("...") || cluster.last_line.text.ends_with('…') {
                continue;
            }
            if line.has_left_icon || cluster.last_line.has_left_icon {
                continue;
            }
            if line.is_code_identifier || cluster.last_line.is_code_identifier {
                continue;
            }
            if Self::is_numeric_or_symbolic(&cluster.last_line.text)
                || Self::is_numeric_or_symbolic(&line.text)
            {
                continue;
            }
            if Self::starts_list_item(&line.text) {
                continue;
            }
            if cluster.last_line.is_bold_line != line.is_bold_line {
                continue;
            }
            if let Some(check) = divider_check {
                if check(&cluster.last_line, line) {
                    continue;
                }
            }

            let prev = cluster.last_line.box_rect;
            let min_h = prev.h.min(line.box_rect.h).max(1);
            let max_h = prev.h.max(line.box_rect.h);

            if prev.x - line.box_rect.x >= 12 {
                continue;
            }

            let either_is_formula = Self::is_formula_or_fraction_line(&cluster.last_line.text)
                || Self::is_formula_or_fraction_line(&line.text);
            let same_left_edge = (cluster.box_rect.x - line.box_rect.x).abs() <= 15;
            let max_h_limit = if either_is_formula {
                (min_h as f64 * 2.2) as i32 + 4
            } else if same_left_edge {
                (min_h as f64 * 1.65) as i32 + 2
            } else {
                (min_h as f64 * 1.38) as i32 + 2
            };
            if max_h > max_h_limit {
                continue;
            }
            if !either_is_formula {
                if let (Some(p_a), Some(p_b)) = (cluster.last_line.font_pt, line.font_pt) {
                    if p_a.max(p_b) > p_a.min(p_b) * 1.45 {
                        continue;
                    }
                }
            }

            let vertical_overlap = prev.bottom().min(line.box_rect.bottom()) - prev.y.max(line.box_rect.y);
            if (vertical_overlap as f64) / (min_h as f64) >= 0.45 {
                continue;
            }

            let mid_top = prev.bottom();
            let mid_bottom = line.box_rect.y;
            if mid_bottom > mid_top {
                let blocked_by_intermediate = clusters.iter().enumerate().any(|(other_idx, other)| {
                    if other_idx == index {
                        return false;
                    }
                    let o = other.box_rect;
                    let horiz = o.right().min(line.box_rect.right()) - o.x.max(line.box_rect.x);
                    horiz > o.w.min(line.box_rect.w) / 3 && o.mid_y() > mid_top && o.mid_y() < mid_bottom
                });
                if blocked_by_intermediate {
                    continue;
                }
            }

            let gap = line.box_rect.y - prev.bottom();
            let min_gap = -((min_h as f64 * 0.44).round() as i32).max(6);
            let tight_limit = ((max_h as f64 * 0.50) as i32).max(6);
            let prose_limit = ((max_h as f64 * 1.02) as i32).max(10);
            if gap < min_gap || gap > prose_limit {
                continue;
            }
            if gap < 0 && line.box_rect.mid_y() <= prev.mid_y() + (min_h / 2) {
                continue;
            }

            if line.has_bold_lead_in {
                let prev_ended = cluster
                    .last_line
                    .text
                    .trim()
                    .chars()
                    .last()
                    .is_some_and(|c| matches!(c, '.' | '。' | ':' | '：' | '!' | '！' | '?' | '？'));
                if prev_ended || gap > ((max_h as f64 * 0.25) as i32).max(3) {
                    continue;
                }
            }

            let is_wide_labeled_prose = !has_companion
                && !cluster.has_numeric_companion
                && cluster.box_rect.w >= 460
                && prev.w >= 460;
            if (cluster.has_companion || has_companion) && !is_wide_labeled_prose {
                if cluster.has_companion
                    && has_companion
                    && (cluster.has_numeric_companion || has_numeric_companion)
                {
                    continue;
                }
                if Self::is_standalone_record_end(&cluster.last_line.text) {
                    continue;
                }
                if cluster.lines.len() >= 2 {
                    continue;
                }
                if gap > ((max_h as f64 * 0.42) as i32).max(4) {
                    continue;
                }
            }

            if prev.w < 460 && Self::is_standalone_record_end(&cluster.last_line.text) {
                continue;
            }

            if gap > tight_limit {
                if !Self::is_prose_continuation(
                    &cluster.last_line.text,
                    prev,
                    &line.text,
                    line.box_rect,
                ) {
                    continue;
                }
            } else if (prev.w as f64) < (line.box_rect.w as f64) * 0.65
                && gap > (max_h as f64 * 0.25) as i32
            {
                continue;
            }

            let horiz_overlap =
                cluster.box_rect.right().min(line.box_rect.right()) - cluster.box_rect.x.max(line.box_rect.x);
            if horiz_overlap <= 0 {
                continue;
            }
            let align_tol = if cluster.has_companion || has_companion {
                (min_h * 2).max(26)
            } else {
                (min_h * 2).max(35)
            };
            let first_x = cluster.lines.first().map(|l| l.box_rect.x).unwrap_or(cluster.box_rect.x);
            let is_bullet_hanging_indent = cluster
                .lines
                .first()
                .is_some_and(|l| Self::starts_list_item(&l.text))
                && line.box_rect.x >= first_x
                && line.box_rect.x <= first_x + 48;
            let is_formula_denominator = cluster.last_line.text.contains('=')
                && Self::is_formula_or_fraction_line(&line.text)
                && line.text.chars().count() <= 16
                && line.box_rect.w <= 200;
            let left_aligned = (cluster.box_rect.x - line.box_rect.x).abs() <= align_tol
                || (prev.x - line.box_rect.x).abs() <= align_tol
                || is_bullet_hanging_indent
                || is_formula_denominator;
            let center_aligned = (cluster.box_rect.mid_x() - line.box_rect.mid_x()).abs() <= align_tol;
            if !left_aligned && !center_aligned {
                continue;
            }

            if let (Some(prev_bg), Some(cur_bg)) = (
                cluster.lines.last().and_then(|l| l.bg_hex.as_deref()),
                line.bg_hex.as_deref(),
            ) {
                let bg_delta = if cluster.lines.len() == 1
                    && (cluster.has_companion
                        || has_companion
                        || line.has_left_icon
                        || cluster.last_line.has_left_icon)
                {
                    10
                } else {
                    65
                };
                if !Self::colors_similar(prev_bg, cur_bg, bg_delta) {
                    continue;
                }
            }

            if gap < best_gap {
                best_gap = gap;
                best_index = Some(index);
            }
        }
        best_index
    }

    // Pairwise row tolerances are non-transitive and can panic in slice::sort_by.
    fn reading_order<T>(items: &mut [T], bounds: impl Fn(&T) -> NormalizedBox, max_drift: i32) {
        items.sort_by_key(|item| {
            let b = bounds(item);
            (b.y, b.x, b.h, b.w)
        });
        let mut start = 0;
        while start < items.len() {
            let anchor = bounds(&items[start]);
            let mut end = start + 1;
            while end < items.len() {
                let next = bounds(&items[end]);
                if next.y.saturating_sub(anchor.y) > max_drift.min(anchor.h.min(next.h) / 2) {
                    break;
                }
                end += 1;
            }
            items[start..end].sort_by_key(|item| bounds(item).x);
            start = end;
        }
    }

    fn stitch_inline_fragments(sorted: Vec<RawLine>) -> Vec<RawLine> {
        if sorted.len() < 2 {
            return sorted;
        }
        let mut result: Vec<RawLine> = Vec::with_capacity(sorted.len());
        for cur in sorted {
            let can_stitch = if let Some(last) = result.last() {
                if last.is_vertical
                    || cur.is_vertical
                    || last.angle_deg.abs() > 4.0
                    || cur.angle_deg.abs() > 4.0
                    || last.has_left_icon
                    || cur.has_left_icon
                    || last.is_code_identifier
                    || cur.is_code_identifier
                    || Self::is_numeric_or_symbolic(&last.text)
                    || Self::is_numeric_or_symbolic(&cur.text)
                {
                    false
                } else {
                    let fg_ok = match (
                        last.fg_hex.as_deref().and_then(Self::parse_hex_rgb),
                        cur.fg_hex.as_deref().and_then(Self::parse_hex_rgb),
                    ) {
                        (Some(a), Some(b)) => {
                            let l_a = 0.299 * a.0 as f64 + 0.587 * a.1 as f64 + 0.114 * a.2 as f64;
                            let l_b = 0.299 * b.0 as f64 + 0.587 * b.1 as f64 + 0.114 * b.2 as f64;
                            (l_a - l_b).abs() < 40.0
                        }
                        _ => true,
                    };
                    let min_h = last.box_rect.h.min(cur.box_rect.h).max(1);
                    let v_overlap =
                        last.box_rect.bottom().min(cur.box_rect.bottom()) - last.box_rect.y.max(cur.box_rect.y);
                    let h_gap = cur.box_rect.x - last.box_rect.right();
                    let same_row = (v_overlap as f64) / (min_h as f64) >= 0.55;
                    let tight_gap =
                        h_gap >= -min_h && h_gap <= ((min_h as f64 * 0.45) as i32).max(10);
                    let bg_ok = match (last.bg_hex.as_deref(), cur.bg_hex.as_deref()) {
                        (Some(a), Some(b)) => Self::colors_similar(a, b, 45),
                        _ => true,
                    };
                    let both_short_headers = last.box_rect.w < 160
                        && cur.box_rect.w < 160
                        && last.text.chars().next().is_some_and(char::is_uppercase)
                        && cur.text.chars().next().is_some_and(char::is_uppercase)
                        && !last.text.contains('=');
                    let first_cur = cur.text.chars().next();
                    let continuation_cue = first_cur
                        .is_some_and(|c| c.is_lowercase() || matches!(c, ',' | ';' | '.' | ')'))
                        || last.text.contains('=')
                        || last.text.contains('+')
                        || (last.box_rect.w + cur.box_rect.w >= 450
                            && h_gap <= ((min_h as f64 * 0.25) as i32).max(6));
                    same_row && tight_gap && bg_ok && fg_ok && !both_short_headers && continuation_cue
                }
            } else {
                false
            };

            if can_stitch {
                let last = result.last_mut().expect("last exists");
                let no_space = cur
                    .text
                    .chars()
                    .next()
                    .is_some_and(|c| matches!(c, ',' | ';' | '.' | ')'));
                let sep = if no_space { "" } else { " " };
                last.box_rect = last.box_rect.union(cur.box_rect);
                if last.styled_text.is_some() || cur.styled_text.is_some() {
                    let ls = last.styled_text.as_deref().unwrap_or(&last.text);
                    let cs = cur.styled_text.as_deref().unwrap_or(&cur.text);
                    last.styled_text = Some(format!("{ls}{sep}{cs}"));
                }
                last.text = format!("{}{sep}{}", last.text, cur.text);
                if let (Some(p1), Some(p2)) = (last.font_pt, cur.font_pt) {
                    last.font_pt = Some(p1.min(p2));
                }
                if let (Some(c1), Some(c2)) = (last.clearance, cur.clearance) {
                    last.clearance = Some(c1.union(c2));
                }
            } else {
                result.push(cur);
            }
        }
        result
    }

    fn is_standalone_record_end(text: &str) -> bool {
        let trimmed = text.trim();
        let Some(last) = trimmed.chars().last() else {
            return false;
        };
        if matches!(
            last,
            ']' | ')' | '.' | '。' | ';' | '；' | ':' | '：' | '!' | '！' | '?' | '？'
        ) {
            return true;
        }
        let chars: Vec<char> = trimmed.chars().collect();
        if chars.len() >= 4 {
            let tail: String = chars[chars.len() - 4..].iter().collect();
            if tail.chars().all(|c| c.is_ascii_digit()) {
                if let Ok(year) = tail.parse::<i32>() {
                    if (1900..=2099).contains(&year) {
                        return true;
                    }
                }
            }
        }
        false
    }

    fn median_hex(hexes: &[&str]) -> Option<String> {
        let rgbs: Vec<(u8, u8, u8)> = hexes.iter().filter_map(|h| Self::parse_hex_rgb(h)).collect();
        if rgbs.is_empty() {
            return None;
        }
        if rgbs.len() == 1 {
            let c = rgbs[0];
            return Some(format!("#{:02X}{:02X}{:02X}", c.0, c.1, c.2));
        }
        let mut rs: Vec<u8> = rgbs.iter().map(|c| c.0).collect();
        let mut gs: Vec<u8> = rgbs.iter().map(|c| c.1).collect();
        let mut bs: Vec<u8> = rgbs.iter().map(|c| c.2).collect();
        rs.sort_unstable();
        gs.sort_unstable();
        bs.sort_unstable();
        let mid = rgbs.len() / 2;
        Some(format!("#{:02X}{:02X}{:02X}", rs[mid], gs[mid], bs[mid]))
    }

    fn is_prose_continuation(
        prev_text: &str,
        prev_box: NormalizedBox,
        next_text: &str,
        next_box: NormalizedBox,
    ) -> bool {
        let Some(last_char) = prev_text.trim().chars().last() else {
            return false;
        };
        let Some(first_char) = next_text.trim().chars().next() else {
            return false;
        };
        if matches!(
            last_char,
            '.' | '!' | '?' | '。' | '！' | '？' | ':' | '：' | ';' | '；'
        ) {
            return false;
        }
        let starts_continuation =
            first_char.is_lowercase() || matches!(first_char, ',' | ')' | ']' | '，' | '）');
        let full_width_wrap =
            prev_box.w >= 450 && (prev_box.w as f64) >= (next_box.w as f64) * 0.85;
        starts_continuation || full_width_wrap
    }

    fn join_lines(lines: &[&str]) -> String {
        let Some(&first) = lines.first() else {
            return String::new();
        };
        let mut joined = first.to_string();
        for &next in &lines[1..] {
            if next.is_empty() {
                continue;
            }
            if joined.ends_with('-') {
                let before_hyphen = joined.chars().rev().nth(1);
                let next_first = next.chars().next();
                if let (Some(bh), Some(nf)) = (before_hyphen, next_first) {
                    if bh.is_ascii_alphabetic() && nf.is_lowercase() {
                        joined.pop();
                        joined.push_str(next);
                        continue;
                    }
                }
            }
            if let (Some(prev_last), Some(next_first)) =
                (joined.chars().last(), next.chars().next())
            {
                if Self::is_cjk(prev_last) && Self::is_cjk(next_first) {
                    joined.push_str(next);
                    continue;
                }
            }
            joined.push(' ');
            joined.push_str(next);
        }
        joined
    }

    fn is_cjk(ch: char) -> bool {
        let v = ch as u32;
        (0x4E00..=0x9FFF).contains(&v)
            || (0x3040..=0x30FF).contains(&v)
            || (0xAC00..=0xD7AF).contains(&v)
    }

    pub fn colors_similar(a_hex: &str, b_hex: &str, max_channel_delta: i32) -> bool {
        let (Some(a), Some(b)) = (Self::parse_hex_rgb(a_hex), Self::parse_hex_rgb(b_hex)) else {
            return true;
        };
        (a.0 as i32 - b.0 as i32).abs() <= max_channel_delta
            && (a.1 as i32 - b.1 as i32).abs() <= max_channel_delta
            && (a.2 as i32 - b.2 as i32).abs() <= max_channel_delta
    }

    pub fn parse_hex_rgb(hex: &str) -> Option<(u8, u8, u8)> {
        let cleaned = hex.trim_matches('#');
        if cleaned.len() != 6 {
            return None;
        }
        let value = u32::from_str_radix(cleaned, 16).ok()?;
        Some((
            ((value >> 16) & 0xFF) as u8,
            ((value >> 8) & 0xFF) as u8,
            (value & 0xFF) as u8,
        ))
    }
}

#[derive(Debug, Clone, PartialEq)]
pub struct SolvedBlock {
    pub block: LayoutTextBlock,
    pub frame: Rect,
    pub erase_frame: Rect,
    pub font_size: f64,
    pub line_spacing: f64,
    pub tracking: f64,
    pub center_vertically: bool,
    pub angle_deg: f64,
}

/// Solves concrete point rects, erase patches, balanced spacing, and harmonized font sizes inside a 1:1 canvas.
pub struct RegionLayoutSolver;

impl RegionLayoutSolver {
    pub fn is_clean_document_page(document: &RegionTranslationDocument, canvas_size: Size) -> bool {
        if document.bg_uniformity.unwrap_or(0.0) < 0.70
            || document.blocks.len() < 3
            || canvas_size.width <= 4.0
            || canvas_size.height <= 4.0
        {
            return false;
        }
        if document.blocks.iter().any(|b| {
            b.is_vertical
                || b.angle_deg.abs() > 4.0
                || b.has_left_icon
                || b.is_code_identifier
                || RegionBlockMerger::is_pure_math_or_numeric(&b.source)
                || b.role == BlockRole::Button
                || b.role == BlockRole::Badge
                || b.source.ends_with("...")
                || b.source.ends_with('…')
        }) {
            return false;
        }
        if let Some(canvas_bg) = document.canvas_bg_hex.as_deref() {
            if document.blocks.iter().all(|b| b.lines == 1)
                && document.blocks.iter().any(|b| {
                    b.bg_hex
                        .as_deref()
                        .is_some_and(|bg| !RegionBlockMerger::colors_similar(bg, canvas_bg, 10))
                })
            {
                return false;
            }
        }
        let rects: Vec<Rect> = document
            .blocks
            .iter()
            .map(|b| b.box_rect.rect(canvas_size))
            .collect();
        for i in 0..rects.len() {
            for j in (i + 1)..rects.len() {
                let a = rects[i];
                let b = rects[j];
                let min_h = a.height.min(b.height).max(1.0);
                let v_overlap = a.max_y().min(b.max_y()) - a.min_y().max(b.min_y());
                let h_overlap = a.max_x().min(b.max_x()) - a.min_x().max(b.min_x());
                if v_overlap / min_h >= 0.45 && h_overlap <= 0.0 {
                    let a_frac = RegionBlockMerger::is_formula_or_fraction_line(&document.blocks[i].source);
                    let b_frac = RegionBlockMerger::is_formula_or_fraction_line(&document.blocks[j].source);
                    if (a_frac || b_frac)
                        && (document.blocks[i].box_rect.w <= 150 || document.blocks[j].box_rect.w <= 150)
                    {
                        continue;
                    }
                    return false;
                }
            }
        }
        let wide_count = document
            .blocks
            .iter()
            .filter(|b| b.box_rect.w >= 380 || b.lines >= 2)
            .count();
        (wide_count as f64) / (document.blocks.len() as f64) >= 0.60
    }

    pub fn solve(document: &RegionTranslationDocument, canvas_size: Size) -> Vec<SolvedBlock> {
        if canvas_size.width <= 4.0 || canvas_size.height <= 4.0 || document.blocks.is_empty() {
            return Vec::new();
        }
        let clean_doc_mode = Self::is_clean_document_page(document, canvas_size);
        let base_frames: Vec<Rect> = document
            .blocks
            .iter()
            .map(|b| Self::clamped(b.box_rect.rect(canvas_size), canvas_size))
            .collect();
        let clear_rects: Vec<Option<Rect>> = document
            .blocks
            .iter()
            .map(|b| b.clearance.map(|c| Self::clamped(c.rect(canvas_size), canvas_size)))
            .collect();

        let raw_line_heights: Vec<f64> = document
            .blocks
            .iter()
            .zip(base_frames.iter())
            .map(|(block, rect)| {
                let denom = block.lines.max(1) as f64;
                if block.is_vertical {
                    rect.width / denom
                } else {
                    rect.height / denom
                }
            })
            .collect();
        let raw_sizes: Vec<f64> = document
            .blocks
            .iter()
            .zip(raw_line_heights.iter())
            .map(|(block, &line_h)| {
                if let Some(measured) = block.font_pt {
                    if (8.5..=48.0).contains(&measured) {
                        return measured;
                    }
                }
                (line_h * 0.72).clamp(9.5, 34.0)
            })
            .collect();

        let mut clustered_sizes = raw_sizes.clone();
        let mut harmonized_blocks = document.blocks.clone();
        let role_tiers: [&[BlockRole]; 4] = [
            &[BlockRole::Heading],
            &[BlockRole::Body],
            &[BlockRole::Caption],
            &[BlockRole::Badge, BlockRole::Button],
        ];

        for tier in role_tiers {
            let mut tier_indices: Vec<usize> = (0..document.blocks.len())
                .filter(|&idx| tier.contains(&document.blocks[idx].role))
                .collect();
            tier_indices.sort_by(|&a, &b| raw_sizes[a].total_cmp(&raw_sizes[b]));

            let mut cluster: Vec<usize> = Vec::new();
            let mut anchor_size = 0.0_f64;
            let flush_cluster = |cluster: &mut Vec<usize>, clustered_sizes: &mut [f64]| {
                if cluster.is_empty() {
                    return;
                }
                let mut sorted_cluster: Vec<f64> = cluster.iter().map(|&idx| raw_sizes[idx]).collect();
                sorted_cluster.sort_by(f64::total_cmp);
                let median = sorted_cluster[sorted_cluster.len() / 2];
                let snapped = (median * 2.0).round() / 2.0;
                for &idx in cluster.iter() {
                    clustered_sizes[idx] = snapped;
                }
                cluster.clear();
            };

            for &idx in &tier_indices {
                let size = raw_sizes[idx];
                if cluster.is_empty() {
                    cluster.push(idx);
                    anchor_size = size;
                } else if size <= anchor_size * 1.18 + 0.8 {
                    cluster.push(idx);
                } else {
                    flush_cluster(&mut cluster, &mut clustered_sizes);
                    cluster.push(idx);
                    anchor_size = size;
                }
            }
            flush_cluster(&mut cluster, &mut clustered_sizes);

            let rgb_pairs: Vec<(usize, (u8, u8, u8))> = tier_indices
                .iter()
                .filter_map(|&idx| {
                    document.blocks[idx]
                        .fg_hex
                        .as_deref()
                        .and_then(RegionBlockMerger::parse_hex_rgb)
                        .map(|rgb| (idx, rgb))
                })
                .collect();
            let mut visited_ink = HashSet::new();
            for i in 0..rgb_pairs.len() {
                if visited_ink.contains(&i) {
                    continue;
                }
                let anchor = rgb_pairs[i].1;
                let mut group = vec![i];
                visited_ink.insert(i);
                for (j, &(_, cand)) in rgb_pairs.iter().enumerate() {
                    if visited_ink.contains(&j) {
                        continue;
                    }
                    let delta = (anchor.0 as i32 - cand.0 as i32)
                        .abs()
                        .max((anchor.1 as i32 - cand.1 as i32).abs())
                        .max((anchor.2 as i32 - cand.2 as i32).abs());
                    if delta <= 45 {
                        group.push(j);
                        visited_ink.insert(j);
                    }
                }
                if group.len() > 1 {
                    let mut rs: Vec<u8> = group.iter().map(|&g| rgb_pairs[g].1 .0).collect();
                    let mut gs: Vec<u8> = group.iter().map(|&g| rgb_pairs[g].1 .1).collect();
                    let mut bs: Vec<u8> = group.iter().map(|&g| rgb_pairs[g].1 .2).collect();
                    rs.sort_unstable();
                    gs.sort_unstable();
                    bs.sort_unstable();
                    let mid = group.len() / 2;
                    let snapped_hex = format!("#{:02X}{:02X}{:02X}", rs[mid], gs[mid], bs[mid]);
                    for g in group {
                        harmonized_blocks[rgb_pairs[g].0].fg_hex = Some(snapped_hex.clone());
                    }
                }
            }
        }

        // Column harmonization
        let body_indices: Vec<usize> = (0..harmonized_blocks.len())
            .filter(|&i| harmonized_blocks[i].role == BlockRole::Body)
            .collect();
        let mut visited_body = HashSet::new();
        for &i in &body_indices {
            if visited_body.contains(&i) {
                continue;
            }
            let col_group: Vec<usize> = body_indices
                .iter()
                .copied()
                .filter(|&j| {
                    (base_frames[i].min_x() - base_frames[j].min_x()).abs() <= 10.0
                        && clustered_sizes[i].max(clustered_sizes[j])
                            <= clustered_sizes[i].min(clustered_sizes[j]) * 1.25 + 0.5
                })
                .collect();
            for &j in &col_group {
                visited_body.insert(j);
            }
            if col_group.len() > 1 {
                let mut col_sizes: Vec<f64> =
                    col_group.iter().map(|&j| clustered_sizes[j]).collect();
                col_sizes.sort_by(f64::total_cmp);
                let col_median = col_sizes[col_sizes.len() / 2];
                for &j in &col_group {
                    clustered_sizes[j] = col_median;
                }
            }
        }

        // Same-row harmonization
        let mut visited_row = HashSet::new();
        for i in 0..harmonized_blocks.len() {
            if visited_row.contains(&i) {
                continue;
            }
            let row_group: Vec<usize> = (0..harmonized_blocks.len())
                .filter(|&j| {
                    if harmonized_blocks[i].role != harmonized_blocks[j].role {
                        return false;
                    }
                    let min_h = base_frames[i].height.min(base_frames[j].height).max(1.0);
                    let v_overlap = base_frames[i].max_y().min(base_frames[j].max_y())
                        - base_frames[i].min_y().max(base_frames[j].min_y());
                    v_overlap / min_h >= 0.45
                        && clustered_sizes[i].max(clustered_sizes[j])
                            <= clustered_sizes[i].min(clustered_sizes[j]) * 1.22 + 0.5
                })
                .collect();
            for &j in &row_group {
                visited_row.insert(j);
            }
            if row_group.len() > 1 {
                let mut row_sizes: Vec<f64> =
                    row_group.iter().map(|&j| clustered_sizes[j]).collect();
                row_sizes.sort_by(f64::total_cmp);
                let row_median = row_sizes[row_sizes.len() / 2];
                for &j in &row_group {
                    clustered_sizes[j] = row_median;
                }
            }
        }

        if clean_doc_mode {
            let mut weighted_body: Vec<f64> = Vec::new();
            for (idx, b) in harmonized_blocks.iter().enumerate() {
                if b.role == BlockRole::Body {
                    let rep = (b.source.chars().count() / 15).clamp(1, 8);
                    for _ in 0..rep {
                        weighted_body.push(clustered_sizes[idx]);
                    }
                }
            }
            if !weighted_body.is_empty() {
                weighted_body.sort_by(f64::total_cmp);
                let global_body_pt = (weighted_body[weighted_body.len() / 2] * 2.0).round() / 2.0;
                for idx in 0..harmonized_blocks.len() {
                    let role = harmonized_blocks[idx].role;
                    let weight = harmonized_blocks[idx].weight;
                    if role == BlockRole::Body {
                        clustered_sizes[idx] = global_body_pt;
                    } else if role == BlockRole::Caption
                        && (RegionBlockMerger::is_formula_or_fraction_line(
                            &harmonized_blocks[idx].source,
                        ) || raw_sizes[idx] >= global_body_pt * 0.78)
                    {
                        harmonized_blocks[idx].role = BlockRole::Body;
                        clustered_sizes[idx] = global_body_pt;
                    } else if role == BlockRole::Heading {
                        let bump = if weight == FontWeight::Bold { 1.0 } else { 0.5 };
                        clustered_sizes[idx] = clustered_sizes[idx].max(global_body_pt + bump);
                    }
                }
            }
            return Self::solve_clean_document_reflow(
                &harmonized_blocks,
                &base_frames,
                &clustered_sizes,
                canvas_size,
            );
        }

        struct MutableSolve {
            block: LayoutTextBlock,
            frame: Rect,
            _min_bound_x: f64,
            _max_bound_x: f64,
            _min_bound_y: f64,
            max_bound_y: f64,
            font_size: f64,
            line_spacing: f64,
            tracking: f64,
            center_vertically: bool,
            pill_pad: f64,
            angle_deg: f64,
            custom_erase_frame: Option<Rect>,
        }

        let mut working: Vec<MutableSolve> = Vec::with_capacity(harmonized_blocks.len());
        for (index, block) in harmonized_blocks.iter().enumerate() {
            let orig = base_frames[index];
            let clear = clear_rects[index];
            let line_count = block.lines.max(1);
            let floor_pt = if raw_sizes[index] < 10.5 { 7.5 } else { 10.0 };
            let mut font_size = clustered_sizes[index].clamp(floor_pt, 34.0);

            let raw_angle = if block.angle_deg.abs() > 4.0 {
                block.angle_deg
            } else if block.is_vertical {
                -90.0
            } else {
                0.0
            };
            let mut effective_angle = raw_angle;
            while effective_angle <= -180.0 {
                effective_angle += 360.0;
            }
            while effective_angle > 180.0 {
                effective_angle -= 360.0;
            }

            if effective_angle.abs() > 4.0 {
                let true_w = block.oriented_width_pt.unwrap_or(if block.is_vertical {
                    orig.height
                } else {
                    orig.width
                });
                let true_h = block.oriented_height_pt.unwrap_or(if block.is_vertical {
                    orig.width
                } else {
                    orig.height
                });
                let mut o_font = block
                    .font_pt
                    .map(|p| p.clamp(7.5, 34.0))
                    .unwrap_or_else(|| font_size.min((true_h * 0.72).max(7.5)));
                let text_em = Self::estimated_em_length(&block.translation).max(1.0);
                let is_vert = effective_angle.abs() >= 75.0 && effective_angle.abs() <= 105.0;

                let run_len = if is_vert {
                    let max_run = true_w.max(canvas_size.height - 6.0);
                    let max_run_font = (max_run / (text_em * 1.08)).max(7.5);
                    o_font = o_font.min(max_run_font);
                    max_run.min(true_w.max((text_em * o_font * 1.08).ceil() + 4.0))
                } else {
                    let max_run_w = (true_w * 1.32).max(true_w + 18.0);
                    let needed_run_w = (text_em * o_font * 1.05).ceil() + 4.0;
                    if needed_run_w > max_run_w {
                        o_font = (o_font * (max_run_w / needed_run_w)).max(7.0);
                    }
                    true_w.max(max_run_w.min((text_em * o_font * 1.05).ceil() + 4.0))
                };
                let cross_len = true_h.max((o_font * if is_vert { 1.32 } else { 1.28 }).ceil());
                let frame = Rect::new(
                    orig.mid_x() - run_len / 2.0,
                    orig.mid_y() - cross_len / 2.0,
                    run_len,
                    cross_len,
                );
                let erase = Rect::new(
                    orig.mid_x() - (true_w + 3.0) / 2.0,
                    orig.mid_y() - (true_h + 2.5) / 2.0,
                    true_w + 3.0,
                    true_h + 2.5,
                );
                working.push(MutableSolve {
                    block: block.clone(),
                    frame,
                    _min_bound_x: frame.min_x(),
                    _max_bound_x: frame.max_x(),
                    _min_bound_y: frame.min_y(),
                    max_bound_y: frame.max_y(),
                    font_size: o_font,
                    line_spacing: 0.0,
                    tracking: 0.0,
                    center_vertically: true,
                    pill_pad: 2.0,
                    angle_deg: effective_angle,
                    custom_erase_frame: Some(erase),
                });
                continue;
            }

            let same_row_neighbors: Vec<Rect> = base_frames
                .iter()
                .enumerate()
                .filter_map(|(other_idx, &other)| {
                    if other_idx == index {
                        return None;
                    }
                    let overlap_y = orig.max_y().min(other.max_y()) - orig.min_y().max(other.min_y());
                    (overlap_y > 2.0).then_some(other)
                })
                .collect();
            let raw_min_x = same_row_neighbors
                .iter()
                .filter(|other| other.max_x() <= orig.min_x() + 2.0)
                .map(|other| other.max_x() + 6.0)
                .fold(f64::NEG_INFINITY, f64::max);
            let raw_min_x = if raw_min_x.is_finite() { raw_min_x } else { 4.0 };
            let raw_max_x = same_row_neighbors
                .iter()
                .filter(|other| other.min_x() >= orig.max_x() - 2.0)
                .map(|other| other.min_x() - 6.0)
                .fold(f64::INFINITY, f64::min);
            let raw_max_x = if raw_max_x.is_finite() {
                raw_max_x
            } else {
                orig.max_x().max(canvas_size.width - 4.0)
            };

            let min_bound_x = orig
                .min_x()
                .min(raw_min_x.max(clear.map(|c| c.min_x()).unwrap_or(4.0)));
            let max_bound_x = orig.max_x().max(raw_max_x.min(
                clear
                    .map(|c| c.max_x())
                    .unwrap_or_else(|| orig.max_x().max(canvas_size.width - 4.0)),
            ));

            let same_col_neighbors: Vec<Rect> = base_frames
                .iter()
                .enumerate()
                .filter_map(|(other_idx, &other)| {
                    if other_idx == index {
                        return None;
                    }
                    let overlap_x = orig.max_x().min(other.max_x()) - orig.min_x().max(other.min_x());
                    let min_w = orig.width.min(other.width).max(1.0);
                    let min_h = orig.height.min(other.height).max(1.0);
                    (overlap_x > min_w * 0.20 && (other.mid_y() - orig.mid_y()).abs() > min_h * 0.45)
                        .then_some(other)
                })
                .collect();
            let raw_min_y = same_col_neighbors
                .iter()
                .filter(|other| other.mid_y() < orig.mid_y())
                .map(|other| {
                    if other.max_y() <= orig.min_y() {
                        other.max_y() + 1.5
                    } else {
                        orig.min_y()
                    }
                })
                .fold(f64::NEG_INFINITY, f64::max);
            let raw_min_y = if raw_min_y.is_finite() { raw_min_y } else { 1.0 };
            let raw_max_y = same_col_neighbors
                .iter()
                .filter(|other| other.mid_y() > orig.mid_y())
                .map(|other| {
                    if other.min_y() >= orig.max_y() {
                        other.min_y() - 1.5
                    } else {
                        orig.max_y()
                    }
                })
                .fold(f64::INFINITY, f64::min);
            let raw_max_y = if raw_max_y.is_finite() {
                raw_max_y
            } else {
                orig.max_y().max(canvas_size.height - 1.0)
            };

            let min_bound_y = orig
                .min_y()
                .min(raw_min_y.max(clear.map(|c| c.min_y()).unwrap_or(1.0)));
            let max_bound_y = orig.max_y().max(raw_max_y.min(
                clear
                    .map(|c| c.max_y())
                    .unwrap_or_else(|| orig.max_y().max(canvas_size.height - 1.0)),
            ));

            let pill_pad = if block.role == BlockRole::Button || block.role == BlockRole::Badge {
                12.0
            } else {
                4.0
            };
            let needed_width =
                Self::estimated_em_length(&block.translation) * font_size + pill_pad + 8.0;

            let mut x = orig.min_x();
            let mut w = orig.width;

            if line_count == 1 {
                match block.align {
                    TextAlign::Leading => {
                        let avail_w = orig.width.max(max_bound_x - orig.min_x());
                        if needed_width > orig.width {
                            w = avail_w.min(needed_width);
                        }
                    }
                    TextAlign::Trailing => {
                        let right_anchor = orig.max_x();
                        let avail_w = orig.width.max(right_anchor - min_bound_x);
                        if needed_width > orig.width {
                            w = avail_w.min(needed_width);
                        }
                        x = min_bound_x.max(right_anchor - w);
                    }
                    TextAlign::Center => {
                        let half_span = (orig.mid_x() - min_bound_x).min(max_bound_x - orig.mid_x());
                        let avail_w = orig.width.max(half_span * 2.0);
                        if needed_width > orig.width {
                            w = avail_w.min(needed_width);
                        }
                        x = min_bound_x.max((max_bound_x - w).min(orig.mid_x() - w / 2.0));
                    }
                }
            } else {
                match block.align {
                    TextAlign::Leading => {
                        let avail_w = orig.width.max(max_bound_x - orig.min_x());
                        w = avail_w.min(orig.width + 6.0);
                    }
                    TextAlign::Trailing => {
                        let right_anchor = orig.max_x();
                        let avail_w = orig.width.max(right_anchor - min_bound_x);
                        w = avail_w.min(orig.width + 6.0);
                        x = min_bound_x.max(right_anchor - w);
                    }
                    TextAlign::Center => {
                        let half_span = (orig.mid_x() - min_bound_x).min(max_bound_x - orig.mid_x());
                        let avail_w = orig.width.max(half_span * 2.0);
                        w = avail_w.min(orig.width + 10.0);
                        x = min_bound_x.max((max_bound_x - w).min(orig.mid_x() - w / 2.0));
                    }
                }
            }

            let min_line_height = (font_size * 1.38).ceil();
            let mut h: f64;
            let mut y: f64;
            let mut line_spacing = if line_count > 1 { 3.5 } else { 0.0 };
            let mut tracking = 0.0;
            let mut center_vertically = line_count == 1;

            if line_count == 1 {
                let avail_h = orig.height.max(max_bound_y - min_bound_y);
                if avail_h < (font_size * 1.24).ceil() {
                    font_size = font_size.min(avail_h / 1.20).max(7.5);
                }
                let line_mult = if avail_h < 14.0 { 1.22 } else { 1.40 };
                let mut desired_h = orig.height.max((font_size * line_mult).ceil());
                h = avail_h.min(desired_h);
                y = min_bound_y.max((max_bound_y - h).min(orig.mid_y() - h / 2.0));

                if needed_width > w * 1.04 {
                    let ratio = (w / needed_width).max(0.70);
                    font_size = (font_size * ratio).max(7.5);
                    desired_h = orig.height.max((font_size * line_mult).ceil());
                    h = avail_h.min(desired_h);
                    y = min_bound_y.max((max_bound_y - h).min(orig.mid_y() - h / 2.0));
                }
            } else {
                y = orig.min_y();
                let avail_down_h = orig.height.max(max_bound_y - orig.min_y());
                let desired_h = orig.height.max(min_line_height * line_count as f64);
                h = avail_down_h.min(desired_h);

                let text_em = Self::estimated_em_length(&block.translation);
                let est_lines =
                    ((text_em * 1.02) / ((w - pill_pad) / font_size.max(1.0)).max(1.0)).ceil();
                let max_lines_fit = (h / (font_size * 1.24).max(10.5)).floor().max(1.0);
                if est_lines > max_lines_fit {
                    let capacity = ((w - pill_pad) * h / 1.32).max(1.0);
                    let needed_area = (text_em * 1.02).max(1.0) * font_size * font_size;
                    if needed_area > capacity {
                        let ratio = (capacity / needed_area).sqrt();
                        font_size = (font_size * ratio.max(0.70)).max(9.0);
                        h = avail_down_h
                            .min(orig.height.max((font_size * 1.36).ceil() * line_count as f64));
                    }
                } else if est_lines < line_count as f64
                    && !same_row_neighbors
                        .iter()
                        .any(|r| r.height >= orig.height * 0.5)
                {
                    let density_ratio = est_lines / line_count as f64;
                    tracking = ((1.0 - density_ratio) * 1.6).clamp(0.25, 0.80);
                    let wrapped_with_tracking = ((text_em * font_size)
                        / (w - pill_pad - tracking * 4.0).max(1.0))
                    .ceil()
                    .max(1.0);
                    let wrapped_lines = (line_count as f64).min(est_lines.max(wrapped_with_tracking));
                    let base_glyph_height = wrapped_lines * font_size * 1.18;
                    let spare_vertical = (orig.height - base_glyph_height).max(0.0);
                    if wrapped_lines > 1.0 {
                        line_spacing = (spare_vertical / (wrapped_lines - 1.0)).clamp(3.5, 10.0);
                    }
                    let rendered_height =
                        base_glyph_height + (wrapped_lines - 1.0).max(0.0) * line_spacing;
                    center_vertically = rendered_height < orig.height - 2.0;
                }
            }

            let frame = Self::clamped(Rect::new(x, y, w, h), canvas_size);
            working.push(MutableSolve {
                block: block.clone(),
                frame,
                _min_bound_x: min_bound_x,
                _max_bound_x: max_bound_x,
                _min_bound_y: min_bound_y,
                max_bound_y,
                font_size,
                line_spacing,
                tracking,
                center_vertically,
                pill_pad,
                angle_deg: 0.0,
                custom_erase_frame: None,
            });
        }

        // Align multi-line same-row header groups to a level horizontal band.
        let mut visited_headers = HashSet::new();
        for i in 0..working.len() {
            if visited_headers.contains(&i) || working[i].block.lines < 2 {
                continue;
            }
            let group: Vec<usize> = (0..working.len())
                .filter(|&j| {
                    if working[j].block.lines < 2 {
                        return false;
                    }
                    let a = base_frames[i];
                    let b = base_frames[j];
                    let min_h = a.height.min(b.height).max(1.0);
                    let v_overlap = a.max_y().min(b.max_y()) - a.min_y().max(b.min_y());
                    let h_overlap = a.max_x().min(b.max_x()) - a.min_x().max(b.min_x());
                    v_overlap / min_h >= 0.50 && (i == j || h_overlap <= 0.0)
                })
                .collect();
            for &j in &group {
                visited_headers.insert(j);
            }
            if group.len() > 1 {
                let row_top = group
                    .iter()
                    .map(|&idx| base_frames[idx].min_y())
                    .fold(f64::INFINITY, f64::min);
                let row_bottom_orig = group
                    .iter()
                    .map(|&idx| base_frames[idx].max_y())
                    .fold(f64::NEG_INFINITY, f64::max);
                let row_max_bound_y = group
                    .iter()
                    .map(|&idx| working[idx].max_bound_y)
                    .fold(f64::INFINITY, f64::min);
                let target_h = (row_max_bound_y - row_top)
                    .min(row_bottom_orig - row_top)
                    .max(4.0);
                for &j in &group {
                    let h = base_frames[j].height.max(target_h);
                    working[j].frame = Self::clamped(
                        Rect::new(working[j].frame.min_x(), row_top, working[j].frame.width, h),
                        canvas_size,
                    );
                    let text_em = Self::estimated_em_length(&working[j].block.translation);
                    let lines_est = ((text_em * 1.05)
                        / ((working[j].frame.width - working[j].pill_pad)
                            / working[j].font_size.max(1.0))
                        .max(1.0))
                    .ceil();
                    let est_h = lines_est * working[j].font_size * 1.25;
                    working[j].center_vertically = est_h < working[j].frame.height - 1.0;
                }
            }
        }

        // Strict post-solve 2D non-overlap pass.
        for i in 0..working.len() {
            if working[i].angle_deg.abs() > 4.0 {
                continue;
            }
            for j in (i + 1)..working.len() {
                if working[j].angle_deg.abs() > 4.0 {
                    continue;
                }
                let orig_i = base_frames[i];
                let orig_j = base_frames[j];
                let inter = orig_i.intersection(orig_j);
                let minor_pad_overlap = inter.is_some_and(|it| {
                    it.height / orig_i.height.min(orig_j.height).max(1.0) < 0.35
                        && (orig_i.mid_y() - orig_j.mid_y()).abs()
                            > orig_i.height.min(orig_j.height) * 0.55
                });
                if orig_i.intersects(orig_j) && !minor_pad_overlap {
                    continue;
                }
                let f_i = working[i].frame;
                let f_j = working[j].frame;
                if !f_i.intersects(f_j) {
                    continue;
                }

                let gap_h = (orig_j.min_x() - orig_i.max_x()).max(orig_i.min_x() - orig_j.max_x());
                let gap_v = (orig_j.min_y() - orig_i.max_y()).max(orig_i.min_y() - orig_j.max_y());
                let gutter = 2.0;

                if gap_h >= 0.0
                    && ((orig_i.max_y() > orig_j.min_y() && orig_j.max_y() > orig_i.min_y())
                        || gap_h >= gap_v)
                {
                    let (left_idx, right_idx) = if orig_i.max_x() <= orig_j.min_x() {
                        (i, j)
                    } else {
                        (j, i)
                    };
                    let orig_left = base_frames[left_idx];
                    let orig_right = base_frames[right_idx];
                    let split = (orig_left.max_x() + orig_right.min_x()) / 2.0;
                    let max_left_right = orig_left.max_x().max(split - gutter / 2.0);
                    let min_right_left = orig_right.min_x().min(split + gutter / 2.0);

                    if working[left_idx].frame.max_x() > max_left_right {
                        let new_w = (max_left_right - working[left_idx].frame.min_x()).max(16.0);
                        let old_w = working[left_idx].frame.width;
                        working[left_idx].frame.width = new_w;
                        if new_w < old_w && working[left_idx].block.lines == 1 {
                            working[left_idx].font_size = (working[left_idx].font_size
                                * (new_w / old_w).max(0.75))
                            .max(9.0);
                        }
                    }
                    if working[right_idx].frame.min_x() < min_right_left {
                        let old_right = working[right_idx].frame.max_x();
                        let old_w = working[right_idx].frame.width;
                        let new_x = min_right_left;
                        let new_w = (old_right - new_x).max(16.0);
                        working[right_idx].frame.x = new_x;
                        working[right_idx].frame.width = new_w;
                        if new_w < old_w && working[right_idx].block.lines == 1 {
                            working[right_idx].font_size = (working[right_idx].font_size
                                * (new_w / old_w).max(0.75))
                            .max(9.0);
                        }
                    }
                } else if gap_v >= 0.0 || minor_pad_overlap {
                    let (top_idx, bot_idx) = if orig_i.mid_y() <= orig_j.mid_y() {
                        (i, j)
                    } else {
                        (j, i)
                    };
                    let orig_top = base_frames[top_idx];
                    let orig_bot = base_frames[bot_idx];
                    let v_gutter = if gap_v >= 0.0 {
                        (gap_v * 0.4).clamp(0.25, 2.0)
                    } else {
                        0.25
                    };
                    let boundary = (orig_top.max_y() - 2.0)
                        .max((orig_top.max_y() + orig_bot.min_y()) / 2.0)
                        .min((orig_top.mid_y() + 2.0).max(orig_bot.min_y() - v_gutter * 0.5));
                    if working[top_idx].frame.max_y() > boundary {
                        let new_h = (boundary - working[top_idx].frame.min_y()).max(6.0);
                        working[top_idx].frame.height = new_h;
                        if new_h < working[top_idx].font_size * 1.18 {
                            working[top_idx].font_size = (new_h / 1.18).max(7.5);
                        }
                    }
                    if working[bot_idx].frame.min_y() < boundary + v_gutter {
                        let shift = (boundary + v_gutter) - working[bot_idx].frame.min_y();
                        working[bot_idx].frame.y += shift;
                        let new_h = (working[bot_idx].frame.height - shift).max(6.0);
                        working[bot_idx].frame.height = new_h;
                        if new_h < working[bot_idx].font_size * 1.18 {
                            working[bot_idx].font_size = (new_h / 1.18).max(7.5);
                        }
                    }
                }
            }
        }

        working
            .iter()
            .enumerate()
            .map(|(idx, item)| {
                if item.angle_deg.abs() > 4.0 {
                    if let Some(custom_erase) = item.custom_erase_frame {
                        return SolvedBlock {
                            block: item.block.clone(),
                            frame: item.frame,
                            erase_frame: custom_erase,
                            font_size: item.font_size,
                            line_spacing: item.line_spacing,
                            tracking: item.tracking,
                            center_vertically: item.center_vertically,
                            angle_deg: item.angle_deg,
                        };
                    }
                }

                let orig = base_frames[idx];
                let clear = clear_rects[idx];

                let mut erase = Rect::new(
                    orig.min_x() - 2.0,
                    orig.min_y() - 2.0,
                    orig.width + 5.0,
                    orig.height + 4.5,
                )
                .union(item.frame.inset_by(-1.5, -1.5));

                if let Some(clear) = clear {
                    let min_x = orig.min_x().min(clear.min_x());
                    let min_y = orig.min_y().min(clear.min_y());
                    let max_x = orig.max_x().max(clear.max_x());
                    let max_y = orig.max_y().max(clear.max_y());
                    let nx = min_x.max(erase.min_x());
                    let ny = min_y.max(erase.min_y());
                    let nr = max_x.min(erase.max_x());
                    let nb = max_y.min(erase.max_y());
                    if nr > nx && nb > ny {
                        erase = Rect::new(nx, ny, nr - nx, nb - ny);
                    }
                }

                for (other_idx, &other) in base_frames.iter().enumerate() {
                    if other_idx == idx || working[other_idx].angle_deg.abs() > 4.0 {
                        continue;
                    }
                    if orig.intersects(other) || !erase.intersects(other) {
                        continue;
                    }
                    if orig.max_x() <= other.min_x() {
                        let cap_right = orig.max_x().max(other.min_x() - 1.5);
                        erase.width = orig.width.max(cap_right - erase.min_x());
                    } else if orig.min_x() >= other.max_x() {
                        let cap_left = orig.min_x().min(other.max_x() + 1.5);
                        if cap_left > erase.min_x() {
                            let right_edge = erase.max_x();
                            erase.x = cap_left;
                            erase.width = orig.width.max(right_edge - cap_left);
                        }
                    } else if orig.max_y() <= other.min_y() {
                        let cap_bottom = orig.max_y().max(other.min_y() - 1.5);
                        erase.height = orig.height.max(cap_bottom - erase.min_y());
                    } else if orig.min_y() >= other.max_y() {
                        let cap_top = orig.min_y().min(other.max_y() + 1.5);
                        if cap_top > erase.min_y() {
                            let bot_edge = erase.max_y();
                            erase.y = cap_top;
                            erase.height = orig.height.max(bot_edge - cap_top);
                        }
                    }
                }

                SolvedBlock {
                    block: item.block.clone(),
                    frame: Self::clamped(item.frame, canvas_size),
                    erase_frame: Self::clamped(erase, canvas_size),
                    font_size: item.font_size,
                    line_spacing: item.line_spacing,
                    tracking: item.tracking,
                    center_vertically: item.center_vertically,
                    angle_deg: 0.0,
                }
            })
            .collect()
    }

    fn solve_clean_document_reflow(
        blocks: &[LayoutTextBlock],
        base_frames: &[Rect],
        clustered_sizes: &[f64],
        canvas_size: Size,
    ) -> Vec<SolvedBlock> {
        let mut order: Vec<usize> = (0..blocks.len()).collect();
        order.sort_by(|&a, &b| base_frames[a].min_y().total_cmp(&base_frames[b].min_y()));
        let mut start = 0;
        while start < order.len() {
            let y = base_frames[order[start]].min_y();
            let mut end = start + 1;
            while end < order.len() && base_frames[order[end]].min_y() - y <= 2.0 {
                end += 1;
            }
            order[start..end].sort_by(|&a, &b| base_frames[a].min_x().total_cmp(&base_frames[b].min_x()));
            start = end;
        }
        let full_erase = Rect::new(0.0, 0.0, canvas_size.width, canvas_size.height);

        #[derive(Clone)]
        struct Item {
            idx: usize,
            frame: Rect,
            font_size: f64,
            line_spacing: f64,
        }

        let layout = |scale: f64| -> (Vec<Item>, f64, f64) {
            let mut items = Vec::with_capacity(order.len());
            let mut prev_max_y = 0.0_f64;
            let mut prev_role: Option<BlockRole> = None;
            let mut min_total_h = 6.0_f64;

            for (pos, &idx) in order.iter().enumerate() {
                let block = &blocks[idx];
                if block.box_rect.w <= 150
                    && RegionBlockMerger::is_formula_or_fraction_line(&block.source)
                    && pos > 0
                    && RegionMathParser::contains_fraction(&blocks[order[pos - 1]].translation)
                {
                    continue;
                }
                let orig = base_frames[idx];
                let font_size = ((clustered_sizes[idx] * scale * 2.0).round() / 2.0).max(8.5);
                let x = orig.min_x().min(canvas_size.width - 40.0).max(8.0);
                let w = orig
                    .width
                    .max(canvas_size.width - x - 14.0)
                    .min(canvas_size.width - x - 8.0)
                    .max(32.0);
                let line_spacing = if block.role == BlockRole::Heading {
                    2.5
                } else {
                    (font_size * 0.28).max(3.0) * scale
                };
                let chars_per_line = ((w - 4.0) / font_size.max(1.0)).max(4.0);
                let est_lines =
                    ((Self::estimated_em_length(&block.translation) * 1.04) / chars_per_line)
                        .ceil()
                        .max(1.0);
                let fraction_extra = if RegionMathParser::contains_fraction(&block.translation) {
                    font_size * 0.95
                } else {
                    0.0
                };
                let needed_h = (est_lines * font_size * 1.24
                    + (est_lines - 1.0).max(0.0) * line_spacing
                    + fraction_extra)
                    .ceil()
                    + 2.0;

                let para_gap = if pos == 0 {
                    0.0
                } else if prev_role == Some(BlockRole::Heading) {
                    (font_size * 0.50).max(6.0) * scale
                } else {
                    (font_size * 0.38).max(4.5) * scale
                };
                let y = if pos == 0 {
                    orig.min_y().max(6.0)
                } else {
                    orig.min_y().max(prev_max_y + para_gap)
                };
                prev_max_y = y + needed_h;
                min_total_h += (if pos == 0 { 0.0 } else { para_gap }) + needed_h;
                prev_role = Some(block.role);
                items.push(Item {
                    idx,
                    frame: Rect::new(x, y, w, needed_h),
                    font_size,
                    line_spacing,
                });
            }
            (items, prev_max_y, min_total_h)
        };

        let mut pass = layout(1.0);
        if pass.1 > canvas_size.height - 6.0 {
            let mut compacted: Vec<Item> = Vec::with_capacity(pass.0.len());
            let mut cursor_y = pass
                .0
                .first()
                .map(|i| i.frame.min_y())
                .unwrap_or(6.0)
                .min(6.0);
            let mut prev_role: Option<BlockRole> = None;
            for (pos, item) in pass.0.iter().enumerate() {
                let gap = if pos == 0 {
                    0.0
                } else if prev_role == Some(BlockRole::Heading) {
                    (item.font_size * 0.42).max(5.0)
                } else {
                    (item.font_size * 0.30).max(3.5)
                };
                let y = if pos == 0 { cursor_y } else { cursor_y + gap };
                let mut f = item.frame;
                f.y = y;
                compacted.push(Item {
                    idx: item.idx,
                    frame: f,
                    font_size: item.font_size,
                    line_spacing: item.line_spacing,
                });
                cursor_y = f.max_y();
                prev_role = Some(blocks[item.idx].role);
            }
            if cursor_y <= canvas_size.height - 6.0 {
                pass = (compacted, cursor_y, pass.2);
            } else {
                let ratio = ((canvas_size.height - 10.0) / pass.2.max(1.0)).max(0.76);
                let scaled = layout(ratio);
                if scaled.1 > canvas_size.height - 6.0 {
                    let mut tight: Vec<Item> = Vec::with_capacity(scaled.0.len());
                    let mut cy = 4.0;
                    for (pos, item) in scaled.0.iter().enumerate() {
                        let y = if pos == 0 { cy } else { cy + 3.0 };
                        let mut f = item.frame;
                        f.y = y;
                        tight.push(Item {
                            idx: item.idx,
                            frame: f,
                            font_size: item.font_size,
                            line_spacing: item.line_spacing,
                        });
                        cy = f.max_y();
                    }
                    pass = (tight, cy, scaled.2);
                } else {
                    pass = scaled;
                }
            }
        }

        let mut solved_by_idx = std::collections::HashMap::with_capacity(blocks.len());
        for item in pass.0 {
            let block = blocks[item.idx].clone();
            solved_by_idx.insert(
                item.idx,
                SolvedBlock {
                    block,
                    frame: Self::clamped(item.frame, canvas_size),
                    erase_frame: full_erase,
                    font_size: item.font_size,
                    line_spacing: item.line_spacing,
                    tracking: 0.0,
                    center_vertically: false,
                    angle_deg: 0.0,
                },
            );
        }
        (0..blocks.len())
            .filter_map(|idx| solved_by_idx.remove(&idx))
            .collect()
    }

    fn clamped(rect: Rect, size: Size) -> Rect {
        let min_w = size.width.min(6.0);
        let min_h = size.height.min(6.0);
        let x = rect.min_x().min(size.width - min_w).max(0.0);
        let y = rect.min_y().min(size.height - min_h).max(0.0);
        let w = rect.width.min(size.width - x).max(min_w);
        let h = rect.height.min(size.height - y).max(min_h);
        Rect::new(x, y, w, h)
    }

    fn estimated_em_length(text: &str) -> f64 {
        let plain = LayoutTextBlock::plain_copy_text(text);
        let mut total = 0.0_f64;
        for ch in plain.chars() {
            if ch == '\n' {
                continue;
            }
            if (ch as u32) >= 0x2E80 {
                total += 1.0;
            } else if ch == ' ' {
                total += 0.30;
            } else if ch.is_uppercase() {
                total += 0.64;
            } else {
                total += 0.51;
            }
        }
        total
    }
}

/// Snaps VLM-detected blocks to pixel-accurate local OCR boxes when matching source text is available.
pub struct RegionLayoutSnapper;

impl RegionLayoutSnapper {
    pub fn snap(vlm_blocks: &[LayoutTextBlock], ocr_blocks: &[LayoutTextBlock]) -> Vec<LayoutTextBlock> {
        if ocr_blocks.is_empty() {
            return vlm_blocks.to_vec();
        }
        let mut used_ocr = HashSet::new();
        vlm_blocks
            .iter()
            .map(|block| {
                let v_src = Self::normalize(&block.source);
                if v_src.is_empty() {
                    return block.clone();
                }
                let mut best_idx: Option<usize> = None;
                let mut best_score = 0.0_f64;

                for (idx, ocr) in ocr_blocks.iter().enumerate() {
                    if used_ocr.contains(&idx) {
                        continue;
                    }
                    let o_src = Self::normalize(&ocr.source);
                    if o_src.is_empty() {
                        continue;
                    }
                    let text_score = if v_src == o_src {
                        1.0
                    } else if v_src.contains(&o_src) || o_src.contains(&v_src) {
                        let min_len = v_src.chars().count().min(o_src.chars().count()) as f64;
                        let max_len = v_src.chars().count().max(o_src.chars().count()) as f64;
                        0.7 * (min_len / max_len)
                    } else {
                        continue;
                    };
                    let dx = (block.box_rect.mid_x() - ocr.box_rect.mid_x()).abs() as f64 / 1000.0;
                    let dy = (block.box_rect.mid_y() - ocr.box_rect.mid_y()).abs() as f64 / 1000.0;
                    let dist_penalty = (dx + dy * 1.5) * 0.4;
                    let score = text_score - dist_penalty;
                    if score > best_score && score >= 0.45 {
                        best_score = score;
                        best_idx = Some(idx);
                    }
                }

                let Some(match_idx) = best_idx else {
                    return block.clone();
                };
                used_ocr.insert(match_idx);
                let matched = &ocr_blocks[match_idx];
                let mut snapped = block.clone();
                snapped.box_rect = matched.box_rect;
                snapped.lines = matched.lines;
                snapped.bg_hex = matched.bg_hex.clone().or_else(|| snapped.bg_hex.clone());
                snapped.fg_hex = matched.fg_hex.clone().or_else(|| snapped.fg_hex.clone());
                snapped.font_pt = matched.font_pt.or(snapped.font_pt);
                snapped.clearance = matched.clearance.or(snapped.clearance);
                snapped
            })
            .collect()
    }

    fn normalize(text: &str) -> String {
        text.to_lowercase()
            .replace('\n', " ")
            .split_whitespace()
            .collect::<Vec<_>>()
            .join(" ")
    }
}

/// Built-in 1:1 multi-zone mock layouts for zero-permission or empty-area preview testing.
pub struct RegionMockTemplates;

impl RegionMockTemplates {
    pub fn build(size: Size, theme: SurfaceTheme) -> RegionTranslationDocument {
        let bg = if theme == SurfaceTheme::Dark {
            "#1E1F24"
        } else {
            "#F8FAFC"
        };
        let fg = if theme == SurfaceTheme::Dark {
            "#F4F4F5"
        } else {
            "#18181B"
        };
        let muted_fg = if theme == SurfaceTheme::Dark {
            "#A1A1AA"
        } else {
            "#52525B"
        };
        let badge_bg = if theme == SurfaceTheme::Dark {
            "#2E3440"
        } else {
            "#E0ECFF"
        };
        let badge_fg = if theme == SurfaceTheme::Dark {
            "#93C5FD"
        } else {
            "#1D4ED8"
        };
        let button_bg = "#2563EB";
        let button_fg = "#FFFFFF";

        let make = |id: &str,
                    box_rect: NormalizedBox,
                    source: &str,
                    translation: &str,
                    align: TextAlign,
                    weight: FontWeight,
                    role: BlockRole,
                    lines: usize,
                    bg_hex: &str,
                    fg_hex: &str| {
            let mut b = LayoutTextBlock::new(id, box_rect, source, translation);
            b.align = align;
            b.weight = weight;
            b.role = role;
            b.lines = lines;
            b.bg_hex = Some(bg_hex.to_string());
            b.fg_hex = Some(fg_hex.to_string());
            b
        };

        let blocks = if size.width >= 260.0 && size.height >= 150.0 {
            vec![
                make(
                    "b1",
                    NormalizedBox::new(40, 45, 540, 120),
                    "Quick Start Guide",
                    "快速开始指南",
                    TextAlign::Leading,
                    FontWeight::Semibold,
                    BlockRole::Heading,
                    1,
                    bg,
                    fg,
                ),
                make(
                    "b2",
                    NormalizedBox::new(740, 55, 220, 95),
                    "Beta 2.0",
                    "测试版 2.0",
                    TextAlign::Center,
                    FontWeight::Medium,
                    BlockRole::Badge,
                    1,
                    badge_bg,
                    badge_fg,
                ),
                make(
                    "b3",
                    NormalizedBox::new(110, 310, 780, 320),
                    "Drag to select any region on your screen. PressTrans maps each block back to its original 1:1 position.",
                    "拖动框选屏幕上的任意区域。PressTrans 会将每个文本块近乎 1:1 还原到原图对应位置。",
                    TextAlign::Leading,
                    FontWeight::Regular,
                    BlockRole::Body,
                    3,
                    bg,
                    fg,
                ),
                make(
                    "b4",
                    NormalizedBox::new(40, 815, 460, 105),
                    "Press Space to compare · Esc to close",
                    "按空格对照原图 · 按 Esc 关闭",
                    TextAlign::Leading,
                    FontWeight::Regular,
                    BlockRole::Caption,
                    1,
                    bg,
                    muted_fg,
                ),
                make(
                    "b5",
                    NormalizedBox::new(680, 795, 280, 135),
                    "Get Started →",
                    "立即开始 →",
                    TextAlign::Center,
                    FontWeight::Semibold,
                    BlockRole::Button,
                    1,
                    button_bg,
                    button_fg,
                ),
            ]
        } else {
            vec![
                make(
                    "b1",
                    NormalizedBox::new(50, 90, 560, 260),
                    "Selected Area",
                    "框选区域",
                    TextAlign::Leading,
                    FontWeight::Semibold,
                    BlockRole::Heading,
                    1,
                    bg,
                    fg,
                ),
                make(
                    "b2",
                    NormalizedBox::new(50, 460, 900, 410),
                    "1:1 layout translation preview",
                    "1:1 原位排版翻译预览",
                    TextAlign::Leading,
                    FontWeight::Regular,
                    BlockRole::Body,
                    1,
                    bg,
                    muted_fg,
                ),
            ]
        };

        RegionTranslationDocument::new(
            SourceMode::MockTemplate,
            CanvasSize::from_size(size),
            theme,
            blocks,
        )
    }
}
