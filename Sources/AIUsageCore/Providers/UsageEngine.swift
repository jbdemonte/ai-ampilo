import Foundation

public enum FetchOutcome: Sendable {
    case success(AccountUsage), failure(ProviderFailure), missing, skipped(TimeInterval)
}
public actor UsageEngine {
    private let codex: any UsageProvider
    private let claude: ClaudeProvider
    private let grok: any UsageProvider = GrokProvider()
    private let copilot: any UsageProvider = CopilotProvider()
    private let gemini: any UsageProvider = GeminiProvider()
    private let cursor: any UsageProvider = CursorProvider()
    private let deepseek: any UsageProvider
    private let server: ServerProvider
    private let serverPauses: ServerOriginPauses
    private let locator: BinaryLocator
    private let renewer: any CredentialRenewing
    private var gates: [UUID: RateGate] = [:]
    private var renewalTasks: [UUID: (id: UUID, task: Task<RenewalResult, Never>)] = [:]
    private var stopping = false
    public init(codex: any UsageProvider = CodexProvider(), claude: ClaudeProvider = ClaudeProvider(), locator: BinaryLocator = BinaryLocator(), renewer: any CredentialRenewing = ClaudeDelegatedRefresh(), deepseek: any UsageProvider = DeepSeekProvider(), server: ServerProvider = ServerProvider(), serverPauses: ServerOriginPauses = .shared) {
        self.codex = codex; self.claude = claude; self.locator = locator; self.renewer = renewer; self.deepseek = deepseek
        self.server = server; self.serverPauses = serverPauses
    }
    private func gate(_ account: Account) -> RateGate {
        if let gate = gates[account.id] { return gate }
        let gate = RateGate(provider: account.provider); gates[account.id] = gate; return gate
    }
    public func refresh(account: Account, settings: Settings, reason: RefreshReason,
                        creditsStillEnabled: @escaping @Sendable () async -> Bool = { true }) async -> FetchOutcome {
        if account.provider == .cursor && account.cursorWebUsageEnabled != true { return .failure(.init(.permissionRequired)) }
        if account.provider == .server { return await refreshServer(account: account, settings: settings, reason: reason) }
        let gate = gate(account)
        guard await gate.begin(reason) else {
            // The account editor retries with .account; the popover's Refresh button uses .manual.
            let retryReason: RefreshReason = reason == .account ? .account : .manual
            return .skipped(await gate.remaining(for: retryReason))
        }
        let binary: String
        if account.provider.usesAPIKey {
            binary = ""
        } else if let located = await locator.locate(account.provider, override: settings.binaryOverride(account.provider)) {
            binary = located
        } else {
            await gate.finish(interval: settings.interval); return .missing
        }
        do {
            let provider: any UsageProvider = switch account.provider {
            case .claude: claude; case .codex: codex; case .gemini: gemini; case .grok: grok; case .copilot: copilot; case .cursor: cursor; case .deepseek: deepseek; case .server: server
            }
            let deadline = AwakeClock.now + .seconds(45)
            let usage = try await Self.limited(until: deadline) { [claude] in
                if account.provider == .claude, settings.subscriptionCreditsEnabled {
                    let credits = ClaudeProvider.CreditRequest(gate: gate, deadline: deadline, stillEnabled: creditsStillEnabled)
                    return try await claude.fetch(account: account, binary: binary, includeExtras: settings.extraUsage,
                                                  forceIdentity: reason == .account, credits: credits)
                }
                return try await provider.fetch(account: account, binary: binary, includeExtras: settings.extraUsage, forceIdentity: reason == .account)
            }
            await gate.finish(interval: settings.interval); Log.refresh(account: account, windows: usage.windows.count)
            return .success(usage)
        } catch {
            let failure = Self.failure(error)
            await gate.finish(error: failure, interval: settings.interval); Log.refresh(account: account, error: failure.kind)
            return .failure(failure)
        }
    }
    /// The Mac woke or came back online while this account was being read.
    public func connectivityRestored(_ account: Account) async { await gate(account).connectivityRestored() }
    /// The answer of `read`, or a timeout. Once cancelled, only `read` decides: its answer may carry a
    /// pause asked by the provider, which the interrupted timer must not hide.
    static func limited<T: Sendable>(until deadline: AwakeClock.Instant, _ read: @escaping @Sendable () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T?.self) { group in
            group.addTask { try await read() }
            group.addTask {
                do { try await Task.sleep(until: deadline, clock: .suspending) } catch { return nil }
                throw ErrorKind.timeout
            }
            defer { group.cancelAll() }
            while let answer = try await group.next() { if let answer { return answer } }
            throw CancellationError()
        }
    }
    /// A read stopped on purpose is not a failure of the provider, whatever the transport reports: it
    /// must not delay the next one. A pause the provider already asked for still applies.
    static func failure(_ error: any Error, cancelled: Bool = Task.isCancelled) -> ProviderFailure {
        let failure = error as? ProviderFailure ?? ProviderFailure(error as? ErrorKind ?? .process)
        return cancelled && failure.kind != .rateLimited && failure.kind != .policy ? ProviderFailure(.cancelled) : failure
    }
    /// Server accounts: a shared-origin 429 pause is checked before the account's own gate, so a
    /// paused origin skips without consuming the account's rate window. The 45 s backstop stays.
    private func refreshServer(account: Account, settings: Settings, reason: RefreshReason) async -> FetchOutcome {
        guard account.provider == .server, let config = account.server else { return .failure(.init(.invalidConfig)) }
        if let origin = config.origin {
            let remaining = await serverPauses.remaining(for: origin)
            if remaining > 0 { return .skipped(remaining) }
        }
        let gate = gate(account)
        guard await gate.begin(reason) else {
            let retryReason: RefreshReason = reason == .account ? .account : .manual
            return .skipped(await gate.remaining(for: retryReason))
        }
        do {
            let result = try await Self.limited(until: .now + .seconds(ServerProvider.budget)) { [server] in
                try await server.fetchResult(account: account)
            }
            if let limitation = result.limitation {
                await gate.applyLimitation(retryAfter: limitation.retryAfter)
            }
            await gate.finish(interval: settings.interval); Log.refresh(account: account, windows: result.usage.windows.count)
            return .success(result.usage)
        } catch {
            let failure = Self.failure(error)
            await gate.finish(error: failure, interval: settings.interval); Log.refresh(account: account, error: failure.kind)
            return .failure(failure)
        }
    }
    public func renew(account: Account, settings: Settings) async -> RenewalResult {
        guard !stopping, !Task.isCancelled, account.provider == .claude else { return .deferred }
        if let job = renewalTasks[account.id] { return await job.task.value }
        guard let binary = await locator.locate(.claude, override: settings.binaryOverride(.claude)),
              let (start, rejected) = try? await claude.renewalContext(account: account),
              !stopping, !Task.isCancelled else { return .deferred }
        if let job = renewalTasks[account.id] { return await job.task.value }
        let id = UUID()
        let task = Task<RenewalResult, Never> {
            let result = await renewer.renew(account: account, binary: binary, startingHash: start, rejectedHash: rejected)
            guard !Task.isCancelled else { return .deferred }
            guard result == .succeeded else { return result }
            // Both an expired credential and a rejected request leave usage unread.
            await gate(account).authorizeRenewedRetry()
            return .succeeded
        }
        renewalTasks[account.id] = (id, task)
        let success = await task.value
        if renewalTasks[account.id]?.id == id { renewalTasks[account.id] = nil }
        return success
    }
    public func cancel(_ id: UUID) { renewalTasks[id]?.task.cancel() }
    public func stop() async {
        stopping = true
        let tasks = renewalTasks.values.map(\.task)
        for task in tasks { task.cancel() }
        for task in tasks { _ = await task.value }
        renewalTasks.removeAll()
    }
}
