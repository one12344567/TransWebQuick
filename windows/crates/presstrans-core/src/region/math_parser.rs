use serde::{Deserialize, Serialize};

/// Inline segment parsed from translated or source text containing `**bold**` and `$...$` math.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum RegionInlineSegment {
    Text { text: String, bold: bool },
    Math(Vec<MathNode>),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum AccentKind {
    Tilde,
    Bar,
    Hat,
    Vec,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum StyleKind {
    Bold,
    Roman,
    Italic,
}

/// Pure AST node for inline 2D mathematical formulas (portable across renderers).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum MathNode {
    Text(String),
    Symbol(String),
    Script {
        base: Vec<MathNode>,
        sub: Option<Vec<MathNode>>,
        sup: Option<Vec<MathNode>>,
    },
    Fraction {
        num: Vec<MathNode>,
        den: Vec<MathNode>,
    },
    Accent {
        kind: AccentKind,
        base: Vec<MathNode>,
    },
    Styled(StyleKind, Vec<MathNode>),
    Group(Vec<MathNode>),
}

/// Pure parser for inline `**bold**` spans and `$...$` / `\(...\)` LaTeX expressions.
pub struct RegionMathParser;

impl RegionMathParser {
    fn command_symbol(cmd: &str) -> Option<&'static str> {
        Some(match cmd {
            "Delta" => "Δ",
            "delta" => "δ",
            "Gamma" => "Γ",
            "gamma" => "γ",
            "Lambda" => "Λ",
            "lambda" => "λ",
            "Omega" => "Ω",
            "omega" => "ω",
            "Sigma" => "Σ",
            "sigma" => "σ",
            "Theta" => "Θ",
            "theta" => "θ",
            "Phi" => "Φ",
            "phi" | "varphi" => "φ",
            "Psi" => "Ψ",
            "psi" => "ψ",
            "Pi" => "Π",
            "pi" => "π",
            "alpha" => "α",
            "beta" => "β",
            "epsilon" | "varepsilon" => "ε",
            "zeta" => "ζ",
            "eta" => "η",
            "iota" => "ι",
            "kappa" => "κ",
            "mu" => "μ",
            "nu" => "ν",
            "xi" => "ξ",
            "rho" => "ρ",
            "tau" => "τ",
            "upsilon" => "υ",
            "chi" => "χ",
            "sum" => "∑",
            "prod" => "∏",
            "int" => "∫",
            "cap" => "∩",
            "cup" => "∪",
            "times" => "×",
            "cdot" => "·",
            "div" => "÷",
            "pm" => "±",
            "mp" => "∓",
            "le" | "leq" => "≤",
            "ge" | "geq" => "≥",
            "ne" | "neq" => "≠",
            "approx" => "≈",
            "sim" => "∼",
            "equiv" => "≡",
            "in" => "∈",
            "notin" => "∉",
            "ni" => "∋",
            "subset" => "⊂",
            "subseteq" => "⊆",
            "supset" => "⊃",
            "supseteq" => "⊇",
            "to" | "rightarrow" => "→",
            "leftarrow" => "←",
            "leftrightarrow" => "↔",
            "Rightarrow" => "⇒",
            "Leftarrow" => "⇐",
            "Leftrightarrow" => "⇔",
            "infty" => "∞",
            "forall" => "∀",
            "exists" => "∃",
            "nexists" => "∄",
            "partial" => "∂",
            "nabla" => "∇",
            "ell" => "ℓ",
            "emptyset" => "∅",
            "max" => "max",
            "min" => "min",
            "log" => "log",
            "ln" => "ln",
            "exp" => "exp",
            "arg" => "arg",
            "sin" => "sin",
            "cos" => "cos",
            "tan" => "tan",
            "lim" => "lim",
            "sup" => "sup",
            "inf" => "inf",
            "lbrace" => "{",
            "rbrace" => "}",
            "lvert" | "rvert" => "|",
            "lVert" | "rVert" => "‖",
            "langle" => "⟨",
            "rangle" => "⟩",
            "dots" | "ldots" => "…",
            "cdots" => "⋯",
            "vdots" => "⋮",
            _ => return None,
        })
    }

    fn is_roman_command(cmd: &str) -> bool {
        matches!(
            cmd,
            "max" | "min" | "log" | "ln" | "exp" | "arg" | "sin" | "cos" | "tan" | "lim" | "sup" | "inf"
        )
    }

    pub fn contains_math(raw: &str) -> bool {
        Self::parse_inline(raw)
            .iter()
            .any(|seg| matches!(seg, RegionInlineSegment::Math(_)))
    }

    pub fn contains_fraction(raw: &str) -> bool {
        fn has_frac(nodes: &[MathNode]) -> bool {
            for node in nodes {
                match node {
                    MathNode::Fraction { .. } => return true,
                    MathNode::Script { base, sub, sup } => {
                        if has_frac(base)
                            || sub.as_deref().is_some_and(has_frac)
                            || sup.as_deref().is_some_and(has_frac)
                        {
                            return true;
                        }
                    }
                    MathNode::Accent { base, .. }
                    | MathNode::Styled(_, base)
                    | MathNode::Group(base) => {
                        if has_frac(base) {
                            return true;
                        }
                    }
                    MathNode::Text(_) | MathNode::Symbol(_) => {}
                }
            }
            false
        }
        Self::parse_inline(raw).iter().any(|seg| match seg {
            RegionInlineSegment::Math(nodes) => has_frac(nodes),
            _ => false,
        })
    }

    pub fn plain_text(raw: &str) -> String {
        let mut out = String::new();
        for seg in Self::parse_inline(raw) {
            match seg {
                RegionInlineSegment::Text { text, .. } => out.push_str(&text),
                RegionInlineSegment::Math(nodes) => out.push_str(&Self::flatten_math_plain(&nodes)),
            }
        }
        out
    }

    pub fn parse_inline(raw: &str) -> Vec<RegionInlineSegment> {
        if raw.is_empty() {
            return Vec::new();
        }
        let mut segments: Vec<RegionInlineSegment> = Vec::new();
        let mut buffer = String::new();
        let mut in_bold = false;
        let bytes = raw.as_bytes();
        let mut idx = 0usize;

        let flush_text = |segments: &mut Vec<RegionInlineSegment>,
                          buffer: &mut String,
                          in_bold: bool| {
            if buffer.is_empty() {
                return;
            }
            if let Some(RegionInlineSegment::Text { text, bold }) = segments.last_mut() {
                if *bold == in_bold {
                    text.push_str(buffer);
                    buffer.clear();
                    return;
                }
            }
            segments.push(RegionInlineSegment::Text {
                text: std::mem::take(buffer),
                bold: in_bold,
            });
        };

        while idx < raw.len() {
            if bytes[idx] == b'*' && idx + 1 < raw.len() && bytes[idx + 1] == b'*' {
                flush_text(&mut segments, &mut buffer, in_bold);
                in_bold = !in_bold;
                idx += 2;
                continue;
            }

            if bytes[idx] == b'\\' && idx + 1 < raw.len() && bytes[idx + 1] == b'(' {
                let search_from = idx + 2;
                if let Some(rel_close) = raw[search_from..].find("\\)") {
                    let close_start = search_from + rel_close;
                    let inner = raw[search_from..close_start].trim();
                    if !inner.is_empty() {
                        flush_text(&mut segments, &mut buffer, in_bold);
                        segments.push(RegionInlineSegment::Math(Self::parse_math(inner)));
                        idx = close_start + 2;
                        continue;
                    }
                }
            }

            if bytes[idx] == b'$' {
                let is_escaped = idx > 0 && bytes[idx - 1] == b'\\';
                if is_escaped {
                    if buffer.ends_with('\\') {
                        buffer.pop();
                    }
                    buffer.push('$');
                    idx += 1;
                    continue;
                }

                let after_first = idx + 1;
                let is_double = after_first < raw.len() && bytes[after_first] == b'$';
                let content_start = if is_double { after_first + 1 } else { after_first };
                if content_start < raw.len() {
                    if let Some((close_start, close_end)) =
                        Self::find_closing_dollar(raw, content_start, is_double)
                    {
                        let inner = &raw[content_start..close_start];
                        if Self::is_valid_math_span(inner, is_double) {
                            flush_text(&mut segments, &mut buffer, in_bold);
                            segments.push(RegionInlineSegment::Math(Self::parse_math(inner.trim())));
                            idx = close_end;
                            continue;
                        }
                    }
                }
            }

            let ch = raw[idx..].chars().next().expect("valid utf8 boundary");
            buffer.push(ch);
            idx += ch.len_utf8();
        }

        flush_text(&mut segments, &mut buffer, in_bold);
        segments
    }

    fn find_closing_dollar(s: &str, start: usize, is_double: bool) -> Option<(usize, usize)> {
        let bytes = s.as_bytes();
        let mut idx = start;
        while idx < s.len() {
            let b = bytes[idx];
            if b == b'\n' {
                return None;
            }
            if b == b'\\' {
                if let Some(ch) = s[idx + 1..].chars().next() {
                    idx += 1 + ch.len_utf8();
                    continue;
                }
            }
            if b == b'$' {
                if is_double {
                    if idx + 1 < s.len() && bytes[idx + 1] == b'$' {
                        return Some((idx, idx + 2));
                    }
                } else {
                    return Some((idx, idx + 1));
                }
            }
            let ch = s[idx..].chars().next()?;
            idx += ch.len_utf8();
        }
        None
    }

    fn is_valid_math_span(inner: &str, is_double: bool) -> bool {
        let trimmed = inner.trim();
        if trimmed.is_empty() {
            return false;
        }
        if !is_double {
            let first_ws = inner.chars().next().is_some_and(char::is_whitespace);
            let last_ws = inner.chars().last().is_some_and(char::is_whitespace);
            if first_ws || last_ws {
                return false;
            }
        }
        if trimmed.chars().all(|c| c.is_ascii_digit() || c == '.' || c == ',') {
            return false;
        }
        if trimmed.contains('\\')
            || trimmed.contains('_')
            || trimmed.contains('^')
            || trimmed.contains('=')
            || trimmed.contains('<')
            || trimmed.contains('>')
            || trimmed.contains('+')
            || trimmed.contains('×')
            || trimmed.contains('∩')
        {
            return true;
        }
        if trimmed.chars().count() <= 16 && !trimmed.contains("  ") {
            return trimmed.chars().any(|c| {
                let code = c as u32;
                c.is_alphabetic() || (0x0370..=0x03FF).contains(&code) || (0x2200..=0x22FF).contains(&code)
            });
        }
        is_double
    }

    pub fn parse_math(latex: &str) -> Vec<MathNode> {
        let mut p = ParserState::new(latex);
        p.parse_sequence(false)
    }

    fn flatten_math_plain(nodes: &[MathNode]) -> String {
        let mut out = String::new();
        for node in nodes {
            match node {
                MathNode::Text(s) | MathNode::Symbol(s) => out.push_str(s),
                MathNode::Script { base, sub, sup } => {
                    out.push_str(&Self::flatten_math_plain(base));
                    if let Some(sub) = sub {
                        if !sub.is_empty() {
                            out.push('_');
                            out.push_str(&Self::flatten_math_plain(sub));
                        }
                    }
                    if let Some(sup) = sup {
                        if !sup.is_empty() {
                            out.push('^');
                            out.push_str(&Self::flatten_math_plain(sup));
                        }
                    }
                }
                MathNode::Fraction { num, den } => {
                    out.push_str(&Self::flatten_math_plain(num));
                    out.push_str(" / ");
                    out.push_str(&Self::flatten_math_plain(den));
                }
                MathNode::Accent { kind, base } => {
                    let inner = Self::flatten_math_plain(base);
                    let mark = match kind {
                        AccentKind::Tilde => '\u{0303}',
                        AccentKind::Bar => '\u{0304}',
                        AccentKind::Hat => '\u{0302}',
                        AccentKind::Vec => '\u{20D7}',
                    };
                    let mut chars = inner.chars();
                    if let Some(first) = chars.next() {
                        out.push(first);
                        out.push(mark);
                        out.extend(chars);
                    }
                }
                MathNode::Styled(_, inner) | MathNode::Group(inner) => {
                    out.push_str(&Self::flatten_math_plain(inner));
                }
            }
        }
        out
    }
}

struct ParserState {
    chars: Vec<char>,
    pos: usize,
}

impl ParserState {
    fn new(s: &str) -> Self {
        Self {
            chars: s.chars().collect(),
            pos: 0,
        }
    }

    fn skip_spaces(&mut self) {
        while self.pos < self.chars.len() && self.chars[self.pos].is_whitespace() {
            self.pos += 1;
        }
    }

    fn parse_sequence(&mut self, stop_at_brace: bool) -> Vec<MathNode> {
        let mut nodes = Vec::new();
        while self.pos < self.chars.len() {
            let ch = self.chars[self.pos];
            if stop_at_brace && ch == '}' {
                self.pos += 1;
                break;
            }
            if ch.is_whitespace() {
                self.pos += 1;
                continue;
            }
            if let Some(atom) = self.parse_atom_with_scripts() {
                nodes.push(atom);
            }
        }
        nodes
    }

    fn parse_atom_with_scripts(&mut self) -> Option<MathNode> {
        let base = self.parse_single_atom()?;
        let mut sub_nodes: Option<Vec<MathNode>> = None;
        let mut sup_nodes: Option<Vec<MathNode>> = None;

        while self.pos < self.chars.len() {
            self.skip_spaces();
            if self.pos >= self.chars.len() {
                break;
            }
            if self.chars[self.pos] == '_' && sub_nodes.is_none() {
                self.pos += 1;
                sub_nodes = Some(self.parse_script_argument());
            } else if self.chars[self.pos] == '^' && sup_nodes.is_none() {
                self.pos += 1;
                sup_nodes = Some(self.parse_script_argument());
            } else {
                break;
            }
        }

        if sub_nodes.is_some() || sup_nodes.is_some() {
            Some(MathNode::Script {
                base: vec![base],
                sub: sub_nodes,
                sup: sup_nodes,
            })
        } else {
            Some(base)
        }
    }

    fn parse_script_argument(&mut self) -> Vec<MathNode> {
        self.skip_spaces();
        if self.pos >= self.chars.len() {
            return Vec::new();
        }
        if self.chars[self.pos] == '{' {
            self.pos += 1;
            return self.parse_sequence(true);
        }
        self.parse_single_atom().into_iter().collect()
    }

    fn parse_braced_group(&mut self) -> Vec<MathNode> {
        self.skip_spaces();
        if self.pos >= self.chars.len() {
            return Vec::new();
        }
        if self.chars[self.pos] == '{' {
            self.pos += 1;
            return self.parse_sequence(true);
        }
        self.parse_single_atom().into_iter().collect()
    }

    fn parse_raw_text_group(&mut self) -> String {
        self.skip_spaces();
        if self.pos >= self.chars.len() {
            return String::new();
        }
        if self.chars[self.pos] == '{' {
            self.pos += 1;
            let mut depth = 1usize;
            let mut out = String::new();
            while self.pos < self.chars.len() && depth > 0 {
                let c = self.chars[self.pos];
                self.pos += 1;
                if c == '{' {
                    depth += 1;
                    out.push(c);
                } else if c == '}' {
                    depth -= 1;
                    if depth > 0 {
                        out.push(c);
                    }
                } else {
                    out.push(c);
                }
            }
            return out;
        }
        let c = self.chars[self.pos];
        self.pos += 1;
        c.to_string()
    }

    fn parse_single_atom(&mut self) -> Option<MathNode> {
        self.skip_spaces();
        if self.pos >= self.chars.len() {
            return None;
        }
        let ch = self.chars[self.pos];

        if ch == '{' {
            self.pos += 1;
            return Some(MathNode::Group(self.parse_sequence(true)));
        }

        if ch == '}' {
            self.pos += 1;
            return None;
        }

        if ch == '\\' {
            self.pos += 1;
            if self.pos >= self.chars.len() {
                return Some(MathNode::Text("\\".to_string()));
            }
            let next = self.chars[self.pos];
            if !next.is_alphabetic() {
                self.pos += 1;
                return Some(match next {
                    '{' => MathNode::Symbol("{".to_string()),
                    '}' => MathNode::Symbol("}".to_string()),
                    '|' => MathNode::Symbol("‖".to_string()),
                    ',' | ';' | ':' | ' ' => MathNode::Text(" ".to_string()),
                    '!' => MathNode::Text(String::new()),
                    _ => MathNode::Symbol(next.to_string()),
                });
            }

            let mut cmd = String::new();
            while self.pos < self.chars.len() && self.chars[self.pos].is_alphabetic() {
                cmd.push(self.chars[self.pos]);
                self.pos += 1;
            }

            return Some(match cmd.as_str() {
                "frac" | "dfrac" | "tfrac" => {
                    let num = self.parse_braced_group();
                    let den = self.parse_braced_group();
                    MathNode::Fraction { num, den }
                }
                "tilde" | "widetilde" => MathNode::Accent {
                    kind: AccentKind::Tilde,
                    base: self.parse_braced_group(),
                },
                "bar" | "overline" => MathNode::Accent {
                    kind: AccentKind::Bar,
                    base: self.parse_braced_group(),
                },
                "hat" | "widehat" => MathNode::Accent {
                    kind: AccentKind::Hat,
                    base: self.parse_braced_group(),
                },
                "vec" => MathNode::Accent {
                    kind: AccentKind::Vec,
                    base: self.parse_braced_group(),
                },
                "mathbf" | "boldsymbol" | "bm" => {
                    MathNode::Styled(StyleKind::Bold, self.parse_braced_group())
                }
                "text" | "mathrm" | "textrm" | "operatorname" | "mathsf" => {
                    let raw = self.parse_raw_text_group();
                    MathNode::Styled(StyleKind::Roman, vec![MathNode::Text(raw)])
                }
                "mathit" => MathNode::Styled(StyleKind::Italic, self.parse_braced_group()),
                "left" | "right" => {
                    self.skip_spaces();
                    if self.pos < self.chars.len() {
                        let delim = self.chars[self.pos];
                        if delim == '.' {
                            self.pos += 1;
                            return Some(MathNode::Text(String::new()));
                        }
                        if delim == '\\' {
                            return self.parse_single_atom();
                        }
                        self.pos += 1;
                        return Some(MathNode::Symbol(delim.to_string()));
                    }
                    MathNode::Text(String::new())
                }
                "quad" => MathNode::Text("  ".to_string()),
                "qquad" => MathNode::Text("    ".to_string()),
                _ => {
                    if let Some(sym) = RegionMathParser::command_symbol(&cmd) {
                        if RegionMathParser::is_roman_command(&cmd) {
                            MathNode::Styled(StyleKind::Roman, vec![MathNode::Text(sym.to_string())])
                        } else {
                            MathNode::Symbol(sym.to_string())
                        }
                    } else {
                        MathNode::Text(cmd)
                    }
                }
            });
        }

        self.pos += 1;
        if ch.is_ascii_digit() {
            let mut num_str = String::new();
            num_str.push(ch);
            while self.pos < self.chars.len()
                && (self.chars[self.pos].is_ascii_digit()
                    || (self.chars[self.pos] == '.'
                        && self.pos + 1 < self.chars.len()
                        && self.chars[self.pos + 1].is_ascii_digit()))
            {
                num_str.push(self.chars[self.pos]);
                self.pos += 1;
            }
            return Some(MathNode::Styled(
                StyleKind::Roman,
                vec![MathNode::Text(num_str)],
            ));
        }

        if "+-=<>|()[]/,.:;!?".contains(ch) {
            return Some(MathNode::Symbol(ch.to_string()));
        }
        Some(MathNode::Text(ch.to_string()))
    }
}
