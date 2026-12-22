import Foundation
import os

public enum Redaction {
    public static func redact(_ value: String) -> String {
        var result = value
        for pattern in [#"[A-Z0-9._%+\-]+@[A-Z0-9.\-]+\.[A-Z]{2,}"#, #"sk-[A-Za-z0-9_\-]+"#, #"eyJ[A-Za-z0-9_.\-]+"#, #"[A-Za-z0-9]{40,}"#] {
            result = result.replacingOccurrences(of: pattern, with: "[redacted]", options: [.regularExpression, .caseInsensitive])
        }
        return result
    }
}
public enum Log {
    private static let logger = Logger(subsystem: "com.jbd.AIUsage", category: "refresh")
    private static let historyLogger = Logger(subsystem: "com.jbd.AIUsage", category: "history")
    public static func refresh(account: Account, error: ErrorKind? = nil, windows: Int = 0) {
        // macOS drops info messages within minutes: failures must still be there when someone looks.
        logger.log(level: error == nil ? .info : .default, "provider=\(account.provider.rawValue, privacy: .public) account=\(account.id.uuidString, privacy: .public) result=\(error?.rawValue ?? "ok", privacy: .public) windows=\(windows)")
    }
    /// Fixed operation description: never a path or a line content.
    public static func history(_ message: String) {
        historyLogger.info("\(message, privacy: .public)")
    }
}
