import Foundation
import SQLite3

public struct StudyItem: Identifiable, Sendable {
    public let id: String
    public let original: String
    public let example: String
    public let answer: String
    public let saved: Date

    public init(_ capture: CapturedContext, answer: String, saved: Date = Date()) {
        original = capture.selection.trimmingCharacters(in: .whitespacesAndNewlines)
        self.answer = answer
        self.saved = saved
        let text = capture.context
        var excerpt = ""
        if let range = text.range(of: original), !original.isEmpty {
            let delimiters = CharacterSet(charactersIn: ".!?。！？\n\r")
            let before = text[..<range.lowerBound].suffix(180)
            let after = text[range.upperBound...].prefix(180)
            let start = before.rangeOfCharacter(from: delimiters, options: .backwards)?.upperBound ?? before.startIndex
            let end = after.rangeOfCharacter(from: delimiters)?.upperBound ?? after.endIndex
            excerpt = String(text[start..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        example = excerpt == original ? "" : excerpt
        // Keep different senses and case-sensitive names distinct.
        let words = [original, example].map { $0.split(whereSeparator: \.isWhitespace).joined(separator: " ").precomposedStringWithCanonicalMapping }
        id = "\(words[0].utf8.count):" + words.joined()
    }

    public init?(regionBlocks: [LayoutTextBlock]) {
        let blocks = regionBlocks.filter { !$0.source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard !blocks.isEmpty else { return nil }
        let source = blocks.map { LayoutTextBlock.plainCopyText($0.source) }.joined(separator: "\n")
        guard !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let translation = blocks.map { LayoutTextBlock.plainCopyText($0.translation) }.joined(separator: "\n")
        self.init(CapturedContext(selection: source, context: source, sourceApp: "", limited: true),
                  answer: translation)
    }

    fileprivate init(id: String, original: String, example: String, answer: String, saved: Date) {
        self.id = id
        self.original = original
        self.example = example
        self.answer = answer
        self.saved = saved
    }
}

public actor Favorites {
    private let db: OpaquePointer

    public init(path: String) throws {
        var connection: OpaquePointer?
        guard sqlite3_open(path, &connection) == SQLITE_OK, let connection else {
            sqlite3_close(connection)
            throw CocoaError(.fileWriteUnknown)
        }
        do {
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
            let schema = """
            PRAGMA busy_timeout=1500;
            PRAGMA cache_size=-512;
            CREATE TABLE IF NOT EXISTS favorites (
              id TEXT PRIMARY KEY, original TEXT NOT NULL, example TEXT NOT NULL,
              answer TEXT NOT NULL, saved REAL NOT NULL);
            CREATE INDEX IF NOT EXISTS favorites_date ON favorites(saved DESC);
            """
            guard sqlite3_exec(connection, schema, nil, nil, nil) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
        } catch {
            sqlite3_close(connection)
            throw error
        }
        db = connection
    }
    deinit { sqlite3_close(db) }

    private func run<T>(_ sql: String, _ values: [String], read: (OpaquePointer) throws -> T) throws -> T {
        var query: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &query, nil) == SQLITE_OK, let query else { throw CocoaError(.fileReadUnknown) }
        defer { sqlite3_finalize(query) }
        for (offset, value) in values.enumerated() {
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            guard sqlite3_bind_text(query, Int32(offset + 1), value, Int32(value.utf8.count), transient) == SQLITE_OK else {
                throw CocoaError(.fileWriteUnknown)
            }
        }
        return try read(query)
    }

    private func write(_ sql: String, _ values: [String]) throws {
        try run(sql, values) { query in
            guard sqlite3_step(query) == SQLITE_DONE else { throw CocoaError(.fileWriteUnknown) }
        }
    }

    public func save(_ item: StudyItem) throws {
        guard !item.original.isEmpty else { throw CocoaError(.fileWriteInvalidFileName) }
        try write("""
            INSERT INTO favorites VALUES(?,?,?,?,?) ON CONFLICT(id) DO UPDATE SET
            answer=excluded.answer WHERE favorites.answer='' AND excluded.answer<>''
            """, [item.id, item.original, item.example, item.answer, String(item.saved.timeIntervalSince1970)])
    }

    public func remove(_ id: String) throws {
        try write("DELETE FROM favorites WHERE id=?", [id])
    }

    public func contains(_ id: String) throws -> Bool {
        try run("SELECT 1 FROM favorites WHERE id=?", [id]) { query in
            switch sqlite3_step(query) {
            case SQLITE_ROW: return true
            case SQLITE_DONE: return false
            default: throw CocoaError(.fileReadUnknown)
            }
        }
    }

    public func fillMissingAnswer(_ answer: String, for id: String) throws -> Bool {
        try write("UPDATE favorites SET answer=? WHERE id=? AND answer=''", [answer, id])
        return sqlite3_changes(db) > 0
    }

    public func items(search: String = "", since: Date = .distantPast) throws -> [StudyItem] {
        let filter = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return try run("SELECT * FROM favorites WHERE saved>=? ORDER BY saved DESC,rowid DESC", [String(since.timeIntervalSince1970)]) { query in
            func field(_ index: Int32) -> String {
                let bytes = UnsafeBufferPointer(start: sqlite3_column_text(query, index), count: Int(sqlite3_column_bytes(query, index)))
                return String(decoding: bytes, as: UTF8.self)
            }
            var results: [StudyItem] = []
            while true {
                try Task.checkCancellation()
                switch sqlite3_step(query) {
                case SQLITE_ROW:
                    let original = field(1), example = field(2), answer = field(3)
                    if filter.isEmpty || [original, example, answer].contains(where: { $0.localizedStandardContains(filter) }) {
                        results.append(StudyItem(id: field(0), original: original, example: example, answer: answer,
                                                 saved: Date(timeIntervalSince1970: sqlite3_column_double(query, 4))))
                    }
                case SQLITE_DONE: return results
                default: throw CocoaError(.fileReadUnknown)
                }
            }
        }
    }
}

public enum StudyExport: String, Sendable {
    case csv, tsv

    public func render(_ items: [StudyItem], headings: [String]) -> String {
        func cell(_ value: String) -> String {
            let first = value.drop(while: \.isWhitespace).first
            let safe = first.map { "=+-@".contains($0) } == true ? "'" + value : value
            return "\"" + safe.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        func html(_ value: String) -> String {
            value.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
                .replacingOccurrences(of: "\t", with: " ").components(separatedBy: .newlines).joined(separator: "<br>")
        }
        switch self {
        case .csv:
            var result = "\u{feff}" + headings.map(cell).joined(separator: ",") + "\r\n"
            for item in items {
                let parts = AnswerParts.split(item.answer)
                let fields = [item.original, parts.meaning, parts.explanation, item.example, item.saved.ISO8601Format()]
                result += fields.map(cell).joined(separator: ",") + "\r\n"
            }
            return result
        case .tsv:
            var result = "#separator:tab\n#html:true\n"
            for item in items {
                let example = item.example.isEmpty ? "" : "<br><br><small>" + html(item.example) + "</small>"
                result += html(item.original) + example + "\t" + html(item.answer) + "\n"
            }
            return result
        }
    }
}
