import SwiftUI
import PressTransCore

/// Native SwiftUI rich text + 2D LaTeX math renderer (`**bold**`, `$...$`, subscripts/superscripts, accents, stacked `\frac`).
struct RegionRichTextView: View {
    let rawText: String
    let fontSize: CGFloat
    let baseWeight: LayoutTextBlock.FontWeight
    let inkColor: Color
    let lineSpacing: CGFloat
    let tracking: CGFloat
    let alignment: TextAlignment
    let lineLimit: Int?
    let minScaleFactor: CGFloat

    init(
        rawText: String,
        fontSize: CGFloat,
        baseWeight: LayoutTextBlock.FontWeight,
        inkColor: Color,
        lineSpacing: CGFloat = 2,
        tracking: CGFloat = 0,
        alignment: TextAlignment = .leading,
        lineLimit: Int? = nil,
        minScaleFactor: CGFloat = 0.72
    ) {
        self.rawText = rawText
        self.fontSize = fontSize
        self.baseWeight = baseWeight
        self.inkColor = inkColor
        self.lineSpacing = lineSpacing
        self.tracking = tracking
        self.alignment = alignment
        self.lineLimit = lineLimit
        self.minScaleFactor = minScaleFactor
    }

    var body: some View {
        let segments = RegionMathParser.parseInline(rawText)
        if RegionMathParser.containsFraction(rawText) {
            let items = MathFlowTokenizer.tokenize(segments: segments)
            MathWrappingFlowLayout(lineSpacing: lineSpacing, alignment: alignment) {
                ForEach(items) { item in
                    switch item.kind {
                    case .text(let str, let bold):
                        Text(str)
                            .font(RegionDesignTokens.blockFont(size: fontSize, weight: bold ? .bold : baseWeight))
                            .foregroundStyle(inkColor)
                            .fixedSize()
                    case .mathRun(let nodes):
                        RegionMathTextBuilder.buildMathText(
                            nodes: nodes,
                            fontSize: fontSize,
                            baseWeight: baseWeight,
                            italicDefault: true
                        )
                        .foregroundStyle(inkColor)
                        .fixedSize()
                    case .fraction(let num, let den):
                        FractionBoxView(
                            num: num,
                            den: den,
                            fontSize: fontSize,
                            baseWeight: baseWeight,
                            inkColor: inkColor
                        )
                    }
                }
            }
        } else {
            RegionMathTextBuilder.buildText(
                segments: segments,
                fontSize: fontSize,
                baseWeight: baseWeight
            )
            .tracking(tracking)
            .foregroundStyle(inkColor)
            .multilineTextAlignment(alignment)
            .lineSpacing(lineSpacing)
            .lineLimit(lineLimit)
            .minimumScaleFactor(minScaleFactor)
        }
    }
}

private struct FractionBoxView: View {
    let num: [MathNode]
    let den: [MathNode]
    let fontSize: CGFloat
    let baseWeight: LayoutTextBlock.FontWeight
    let inkColor: Color

    var body: some View {
        let fracSize = max(7.0, fontSize * 0.76)
        VStack(spacing: 1) {
            RegionMathTextBuilder.buildMathText(
                nodes: num,
                fontSize: fracSize,
                baseWeight: baseWeight,
                italicDefault: true
            )
            .foregroundStyle(inkColor)
            .lineLimit(1)

            Rectangle()
                .fill(inkColor.opacity(0.88))
                .frame(height: 0.9)

            RegionMathTextBuilder.buildMathText(
                nodes: den,
                fontSize: fracSize,
                baseWeight: baseWeight,
                italicDefault: true
            )
            .foregroundStyle(inkColor)
            .lineLimit(1)
        }
        .fixedSize()
        .padding(.horizontal, 2)
    }
}

enum RegionMathTextBuilder {
    static func buildText(
        segments: [RegionInlineSegment],
        fontSize: CGFloat,
        baseWeight: LayoutTextBlock.FontWeight
    ) -> Text {
        if segments.isEmpty {
            return Text("").font(RegionDesignTokens.blockFont(size: fontSize, weight: baseWeight))
        }
        var result = Text("")
        for seg in segments {
            switch seg {
            case .text(let str, let bold):
                let piece = Text(str).font(RegionDesignTokens.blockFont(size: fontSize, weight: bold ? .bold : baseWeight))
                result = result + piece
            case .math(let nodes):
                result = result + buildMathText(nodes: nodes, fontSize: fontSize, baseWeight: baseWeight, italicDefault: true)
            }
        }
        return result
    }

    static func buildMathText(
        nodes: [MathNode],
        fontSize: CGFloat,
        baseWeight: LayoutTextBlock.FontWeight,
        italicDefault: Bool,
        baselineOffset: CGFloat = 0
    ) -> Text {
        var result = Text("")
        for node in nodes {
            result = result + renderNode(
                node,
                fontSize: fontSize,
                baseWeight: baseWeight,
                italicDefault: italicDefault,
                baselineOffset: baselineOffset
            )
        }
        return result
    }

    private static func renderNode(
        _ node: MathNode,
        fontSize: CGFloat,
        baseWeight: LayoutTextBlock.FontWeight,
        italicDefault: Bool,
        baselineOffset: CGFloat
    ) -> Text {
        switch node {
        case .text(let s):
            var t = Text(s).font(RegionDesignTokens.blockFont(size: fontSize, weight: baseWeight))
            if italicDefault && s.unicodeScalars.contains(where: { CharacterSet.letters.contains($0) && $0.isASCII }) {
                t = t.italic()
            }
            if baselineOffset != 0 {
                t = t.baselineOffset(baselineOffset)
            }
            return t

        case .symbol(let s):
            var t = Text(s).font(RegionDesignTokens.blockFont(size: fontSize, weight: baseWeight))
            if baselineOffset != 0 {
                t = t.baselineOffset(baselineOffset)
            }
            return t

        case .script(let base, let sub, let sup):
            var result = buildMathText(
                nodes: base,
                fontSize: fontSize,
                baseWeight: baseWeight,
                italicDefault: italicDefault,
                baselineOffset: baselineOffset
            )
            let scriptSize = max(6.5, fontSize * 0.72)
            if let sub, !sub.isEmpty {
                result = result + buildMathText(
                    nodes: sub,
                    fontSize: scriptSize,
                    baseWeight: baseWeight,
                    italicDefault: italicDefault,
                    baselineOffset: baselineOffset - fontSize * 0.22
                )
            }
            if let sup, !sup.isEmpty {
                result = result + buildMathText(
                    nodes: sup,
                    fontSize: scriptSize,
                    baseWeight: baseWeight,
                    italicDefault: italicDefault,
                    baselineOffset: baselineOffset + fontSize * 0.34
                )
            }
            return result

        case .fraction(let num, let den):
            let fracSize = max(6.5, fontSize * 0.85)
            return buildMathText(nodes: num, fontSize: fracSize, baseWeight: baseWeight, italicDefault: italicDefault, baselineOffset: baselineOffset)
                + Text(" / ").font(RegionDesignTokens.blockFont(size: fracSize, weight: baseWeight)).baselineOffset(baselineOffset)
                + buildMathText(nodes: den, fontSize: fracSize, baseWeight: baseWeight, italicDefault: italicDefault, baselineOffset: baselineOffset)

        case .accent(let kind, let base):
            let mark: String = switch kind {
            case .tilde: "\u{0303}"
            case .bar: "\u{0304}"
            case .hat: "\u{0302}"
            case .vec: "\u{20D7}"
            }
            let decorated = applyAccent(mark, to: base)
            return buildMathText(
                nodes: decorated,
                fontSize: fontSize,
                baseWeight: baseWeight,
                italicDefault: italicDefault,
                baselineOffset: baselineOffset
            )

        case .styled(let style, let inner):
            let w: LayoutTextBlock.FontWeight = (style == .bold) ? .bold : baseWeight
            let italic: Bool = switch style {
            case .bold, .roman: false
            case .italic: true
            }
            return buildMathText(
                nodes: inner,
                fontSize: fontSize,
                baseWeight: w,
                italicDefault: italic,
                baselineOffset: baselineOffset
            )

        case .group(let inner):
            return buildMathText(
                nodes: inner,
                fontSize: fontSize,
                baseWeight: baseWeight,
                italicDefault: italicDefault,
                baselineOffset: baselineOffset
            )
        }
    }

    private static func applyAccent(_ mark: String, to nodes: [MathNode]) -> [MathNode] {
        guard let first = nodes.first else { return nodes }
        switch first {
        case .text(let s) where !s.isEmpty:
            var copy = nodes
            copy[0] = .text(String(s.first!) + mark + String(s.dropFirst()))
            return copy
        case .styled(let style, let inner):
            var copy = nodes
            copy[0] = .styled(style, applyAccent(mark, to: inner))
            return copy
        case .group(let inner):
            var copy = nodes
            copy[0] = .group(applyAccent(mark, to: inner))
            return copy
        default:
            return nodes
        }
    }
}

private struct MathFlowItem: Identifiable {
    enum Kind {
        case text(String, bold: Bool)
        case mathRun([MathNode])
        case fraction([MathNode], [MathNode])
    }

    let id: Int
    let kind: Kind
}

private enum MathFlowTokenizer {
    static func tokenize(segments: [RegionInlineSegment]) -> [MathFlowItem] {
        var items: [MathFlowItem] = []
        var nextID = 0

        func appendTextTokens(_ s: String, bold: Bool) {
            var buf = ""
            func flush() {
                guard !buf.isEmpty else { return }
                items.append(MathFlowItem(id: nextID, kind: .text(buf, bold: bold)))
                nextID += 1
                buf.removeAll(keepingCapacity: true)
            }
            for ch in s {
                if ch == " " {
                    buf.append(ch)
                    flush()
                } else if ch.unicodeScalars.first.map({ $0.value >= 0x2E80 }) == true {
                    flush()
                    items.append(MathFlowItem(id: nextID, kind: .text(String(ch), bold: bold)))
                    nextID += 1
                } else {
                    buf.append(ch)
                }
            }
            flush()
        }

        func appendMathNodes(_ nodes: [MathNode]) {
            var run: [MathNode] = []
            func flushRun() {
                guard !run.isEmpty else { return }
                items.append(MathFlowItem(id: nextID, kind: .mathRun(run)))
                nextID += 1
                run.removeAll(keepingCapacity: true)
            }
            for node in nodes {
                if case .fraction(let num, let den) = node {
                    flushRun()
                    items.append(MathFlowItem(id: nextID, kind: .fraction(num, den)))
                    nextID += 1
                } else {
                    run.append(node)
                }
            }
            flushRun()
        }

        for seg in segments {
            switch seg {
            case .text(let str, let bold):
                appendTextTokens(str, bold: bold)
            case .math(let nodes):
                appendMathNodes(nodes)
            }
        }
        return items
    }
}

private struct MathWrappingFlowLayout: Layout {
    let lineSpacing: CGFloat
    let alignment: TextAlignment

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxW = proposal.width ?? 600
        let rows = computeRows(maxWidth: maxW, subviews: subviews)
        let totalH = rows.reduce(CGFloat(0)) { $0 + $1.height }
            + CGFloat(max(0, rows.count - 1)) * lineSpacing
        let usedW = proposal.width ?? (rows.map(\.width).max() ?? 0)
        return CGSize(width: usedW, height: totalH)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let rows = computeRows(maxWidth: bounds.width, subviews: subviews)
        var y = bounds.minY
        for row in rows {
            let xOffset: CGFloat = switch alignment {
            case .leading: 0
            case .center: max(0, (bounds.width - row.width) / 2)
            case .trailing: max(0, bounds.width - row.width)
            }
            var x = bounds.minX + xOffset
            for item in row.items {
                let itemY = y + (row.height - item.size.height) / 2
                item.subview.place(at: CGPoint(x: x, y: itemY), proposal: ProposedViewSize(item.size))
                x += item.size.width
            }
            y += row.height + lineSpacing
        }
    }

    private struct RowItem {
        let subview: LayoutSubview
        let size: CGSize
    }

    private struct Row {
        var items: [RowItem] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    private func computeRows(maxWidth: CGFloat, subviews: Subviews) -> [Row] {
        var rows: [Row] = []
        var current = Row()
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if !current.items.isEmpty && current.width + size.width > maxWidth {
                rows.append(current)
                current = Row()
            }
            current.items.append(RowItem(subview: subview, size: size))
            current.width += size.width
            current.height = max(current.height, size.height)
        }
        if !current.items.isEmpty {
            rows.append(current)
        }
        return rows
    }
}
