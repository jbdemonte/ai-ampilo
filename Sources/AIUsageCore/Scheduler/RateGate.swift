import Foundation

public enum RefreshReason: Sendable { case scheduled, manual, popover, wake, network, account, renewed }
public actor RateGate {
    private var lastStart: Date?
    private var hardUntil = Date.distantPast
    private var softUntil = Date.distantPast
    private var failures = 0
    /// The last failure may only reflect a sleeping or offline Mac, not a refusal by the provider.
    private var connectivityFailure = false
    /// The Mac woke or came back online while a reading was running.
    private var restoredDuringRead = false
    /// A CLI that needs the network often just exits without it, hence `.process`.
    private static let connectivityErrors: Set<ErrorKind> = [.network, .timeout, .process]
    private var busy = false
    private var retryCredit = false
    private let minimum: TimeInterval
    private let now: @Sendable () -> Date
    private let jitter: @Sendable () -> Double
    public init(provider: Provider, now: @escaping @Sendable () -> Date = Date.init, jitter: @escaping @Sendable () -> Double = { Double.random(in: 0...1) }) {
        minimum = provider.minimumInterval; self.now = now; self.jitter = jitter
    }
    public func authorizeRenewedRetry() { retryCredit = true }
    /// A rate limit reported alongside otherwise successful reads: extends the hard
    /// pause without counting toward the failure backoff.
    public func applyLimitation(retryAfter: TimeInterval?) {
        let until = now().addingTimeInterval(max(600, retryAfter ?? 600) * (1 + jitter() * 0.1))
        hardUntil = max(hardUntil, until)
    }
    func applyPolicyPause() { hardUntil = max(hardUntil, now().addingTimeInterval(21600)) }
    public func begin(_ reason: RefreshReason) -> Bool {
        let date = now()
        // Even when the minimum interval refuses this read, so that the next scheduled one runs.
        if reason == .wake || reason == .network { connectivityRestored() }
        guard !busy, date >= hardUntil else { return false }
        let exception = reason == .renewed && retryCredit
        guard exception || lastStart.map({ date.timeIntervalSince($0) >= minimum }) ?? true else { return false }
        guard reason == .manual || exception || date >= softUntil else { return false }
        busy = true; lastStart = date; retryCredit = false
        return true
    }
    /// Failures from before the Mac woke or came back online say nothing about now.
    func connectivityRestored() {
        restoredDuringRead = busy
        guard connectivityFailure else { return }
        connectivityFailure = false; failures = 0; softUntil = .distantPast
    }
    public func finish(error: ProviderFailure? = nil, interval: TimeInterval) {
        busy = false
        let startedBeforeRestore = restoredDuringRead
        restoredDuringRead = false
        guard let error else { failures = 0; softUntil = .distantPast; connectivityFailure = false; return }
        switch error.kind {
        case .rateLimited: hardUntil = now().addingTimeInterval(max(600, error.retryAfter ?? 600) * (1 + jitter() * 0.1))
        case .policy: applyPolicyPause()
        case .network, .server, .timeout, .process, .accessDenied:
            let connectivity = Self.connectivityErrors.contains(error.kind)
            guard !(connectivity && startedBeforeRestore) else { return }
            failures += 1
            connectivityFailure = connectivity
            softUntil = now().addingTimeInterval(Backoff.delay(interval: interval, failures: failures, jitter: jitter()))
        default: break
        }
    }
    public func remaining(for reason: RefreshReason = .manual) -> TimeInterval {
        let minimumUntil = lastStart?.addingTimeInterval(minimum) ?? .distantPast
        let retry = reason == .renewed && retryCredit
        let deadline = max(hardUntil, retry ? .distantPast : minimumUntil,
                           reason == .manual || retry ? .distantPast : softUntil)
        return max(0, deadline.timeIntervalSince(now()))
    }
}
public enum Backoff {
    public static func delay(interval: TimeInterval, failures: Int, jitter: Double) -> TimeInterval {
        min(max(60, interval) * pow(2, Double(min(10, max(0, failures)))), 3600) * (0.9 + 0.2 * jitter)
    }
}
public actor RefreshScheduler {
    private var task: Task<Void, Never>?
    public init() {}
    public func start(interval: TimeInterval, action: @escaping @Sendable () async -> Void) {
        task?.cancel()
        task = Task {
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(max(60, interval))) } catch { break }
                await action()
            }
        }
    }
    public func stop() { task?.cancel(); task = nil }
}
