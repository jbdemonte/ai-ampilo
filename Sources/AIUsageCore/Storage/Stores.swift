import Foundation

public struct AppPaths: Sendable {
    public let root: URL
    public init(root: URL? = nil) {
        self.root = root ?? ProcessInfo.processInfo.environment["AIUSAGE_DATA_DIR"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/AIUsage")
    }
    public func file(_ name: String) -> URL { root.appendingPathComponent(name) }
    public func prepare() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }
    public func write<T: Encodable>(_ value: T, to name: String) throws {
        try prepare()
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try save(encoder.encode(value), to: file(name))
    }
    /// Readable while the Mac is locked, like the history: an app launched behind a locked screen would
    /// otherwise find its own accounts unreadable.
    private func save(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
    public func read<T: Decodable>(_ type: T.Type, from name: String) throws -> T? {
        let url = file(name)
        let data: Data
        // Only a missing file is an absence: `fileExists` also says no when the folder cannot be opened.
        do { data = try Data(contentsOf: url) } catch CocoaError.fileReadNoSuchFile { return nil }
        let value = try JSONDecoder().decode(type, from: data)
        // Written by an earlier version with a class that locks with the screen: rewrite it as it is.
        let protection = (try? FileManager.default.attributesOfItem(atPath: url.path)[.protectionKey]) as? FileProtectionType
        if protection == .completeUnlessOpen || protection == .complete { try? save(data, to: url) }
        return value
    }
    public func validate(_ account: Account, among accounts: [Account]) throws {
        guard account.provider.supportsConfigDirectory || account.configDirMode == .cliDefault else { throw ErrorKind.invalidConfig }
        guard account.configDirMode == .cliDefault || account.configDir?.path.hasPrefix("/") == true else { throw ErrorKind.invalidConfig }
        if account.provider.isServer {
            guard let config = account.server else { throw ErrorKind.invalidConfig }
            _ = try config.effectiveURLs()
            if config.usesMetrics { _ = try MetricsSelection.forConfig(config) }
            return
        }
        // API-key and server providers may have several accounts: no config directory is shared.
        guard !account.provider.usesAPIKey else { return }
        let target = account.resolvedConfigDir.resolvingSymlinksInPath().standardizedFileURL
        guard !accounts.contains(where: { $0.id != account.id && $0.provider == account.provider && $0.resolvedConfigDir.resolvingSymlinksInPath().standardizedFileURL == target }) else { throw ErrorKind.invalidConfig }
    }
}

public struct CachedAccountUsage: Codable, Sendable {
    public var accountId: UUID
    public var windows: [UsageWindow]
    public var fetchedAt: Date
    public var source: String
    public var plan: String?
    public var tier: String?
    public var hashedIdentity: ProviderIdentity
    public var balances: [Balance]?
    public var balanceAvailable: Bool?
    public var subscriptionCredits: SubscriptionCredits?
    /// Last server reading, for the "dernière lecture" display after a restart. Optional: caches
    /// written before server accounts existed still decode.
    public var server: ServerSnapshot?
    public init(_ usage: AccountUsage, knownIdentity: ProviderIdentity? = nil) {
        accountId = usage.accountId; windows = usage.windows; fetchedAt = usage.fetchedAt; source = usage.source
        plan = usage.identity?.plan; tier = usage.identity?.tier
        hashedIdentity = knownIdentity ?? usage.providerIdentity.hashed
        balances = usage.balances; balanceAvailable = usage.balanceAvailable
        subscriptionCredits = usage.subscriptionCredits
        server = usage.server
    }
    public var restored: AccountUsage {
        .init(accountId: accountId, identity: .init(plan: plan, tier: tier), windows: windows, fetchedAt: fetchedAt, source: source,
              balances: balances, balanceAvailable: balanceAvailable, subscriptionCredits: subscriptionCredits, server: server)
    }
}
public struct CacheDocument: Codable, Sendable {
    public var version = 1
    public var accounts: [CachedAccountUsage] = []
    public var notifications = NotificationMemory()
    public init(accounts: [CachedAccountUsage] = [], notifications: NotificationMemory = .init()) { self.accounts = accounts; self.notifications = notifications }
}

public struct NotificationKey: Codable, Hashable, Sendable {
    public var accountId: UUID
    public var windowId: String
    public var cycle: Int64
    public var threshold: Int
}
public struct NotificationMemory: Codable, Sendable {
    public var sent: Set<NotificationKey> = []
    public var reconnect: [UUID: Date] = [:]
    public init() {}
    public mutating func purge(_ id: UUID) { sent = sent.filter { $0.accountId != id }; reconnect[id] = nil }
    /// The windows an alert can be about: reset still ahead, and one per id. Windows that share an id
    /// share its alert, so the most consumed one decides, then the one that resets last; otherwise
    /// each would rearm the alert of the other at every reading.
    public static func alertWindows(_ windows: [UsageWindow], now: Date) -> [UsageWindow] {
        var result: [UsageWindow] = []
        for window in windows where !window.unconfirmedReset(at: now) {
            guard let index = result.firstIndex(where: { $0.id == window.id }) else { result.append(window); continue }
            let kept = result[index]
            if (window.percent, window.resetsAt ?? .distantPast) > (kept.percent, kept.resetsAt ?? .distantPast) { result[index] = window }
        }
        return result
    }
    public mutating func candidates(usage: AccountUsage, thresholds: [Int], now: Date) -> [NotificationKey] {
        var result: [NotificationKey] = []
        // Local decay is a presentation only estimate: never rearm or emit notifications from it.
        for window in Self.alertWindows(usage.windows, now: now) {
            for threshold in thresholds {
                let prior = sent.filter { $0.accountId == usage.accountId && $0.windowId == window.id && $0.threshold == threshold }
                var cycle = window.resetsAt.map { Int64($0.timeIntervalSince1970) } ?? prior.map(\.cycle).max() ?? Int64(now.timeIntervalSince1970 / 86400)
                // A reset computed from a rounded "resets in 2h 10m" moves a little at every reading.
                if let same = prior.first(where: { abs($0.cycle - cycle) <= 300 }) { cycle = same.cycle }
                // A cycle that has not ended stays known: of two windows with one id, either may lead.
                sent.subtract(prior.filter {
                    window.percent < Double(threshold - 10) || ($0.cycle != cycle && $0.cycle <= Int64(now.timeIntervalSince1970))
                })
                let key = NotificationKey(accountId: usage.accountId, windowId: window.id, cycle: cycle, threshold: threshold)
                if window.percent >= Double(threshold), !sent.contains(key) { result.append(key) }
            }
        }
        return result
    }
    public mutating func mark(_ key: NotificationKey) { sent.insert(key) }
}

public struct DiagnosticReport: Encodable, Sendable {
    public struct Entry: Encodable, Sendable {
        public var id: UUID
        public var provider: Provider
        public var emailHash: String?
        public var state: String
        public var fetchedAt: Date?
        public init(account: Account, state: AccountState?) {
            id = account.id; provider = account.provider; self.state = state?.category ?? "unread"
            emailHash = state?.usage?.identity?.email.map { digest($0, length: 6) }; fetchedAt = state?.usage?.fetchedAt
        }
    }
    public var appVersion = "1.1.0"
    public var generatedAt = Date()
    public var osVersion = ProcessInfo.processInfo.operatingSystemVersionString
    public var binaryPaths: [String: String]
    public var cliVersions: [String: String]
    public var accounts: [Entry]
    public init(binaryPaths: [String: String], cliVersions: [String: String], accounts: [Entry]) {
        self.binaryPaths = binaryPaths.mapValues(Redaction.redact); self.cliVersions = cliVersions; self.accounts = accounts
    }
}
