import Foundation

/// Inline segment parsed from translated or source text containing `**bold**` and `$...$` math.
public enum RegionInlineSegment: Equatable, Sendable {
    case text(String, bold: Bool)
    case math([MathNode])
}

/// Pure AST node for inline 2D mathematical formulas (portable across SwiftUI, CoreGraphics, and future renderers).
public indirect enum MathNode: Equatable, Sendable {
    public enum AccentKind: String, Codable, Equatable, Sendable {
        case tilde
        case bar
        case hat
        case vec
    }

    public enum StyleKind: String, Codable, Equatable, Sendable {
        case bold
        case roman
        case italic
    }

    case text(String)
    case symbol(String)
    case script(base: [MathNode], sub: [MathNode]?, sup: [MathNode]?)
    case fraction(num: [MathNode], den: [MathNode])
    case accent(kind: AccentKind, base: [MathNode])
    case styled(StyleKind, [MathNode])
    case group([MathNode])
}

/// Pure Foundation parser for inline `**bold**` spans and `$...$` / `\(...\)` LaTeX expressions.
public enum RegionMathParser {
    private static let commandSymbols: [String: String] = [
        "Delta": "Δ", "delta": "δ",
        "Gamma": "Γ", "gamma": "γ",
        "Lambda": "Λ", "lambda": "λ",
        "Omega": "Ω", "omega": "ω",
        "Sigma": "Σ", "sigma": "σ",
        "Theta": "Θ", "theta": "θ",
        "Phi": "Φ", "phi": "φ", "varphi": "φ",
        "Psi": "Ψ", "psi": "ψ",
        "Pi": "Π", "pi": "π",
        "alpha": "α", "beta": "β", "epsilon": "ε", "varepsilon": "ε",
        "zeta": "ζ", "eta": "η", "iota": "ι", "kappa": "κ",
        "mu": "μ", "nu": "ν", "xi": "ξ", "rho": "ρ",
        "tau": "τ", "upsilon": "υ", "chi": "χ",
        "sum": "∑", "prod": "∏", "int": "∫",
        "cap": "∩", "cup": "∪",
        "times": "×", "cdot": "·", "div": "÷", "pm": "±", "mp": "∓",
        "le": "≤", "leq": "≤", "ge": "≥", "geq": "≥",
        "ne": "≠", "neq": "≠", "approx": "≈", "sim": "∼", "equiv": "≡",
        "in": "∈", "notin": "∉", "ni": "∋",
        "subset": "⊂", "subseteq": "⊆", "supset": "⊃", "supseteq": "⊇",
        "to": "→", "rightarrow": "→", "leftarrow": "←", "leftrightarrow": "↔",
        "Rightarrow": "⇒", "Leftarrow": "⇐", "Leftrightarrow": "⇔",
        "infty": "∞", "forall": "∀", "exists": "∃", "nexists": "∄",
        "partial": "∂", "nabla": "∇", "ell": "ℓ", "emptyset": "∅",
        "max": "max", "min": "min", "log": "log", "ln": "ln",
        "exp": "exp", "arg": "arg", "sin": "sin", "cos": "cos", "tan": "tan",
        "lim": "lim", "sup": "sup", "inf": "inf",
        "lbrace": "{", "rbrace": "}", "lvert": "|", "rvert": "|",
        "lVert": "‖", "rVert": "‖", "langle": "⟨", "rangle": "⟩",
        "dots": "…", "ldots": "…", "cdots": "⋯", "vdots": "⋮"
    ]

    private static let romanCommands: Set<String> = [
        "max", "min", "log", "ln", "exp", "arg", "sin", "cos", "tan", "lim", "sup", "inf"
    ]

    private static let blackboardBoldMap: [Character: String] = [
        "R": "ℝ", "N": "ℕ", "Z": "ℤ", "Q": "ℚ", "C": "ℂ", "P": "ℙ", "H": "ℍ",
        "A": "𝔸", "B": "𝔹", "D": "𝔻", "E": "𝔼", "F": "𝔽", "G": "𝔾", "I": "𝕀",
        "J": "𝕁", "K": "𝕂", "L": "𝕃", "M": "𝕄", "O": "𝕆", "S": "𝕊", "T": "𝕋",
        "U": "𝕌", "V": "𝕍", "W": "𝕎", "X": "𝕏", "Y": "𝕐"
    ]

    private static let calligraphicMap: [Character: String] = [
        "A": "𝒜", "B": "ℬ", "C": "𝒞", "D": "𝒟", "E": "ℰ", "F": "ℱ", "G": "𝒢",
        "H": "ℋ", "I": "ℐ", "J": "𝒥", "K": "𝒦", "L": "ℒ", "M": "ℳ", "N": "𝒩",
        "O": "𝒪", "P": "𝒫", "Q": "𝒬", "R": "ℛ", "S": "𝒮", "T": "𝒯", "U": "𝒰",
        "V": "𝒱", "W": "𝒲", "X": "𝒳", "Y": "𝒴", "Z": "𝒵"
    ]

    public static func containsMath(_ raw: String) -> Bool {
        parseInline(raw).contains {
            if case .math = $0 { return true }
            return false
        }
    }

    public static func containsFraction(_ raw: String) -> Bool {
        func hasFrac(_ nodes: [MathNode]) -> Bool {
            for node in nodes {
                switch node {
                case .fraction:
                    return true
                case .script(let base, let sub, let sup):
                    if hasFrac(base) || (sub.map(hasFrac) ?? false) || (sup.map(hasFrac) ?? false) { return true }
                case .accent(_, let base), .styled(_, let base), .group(let base):
                    if hasFrac(base) { return true }
                case .text, .symbol:
                    break
                }
            }
            return false
        }
        return parseInline(raw).contains {
            if case .math(let nodes) = $0 { return hasFrac(nodes) }
            return false
        }
    }

    public static func plainText(from raw: String) -> String {
        let segments = parseInline(raw)
        var out = ""
        for seg in segments {
            switch seg {
            case .text(let s, _):
                out += s
            case .math(let nodes):
                out += flattenMathPlain(nodes)
            }
        }
        return out
    }

    public static func parseInline(_ raw: String) -> [RegionInlineSegment] {
        guard !raw.isEmpty else { return [] }
        var segments: [RegionInlineSegment] = []
        var buffer = ""
        var inBold = false
        var idx = raw.startIndex

        func flushText() {
            guard !buffer.isEmpty else { return }
            if case .text(let prev, let prevBold)? = segments.last, prevBold == inBold {
                segments[segments.count - 1] = .text(prev + buffer, bold: inBold)
            } else {
                segments.append(.text(buffer, bold: inBold))
            }
            buffer.removeAll(keepingCapacity: true)
        }

        while idx < raw.endIndex {
            // Check `**` bold toggle
            if raw[idx] == "*" {
                let nextIdx = raw.index(after: idx)
                if nextIdx < raw.endIndex && raw[nextIdx] == "*" {
                    flushText()
                    inBold.toggle()
                    idx = raw.index(after: nextIdx)
                    continue
                }
            }

            // Check `\(...\)` inline math
            if raw[idx] == "\\" {
                let nextIdx = raw.index(after: idx)
                if nextIdx < raw.endIndex && raw[nextIdx] == "(" {
                    if let closeRange = raw.range(of: "\\)", range: raw.index(after: nextIdx)..<raw.endIndex) {
                        let inner = String(raw[raw.index(after: nextIdx)..<closeRange.lowerBound])
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        if !inner.isEmpty {
                            flushText()
                            segments.append(.math(parseMath(inner)))
                            idx = closeRange.upperBound
                            continue
                        }
                    }
                }
            }

            // Check `$$...$$` or `$...$`
            if raw[idx] == "$" {
                let isEscaped = idx > raw.startIndex && raw[raw.index(before: idx)] == "\\"
                if isEscaped {
                    if buffer.hasSuffix("\\") { buffer.removeLast() }
                    buffer.append("$")
                    idx = raw.index(after: idx)
                    continue
                }

                let afterFirst = raw.index(after: idx)
                let isDouble = afterFirst < raw.endIndex && raw[afterFirst] == "$"
                let delim = isDouble ? "$$" : "$"
                let contentStart = isDouble ? raw.index(after: afterFirst) : afterFirst

                if contentStart < raw.endIndex,
                   let closeRange = findClosingDollar(in: raw, from: contentStart, double: isDouble) {
                    let inner = String(raw[contentStart..<closeRange.lowerBound])
                    if isValidMathSpan(inner, isDouble: isDouble) {
                        flushText()
                        segments.append(.math(parseMath(inner.trimmingCharacters(in: .whitespacesAndNewlines))))
                        idx = closeRange.upperBound
                        continue
                    }
                }
                _ = delim
            }

            buffer.append(raw[idx])
            idx = raw.index(after: idx)
        }

        flushText()
        return segments
    }

    private static func findClosingDollar(in s: String, from start: String.Index, double isDouble: Bool) -> Range<String.Index>? {
        var idx = start
        while idx < s.endIndex {
            if s[idx] == "\n" { return nil }
            if s[idx] == "\\" {
                let next = s.index(after: idx)
                if next < s.endIndex {
                    idx = s.index(after: next)
                    continue
                }
            }
            if s[idx] == "$" {
                if isDouble {
                    let next = s.index(after: idx)
                    if next < s.endIndex && s[next] == "$" {
                        return idx..<s.index(after: next)
                    }
                } else {
                    return idx..<s.index(after: idx)
                }
            }
            idx = s.index(after: idx)
        }
        return nil
    }

    private static func isValidMathSpan(_ inner: String, isDouble: Bool) -> Bool {
        let trimmed = inner.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if !isDouble {
            // Reject leading/trailing whitespace inside single-$ (e.g. "$ 100 ... $ 200")
            if inner.first?.isWhitespace == true || inner.last?.isWhitespace == true {
                return false
            }
        }
        // Reject pure currency amounts like "$100" or "$12.50"
        if trimmed.allSatisfy({ $0.isNumber || $0 == "." || $0 == "," }) {
            return false
        }
        if trimmed.contains("\\") || trimmed.contains("_") || trimmed.contains("^")
            || trimmed.contains("=") || trimmed.contains("<") || trimmed.contains(">")
            || trimmed.contains("+") || trimmed.contains("×") || trimmed.contains("∩") {
            return true
        }
        // Single variable or short expression like $K$, $N$, $x$, $nSAT$, $EE$
        if trimmed.count <= 16 && !trimmed.contains("  ") {
            let hasLetterOrMath = trimmed.unicodeScalars.contains {
                CharacterSet.letters.contains($0) || (0x0370...0x03FF).contains($0.value) || (0x2200...0x22FF).contains($0.value)
            }
            return hasLetterOrMath
        }
        return isDouble
    }

    // MARK: - Recursive-Descent LaTeX Parser

    public static func parseMath(_ latex: String) -> [MathNode] {
        var p = ParserState(latex)
        return p.parseSequence(stopAtBrace: false)
    }

    private struct ParserState {
        let chars: [Character]
        var pos: Int = 0

        init(_ s: String) {
            self.chars = Array(s)
        }

        var atEnd: Bool { pos >= chars.count }

        mutating func skipSpaces() {
            while pos < chars.count && chars[pos].isWhitespace {
                pos += 1
            }
        }

        mutating func parseSequence(stopAtBrace: Bool) -> [MathNode] {
            var nodes: [MathNode] = []
            while pos < chars.count {
                let ch = chars[pos]
                if stopAtBrace && ch == "}" {
                    pos += 1
                    break
                }
                if ch.isWhitespace {
                    // Collapse whitespace inside math to a single thin space only between text/tokens if needed
                    pos += 1
                    continue
                }
                if let atom = parseAtomWithScripts() {
                    nodes.append(atom)
                }
            }
            return nodes
        }

        private mutating func parseAtomWithScripts() -> MathNode? {
            guard let base = parseSingleAtom() else { return nil }
            var subNodes: [MathNode]? = nil
            var supNodes: [MathNode]? = nil

            while pos < chars.count {
                skipSpaces()
                guard pos < chars.count else { break }
                if chars[pos] == "_" && subNodes == nil {
                    pos += 1
                    subNodes = parseScriptArgument()
                } else if chars[pos] == "^" && supNodes == nil {
                    pos += 1
                    supNodes = parseScriptArgument()
                } else {
                    break
                }
            }

            if subNodes != nil || supNodes != nil {
                return .script(base: [base], sub: subNodes, sup: supNodes)
            }
            return base
        }

        private mutating func parseScriptArgument() -> [MathNode] {
            skipSpaces()
            guard pos < chars.count else { return [] }
            if chars[pos] == "{" {
                pos += 1
                return parseSequence(stopAtBrace: true)
            }
            if let single = parseSingleAtom() {
                return [single]
            }
            return []
        }

        private mutating func parseBracedGroup() -> [MathNode] {
            skipSpaces()
            guard pos < chars.count else { return [] }
            if chars[pos] == "{" {
                pos += 1
                return parseSequence(stopAtBrace: true)
            }
            if let single = parseSingleAtom() {
                return [single]
            }
            return []
        }

        private mutating func parseRawTextGroup() -> String {
            skipSpaces()
            guard pos < chars.count else { return "" }
            if chars[pos] == "{" {
                pos += 1
                var depth = 1
                var out = ""
                while pos < chars.count && depth > 0 {
                    let c = chars[pos]
                    pos += 1
                    if c == "{" { depth += 1; out.append(c) }
                    else if c == "}" { depth -= 1; if depth > 0 { out.append(c) } }
                    else { out.append(c) }
                }
                return out
            }
            let c = chars[pos]
            pos += 1
            return String(c)
        }

        private mutating func parseSingleAtom() -> MathNode? {
            skipSpaces()
            guard pos < chars.count else { return nil }
            let ch = chars[pos]

            if ch == "{" {
                pos += 1
                return .group(parseSequence(stopAtBrace: true))
            }

            if ch == "}" {
                pos += 1
                return nil
            }

            if ch == "\\" {
                pos += 1
                guard pos < chars.count else { return .text("\\") }
                let next = chars[pos]

                // Escaped punctuation / spacing
                if !next.isLetter {
                    pos += 1
                    switch next {
                    case "{": return .symbol("{")
                    case "}": return .symbol("}")
                    case "|": return .symbol("‖")
                    case ",", ";", ":", " ": return .text(" ")
                    case "!": return .text("")
                    default: return .symbol(String(next))
                    }
                }

                // Read command name
                var cmd = ""
                while pos < chars.count && chars[pos].isLetter {
                    cmd.append(chars[pos])
                    pos += 1
                }

                switch cmd {
                case "frac", "dfrac", "tfrac":
                    let num = parseBracedGroup()
                    let den = parseBracedGroup()
                    return .fraction(num: num, den: den)
                case "tilde", "widetilde":
                    return .accent(kind: .tilde, base: parseBracedGroup())
                case "bar", "overline":
                    return .accent(kind: .bar, base: parseBracedGroup())
                case "hat", "widehat":
                    return .accent(kind: .hat, base: parseBracedGroup())
                case "vec":
                    return .accent(kind: .vec, base: parseBracedGroup())
                case "mathbf", "boldsymbol", "bm":
                    return .styled(.bold, parseBracedGroup())
                case "mathbb":
                    let raw = parseRawTextGroup()
                    let mapped = raw.map { blackboardBoldMap[$0] ?? String($0) }.joined()
                    return .styled(.roman, [.symbol(mapped)])
                case "mathcal":
                    let raw = parseRawTextGroup()
                    let mapped = raw.map { calligraphicMap[$0] ?? String($0) }.joined()
                    return .styled(.roman, [.symbol(mapped)])
                case "text", "mathrm", "textrm", "operatorname", "mathsf":
                    let rawText = parseRawTextGroup()
                    return .styled(.roman, [.text(rawText)])
                case "mathit":
                    return .styled(.italic, parseBracedGroup())
                case "left", "right":
                    skipSpaces()
                    if pos < chars.count {
                        let delim = chars[pos]
                        if delim == "." {
                            pos += 1
                            return .text("")
                        }
                        if delim == "\\" {
                            return parseSingleAtom()
                        }
                        pos += 1
                        return .symbol(String(delim))
                    }
                    return .text("")
                case "quad":
                    return .text("  ")
                case "qquad":
                    return .text("    ")
                default:
                    if let sym = commandSymbols[cmd] {
                        if romanCommands.contains(cmd) {
                            return .styled(.roman, [.text(sym)])
                        }
                        return .symbol(sym)
                    }
                    return .text(cmd)
                }
            }

            // Regular characters: group digits together or operators
            pos += 1
            if ch.isNumber {
                var numStr = String(ch)
                while pos < chars.count && (chars[pos].isNumber || (chars[pos] == "." && pos + 1 < chars.count && chars[pos + 1].isNumber)) {
                    numStr.append(chars[pos])
                    pos += 1
                }
                return .styled(.roman, [.text(numStr)])
            }
            if "+-=<>|()[]/,.:;!?".contains(ch) {
                return .symbol(String(ch))
            }
            return .text(String(ch))
        }
    }

    private static func flattenMathPlain(_ nodes: [MathNode]) -> String {
        nodes.map { node -> String in
            switch node {
            case .text(let s), .symbol(let s):
                return s
            case .script(let base, let sub, let sup):
                var res = flattenMathPlain(base)
                if let sub, !sub.isEmpty {
                    res += "_" + flattenMathPlain(sub)
                }
                if let sup, !sup.isEmpty {
                    res += "^" + flattenMathPlain(sup)
                }
                return res
            case .fraction(let num, let den):
                return "\(flattenMathPlain(num)) / \(flattenMathPlain(den))"
            case .accent(let kind, let base):
                let inner = flattenMathPlain(base)
                let mark: String = switch kind {
                case .tilde: "\u{0303}"
                case .bar: "\u{0304}"
                case .hat: "\u{0302}"
                case .vec: "\u{20D7}"
                }
                guard let first = inner.first else { return inner }
                return String(first) + mark + String(inner.dropFirst())
            case .styled(_, let inner), .group(let inner):
                return flattenMathPlain(inner)
            }
        }.joined()
    }
}

/// Protects inline formulas and critical numeric/sign spans with ordered placeholders `⟦M0⟧`, `⟦M1⟧`, ...
/// and validates placeholder count, order, and sign/unit preservation after translation.
public enum MathProtector {
    public struct ProtectedText: Equatable, Sendable {
        public let masked: String
        public let tokens: [String]
        public init(masked: String, tokens: [String]) {
            self.masked = masked
            self.tokens = tokens
        }
    }

    public static func protect(_ source: String) -> ProtectedText {
        var tokens: [String] = []
        var result = ""
        let ns = source as NSString
        let pattern = #"\$[^$\n]+\$|\\\([^)\n]+\\\)|[±∓≤≥≠≈×÷]\s*\d+(?:\.\d+)?|[−-]\d+(?:\.\d+)?(?:e[−-]?\d+|⁻?[⁰¹²³⁴⁵⁶⁷⁸⁹]+)?|\d+(?:\.\d+)?\s*(?:%|ms|pt|px|Hz|kHz|MHz|GHz|GB|MB|KB|kg|km|mm|cm|nm|μm|s)\b"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else {
            return ProtectedText(masked: source, tokens: [])
        }
        let matches = regex.matches(in: source, range: NSRange(location: 0, length: ns.length))
        var cursor = 0
        for m in matches {
            if m.range.location > cursor {
                result += ns.substring(with: NSRange(location: cursor, length: m.range.location - cursor))
            }
            let rawToken = ns.substring(with: m.range)
            let placeholder = "⟦M\(tokens.count)⟧"
            tokens.append(rawToken)
            result += placeholder
            cursor = m.range.location + m.range.length
        }
        if cursor < ns.length {
            result += ns.substring(from: cursor)
        }
        return ProtectedText(masked: result, tokens: tokens)
    }

    public static func restoreAndValidate(
        _ translated: String,
        protected: ProtectedText
    ) -> (text: String, valid: Bool) {
        guard !protected.tokens.isEmpty else {
            return (translated, true)
        }
        var output = translated
        var lastEnd = output.startIndex
        for (idx, token) in protected.tokens.enumerated() {
            let placeholder = "⟦M\(idx)⟧"
            guard let range = output.range(of: placeholder, range: lastEnd..<output.endIndex) else {
                // Missing or out-of-order placeholder
                var fallback = output
                for (j, t) in protected.tokens.enumerated() {
                    fallback = fallback.replacingOccurrences(of: "⟦M\(j)⟧", with: t)
                }
                return (fallback, false)
            }
            output.replaceSubrange(range, with: token)
            lastEnd = output.index(range.lowerBound, offsetBy: token.count, limitedBy: output.endIndex) ?? output.endIndex
        }
        return (output, true)
    }
}
