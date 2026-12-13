import Foundation

/// Shared in-memory 429 pauses per normalized origin (scheme, host, effective port), so that
/// two server accounts pointing at the same origin respect each other's rate limit.
public actor ServerOriginPauses {
    public static let shared = ServerOriginPauses()
    /// RateGate's rule: at least 600 s, plus its jitter.
    public static let minimumPause: TimeInterval = 600
    private var until: [ServerOrigin: Date] = [:]
    private let now: @Sendable () -> Date
    private let jitter: @Sendable () -> Double

    public init(now: @escaping @Sendable () -> Date = Date.init,
                jitter: @escaping @Sendable () -> Double = { Double.random(in: 0...1) }) {
        self.now = now; self.jitter = jitter
    }

    /// Keeps the longest deadline for the origin.
    public func pause(_ origin: ServerOrigin, retryAfter: TimeInterval?) {
        let deadline = now().addingTimeInterval(max(Self.minimumPause, retryAfter ?? Self.minimumPause) * (1 + jitter() * 0.1))
        if let existing = until[origin], existing > deadline { return }
        until[origin] = deadline
    }

    public func remaining(for origin: ServerOrigin) -> TimeInterval {
        max(0, (until[origin] ?? .distantPast).timeIntervalSince(now()))
    }

    public func clear() { until.removeAll() }
}

/// The connection test has its own minimum of 10 s per origin and never consumes the first
/// refresh of an account.
public actor ServerTestThrottle {
    public static let shared = ServerTestThrottle()
    public static let minimum: TimeInterval = 10
    private var last: [ServerOrigin: Date] = [:]
    private let now: @Sendable () -> Date
    public init(now: @escaping @Sendable () -> Date = Date.init) { self.now = now }

    /// The time left before another test may reach this origin.
    public func remaining(for origin: ServerOrigin) -> TimeInterval {
        guard let last = last[origin] else { return 0 }
        return max(0, last.addingTimeInterval(Self.minimum).timeIntervalSince(now()))
    }

    /// Registers a test attempt at `date`; returns false when the origin was tested too recently.
    @discardableResult
    public func register(_ origin: ServerOrigin, at date: Date? = nil) -> Bool {
        let date = date ?? now()
        guard remaining(for: origin, at: date) == 0 else { return false }
        last[origin] = date
        return true
    }

    private func remaining(for origin: ServerOrigin, at date: Date) -> TimeInterval {
        guard let last = last[origin] else { return 0 }
        return max(0, last.addingTimeInterval(Self.minimum).timeIntervalSince(date))
    }

    public func clear() { last.removeAll() }
}