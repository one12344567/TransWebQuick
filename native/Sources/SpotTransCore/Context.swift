import Foundation

public struct ParagraphBatch: Equatable, Sendable {
    public let id: String
    public let text: String
    public init(id: String, text: String) {
        self.id = id
        self.text = text
    }
}

public struct SelectionSnapshot: Equatable, Sendable {
    public let selection: String
    public let context: String
    public let beforeContext: String
    public let afterContext: String
    public let sourceApp: String
    public let processID: Int32
    public let windowID: Int?
    public let windowTitle: String?
    public let generation: UUID
    public let limited: Bool
    public let isOversized: Bool
    public let totalScalars: Int
    public let totalUTF16Units: Int
    public let paragraphBatches: [ParagraphBatch]
    public let rangeDisclosure: String?
    public let sceneLabels: [String]

    public init(
        selection: String,
        context: String,
        beforeContext: String = "",
        afterContext: String = "",
        sourceApp: String,
        processID: Int32 = 0,
        windowID: Int? = nil,
        windowTitle: String? = nil,
        generation: UUID = UUID(),
        limited: Bool,
        isOversized: Bool = false,
        totalScalars: Int? = nil,
        totalUTF16Units: Int? = nil,
        paragraphBatches: [ParagraphBatch] = [],
        rangeDisclosure: String? = nil,
        sceneLabels: [String] = []
    ) {
        self.selection = selection
        self.context = context
        self.beforeContext = beforeContext
        self.afterContext = afterContext
        self.sourceApp = sourceApp
        self.processID = processID
        self.windowID = windowID
        self.windowTitle = windowTitle
        self.generation = generation
        self.limited = limited
        self.isOversized = isOversized
        self.totalScalars = totalScalars ?? selection.unicodeScalars.count
        self.totalUTF16Units = totalUTF16Units ?? selection.utf16.count
        self.paragraphBatches = paragraphBatches.isEmpty ? [ParagraphBatch(id: "p1", text: selection)] : paragraphBatches
        self.rangeDisclosure = rangeDisclosure
        self.sceneLabels = sceneLabels
    }

    public func asCapturedContext() -> CapturedContext {
        CapturedContext(
            selection: selection,
            context: context,
            sourceApp: sourceApp,
            limited: limited,
            beforeContext: beforeContext,
            afterContext: afterContext,
            processID: processID,
            windowID: windowID,
            generation: generation,
            isOversized: isOversized,
            totalScalars: totalScalars,
            totalUTF16Units: totalUTF16Units,
            paragraphBatches: paragraphBatches,
            rangeDisclosure: rangeDisclosure,
            sceneLabels: sceneLabels
        )
    }
}

public struct CapturedContext: Sendable, Equatable {
    public let selection: String
    public let context: String
    public let sourceApp: String
    public let limited: Bool
    public let beforeContext: String
    public let afterContext: String
    public let processID: Int32
    public let windowID: Int?
    public let generation: UUID
    public let isOversized: Bool
    public let totalScalars: Int
    public let totalUTF16Units: Int
    public let paragraphBatches: [ParagraphBatch]
    public let rangeDisclosure: String?
    public let sceneLabels: [String]

    public init(
        selection: String,
        context: String,
        sourceApp: String,
        limited: Bool,
        beforeContext: String = "",
        afterContext: String = "",
        processID: Int32 = 0,
        windowID: Int? = nil,
        generation: UUID = UUID(),
        isOversized: Bool = false,
        totalScalars: Int? = nil,
        totalUTF16Units: Int? = nil,
        paragraphBatches: [ParagraphBatch] = [],
        rangeDisclosure: String? = nil,
        sceneLabels: [String] = []
    ) {
        self.selection = selection
        self.context = context
        self.sourceApp = sourceApp
        self.limited = limited
        self.beforeContext = beforeContext
        self.afterContext = afterContext
        self.processID = processID
        self.windowID = windowID
        self.generation = generation
        self.isOversized = isOversized
        self.totalScalars = totalScalars ?? selection.unicodeScalars.count
        self.totalUTF16Units = totalUTF16Units ?? selection.utf16.count
        self.paragraphBatches = paragraphBatches.isEmpty ? [ParagraphBatch(id: "p1", text: selection)] : paragraphBatches
        self.rangeDisclosure = rangeDisclosure
        self.sceneLabels = sceneLabels
    }

    public func strippingContext() -> CapturedContext {
        CapturedContext(
            selection: selection,
            context: selection,
            sourceApp: sourceApp,
            limited: true,
            beforeContext: "",
            afterContext: "",
            processID: processID,
            windowID: windowID,
            generation: generation,
            isOversized: isOversized,
            totalScalars: totalScalars,
            totalUTF16Units: totalUTF16Units,
            paragraphBatches: paragraphBatches,
            rangeDisclosure: rangeDisclosure,
            sceneLabels: []
        )
    }
}

public enum ContextBuilder {
    public static let standardScalarLimit = 1000
    public static let standardUTF16Limit = 2000

    public static func make(selection: String, surrounding: String?, sourceApp: String) -> CapturedContext? {
        make(selection: selection, surrounding: surrounding, selectionUTF16Range: nil, sourceApp: sourceApp)
    }

    /// Builds a bounded CapturedContext (<= 1000 scalars). Uses `selectionUTF16Range` when valid;
    /// if absent and `selection` appears multiple times in `surrounding`, refuses to guess and returns `limited: true`.
    public static func make(
        selection: String,
        surrounding: String?,
        selectionUTF16Range: NSRange?,
        sourceApp: String
    ) -> CapturedContext? {
        let selected = selection.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !selected.isEmpty, selected.unicodeScalars.count <= standardScalarLimit else { return nil }
        let resolved = resolveSurrounding(selected: selected, rawSelection: selection, surrounding: surrounding, selectionUTF16Range: selectionUTF16Range)
        return CapturedContext(
            selection: selected,
            context: resolved.context,
            sourceApp: sourceApp,
            limited: resolved.limited,
            beforeContext: resolved.before,
            afterContext: resolved.after
        )
    }

    /// Builds a full SelectionSnapshot without silent truncation when exceeding 1000 scalars / 2000 UTF-16 units.
    public static func makeSnapshot(
        selection: String,
        surrounding: String?,
        selectionUTF16Range: NSRange? = nil,
        sourceApp: String,
        processID: Int32 = 0,
        windowID: Int? = nil,
        windowTitle: String? = nil,
        generation: UUID = UUID(),
        sceneLabels: [String] = []
    ) -> SelectionSnapshot? {
        let selected = selection.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !selected.isEmpty else { return nil }
        let scalars = selected.unicodeScalars.count
        let utf16 = selected.utf16.count
        let isOversized = scalars > standardScalarLimit || utf16 > standardUTF16Limit
        let batches = buildParagraphBatches(from: selected)
        let resolved = resolveSurrounding(selected: selected, rawSelection: selection, surrounding: surrounding, selectionUTF16Range: selectionUTF16Range)
        let disclosure: String? = isOversized
            ? "选区共 \(scalars) 字符（\(utf16) UTF-16 单元），已超出单次 1000 字符上限；将按 \(batches.count) 个段落分批完整发送，不截断原文。"
            : nil
        return SelectionSnapshot(
            selection: selected,
            context: resolved.context,
            beforeContext: resolved.before,
            afterContext: resolved.after,
            sourceApp: sourceApp,
            processID: processID,
            windowID: windowID,
            windowTitle: windowTitle,
            generation: generation,
            limited: resolved.limited,
            isOversized: isOversized,
            totalScalars: scalars,
            totalUTF16Units: utf16,
            paragraphBatches: batches,
            rangeDisclosure: disclosure,
            sceneLabels: sceneLabels
        )
    }

    private static func resolveSurrounding(
        selected: String,
        rawSelection: String,
        surrounding: String?,
        selectionUTF16Range: NSRange?
    ) -> (context: String, before: String, after: String, limited: Bool) {
        guard let surrounding, !surrounding.isEmpty else {
            return (selected, "", "", true)
        }

        var matchedRange: Range<String.Index>?
        if let nsRange = selectionUTF16Range,
           nsRange.location >= 0,
           nsRange.length > 0,
           let swiftRange = Range(nsRange, in: surrounding) {
            let candidate = String(surrounding[swiftRange])
            if candidate == rawSelection || candidate.trimmingCharacters(in: .whitespacesAndNewlines) == selected {
                matchedRange = swiftRange
            }
        }

        if matchedRange == nil {
            // Only use substring search if `selected` is unique in `surrounding`.
            // Duplicate words without a valid UTF-16 offset must NOT guess the first occurrence.
            if let first = surrounding.range(of: selected) {
                let second = surrounding.range(of: selected, range: first.upperBound..<surrounding.endIndex)
                if second == nil {
                    matchedRange = first
                }
            }
        }

        guard let range = matchedRange else {
            return (selected, "", "", true)
        }

        let before = String(surrounding[..<range.lowerBound].suffix(600))
        let after = String(surrounding[range.upperBound...].prefix(1200))
        let limited = before.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && after.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return (before + selected + after, before, after, limited)
    }

    public static func buildParagraphBatches(from text: String, maxBatchScalars: Int = 900) -> [ParagraphBatch] {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        let rawParagraphs = normalized.components(separatedBy: "\n\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let paragraphs = rawParagraphs.isEmpty ? [normalized.trimmingCharacters(in: .whitespacesAndNewlines)] : rawParagraphs
        var result: [ParagraphBatch] = []
        var index = 1
        for para in paragraphs {
            if para.unicodeScalars.count <= maxBatchScalars {
                result.append(ParagraphBatch(id: "p\(index)", text: para))
                index += 1
            } else {
                // Split oversized single paragraph along sentence or line boundaries without dropping text.
                var current = ""
                let units = para.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "\n" })
                for unit in units {
                    let piece = String(unit)
                    if !current.isEmpty && (current.unicodeScalars.count + piece.unicodeScalars.count + 1) > maxBatchScalars {
                        result.append(ParagraphBatch(id: "p\(index)", text: current))
                        index += 1
                        current = piece
                    } else {
                        current = current.isEmpty ? piece : (current + "\n" + piece)
                    }
                }
                if !current.isEmpty {
                    result.append(ParagraphBatch(id: "p\(index)", text: current))
                    index += 1
                }
            }
        }
        return result
    }
}
public enum AnswerParts {
    public static func split(_ text: String) -> (meaning: String, explanation: String) {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        guard let range = normalized.range(of: "\n\n") else { return (normalized, "") }
        return (String(normalized[..<range.lowerBound]), String(normalized[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines))
    }
}
public struct SSEParser {
    private var data: [String] = []
    public init() {}
    public mutating func line(_ line: String) -> String? {
        if line.isEmpty {
            defer { data.removeAll(keepingCapacity: true) }
            return data.isEmpty ? nil : data.joined(separator: "\n")
        }
        if line.hasPrefix("data:") {
            var value = String(line.dropFirst(5)); if value.first == " " { value.removeFirst() }
            data.append(value)
        }
        return nil
    }
}
