import Foundation

public enum PrewarmState: String, Sendable, Equatable {
    case notStarted = "not_started"
    case warming = "warming"
    case ready = "ready"
    case failed = "failed"
}

public struct StageLatencyEntry: Sendable, Equatable {
    public let sessionID: UUID
    public let kind: String
    public let stage: String
    public let elapsedMs: Int
    public let width: Int?
    public let height: Int?
    public let status: String

    public init(
        sessionID: UUID,
        kind: String,
        stage: String,
        elapsedMs: Int,
        width: Int? = nil,
        height: Int? = nil,
        status: String = "ok"
    ) {
        self.sessionID = sessionID
        self.kind = kind
        self.stage = stage
        self.elapsedMs = elapsedMs
        self.width = width
        self.height = height
        self.status = status
    }

    /// Formats a privacy-safe diagnostic line. Never includes raw text, context, or credentials.
    public var logLine: String {
        let dim = (width != nil && height != nil) ? " \(width!)x\(height!)" : ""
        return "[\(sessionID.uuidString.prefix(8))] \(kind).\(stage) \(elapsedMs)ms\(dim) status=\(status)"
    }
}

/// Bounded in-memory privacy-safe latency log. Stores only stage names, durations, dimensions, status, and random session IDs.
public actor StageDiagnostics {
    public static let shared = StageDiagnostics()
    private var entries: [StageLatencyEntry] = []
    private let capacity = 400

    public init() {}

    public func record(_ entry: StageLatencyEntry) {
        if entries.count >= capacity {
            entries.removeFirst(entries.count - capacity + 1)
        }
        entries.append(entry)
    }

    public func recent(limit: Int = 50) -> [StageLatencyEntry] {
        Array(entries.suffix(max(1, limit)))
    }

    public func entries(for sessionID: UUID) -> [StageLatencyEntry] {
        entries.filter { $0.sessionID == sessionID }
    }

    public func clear() {
        entries.removeAll()
    }
}
