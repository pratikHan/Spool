import Foundation
import os

public enum LogLevel: Int, Sendable, Comparable, CaseIterable {
    /// Every download and loading request. Noisy; for debugging.
    case debug
    /// Cache lifecycle: entries created, evicted, removed, revalidated.
    case info
    /// Something failed but Spool recovered, e.g. a revalidation offline or a corrupt entry replaced.
    case warning
    /// Something failed that a player or prefetch will notice.
    case error

    public static func < (lhs: LogLevel, rhs: LogLevel) -> Bool { lhs.rawValue < rhs.rawValue }
}

extension Spool {
    /// Writes to the unified logging system (Console.app, `log stream`), subsystem "Spool".
    public static let systemLogHandler: @Sendable (LogLevel, String) -> Void = { level, message in
        let logger = Logger(subsystem: "Spool", category: "cache")
        // URLs are logged without their query strings, so marking messages public doesn't leak tokens.
        switch level {
        case .debug: logger.debug("\(message, privacy: .public)")
        case .info: logger.info("\(message, privacy: .public)")
        case .warning: logger.warning("\(message, privacy: .public)")
        case .error: logger.error("\(message, privacy: .public)")
        }
    }
}

/// Spool's internal logger. Messages are only built when their level is enabled.
struct Log: Sendable {
    static let off = Log(level: nil, handler: { _, _ in })

    /// The lowest level passed to `handler`, or nil when logging is off.
    let level: LogLevel?
    let handler: @Sendable (LogLevel, String) -> Void

    func callAsFunction(_ level: LogLevel, _ message: @autoclosure () -> String) {
        guard let minimum = self.level, level >= minimum else { return }
        handler(level, message())
    }
}

extension URL {
    /// The URL without its query or fragment, which often hold signed tokens.
    var logDescription: String {
        var components = URLComponents(url: self, resolvingAgainstBaseURL: false)
        components?.query = nil
        components?.fragment = nil
        components?.user = nil
        components?.password = nil
        return components?.string ?? "<url>"
    }
}

extension Range<Int> {
    /// Inclusive, like an HTTP range: "100-199".
    var logDescription: String { isEmpty ? "\(lowerBound)-" : "\(lowerBound)-\(upperBound - 1)" }
}
