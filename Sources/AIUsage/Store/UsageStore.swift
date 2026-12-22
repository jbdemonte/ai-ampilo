import Foundation
import Observation
import AppKit
import Network
import UserNotifications
import AIUsageCore

/// Why a connection test could not run at all. The editor maps each case to a localized message.
enum ServerTestFailure: Error {
    case invalid
    case throttled(TimeInterval)
}

@MainActor @Observable final class UsageStore {
    var accounts: [Account] = []
    var states: [UUID: AccountState] = [:]
    var lastRefresh: Date?
    var now = Date()
    var settings = Settings() { didSet { if ready, settings != oldValue { settingsChanged(from: oldValue) } } }
    var storageError: String?
    var online = true
    var binaryPaths: [Provider: String] = [:]
    var versions: [Provider: String] = [:]
    var deferred: [UUID: Date] = [:]
    var manualDeferred: [UUID: Date] = [:]
    var identityChanged: [UUID: Date] = [:]
    var connecting: Set<UUID> = []
    var active: [UUID: Task<FetchOutcome, Never>] = [:]
    var historyRevision = 0
    private var renewals: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var editingAPIKeys: Set<UUID> = []
    @ObservationIgnored private var removingStoredKeys: Set<UUID> = []
    let paths: AppPaths
    @ObservationIgnored private let history: HistoryStore
    @ObservationIgnored private var lastHistoryMaintenance: Date?
    @ObservationIgnored private var demoCreatedAt = Date()
    @ObservationIgnored private var demoHistoryCleared = false
    @ObservationIgnored private let engine: UsageEngine
    @ObservationIgnored private let apiKeys: any APIKeyStoring
    @ObservationIgnored private let serverKeys: any APIKeyStoring
    @ObservationIgnored private let serverProvider: ServerProvider
    @ObservationIgnored private let apiAccountCoordinator: APIKeyAccountCoordinator
    @ObservationIgnored private var serverTestTasks: [UUID: Task<ServerTestResult, Error>] = [:]
    /// Overridden in the demo so no test ever reaches the network.
    @ObservationIgnored private var serverConnectionTester: ((ServerConfig, String?) async throws -> ServerTestResult)?
    @ObservationIgnored private let scheduler = RefreshScheduler()
    @ObservationIgnored private var knownIdentities: [UUID: ProviderIdentity] = [:] // hashes only
    @ObservationIgnored private var memory = NotificationMemory()
    @ObservationIgnored private var ready = false
    @ObservationIgnored private var monitor: NWPathMonitor?
    @ObservationIgnored private var wakeObserver: NSObjectProtocol?
    @ObservationIgnored private var clockTask: Task<Void, Never>?
    @ObservationIgnored private var wakeTask: Task<Void, Never>?
    /// Accounts whose latest reading may cross an alert threshold, checked one at a time.
    @ObservationIgnored private var alertQueue: [UUID] = []
    @ObservationIgnored private var alertTask: Task<Void, Never>?
    private enum StoredFile: String, CaseIterable { case settings = "settings.json", accounts = "accounts.json", cache = "cache.json" }
    /// Files not read yet, for example because the screen is locked. Writing one would erase what this
    /// app never saw, and lost accounts would then lose their history: each stays as it is until read.
    /// Meanwhile nothing is refreshed: the settings, last values and sent alerts are still unknown.
    private var unread = Set(StoredFile.allCases)
    /// The settings on screen are defaults, not the saved ones: changing them would be lost.
    var areSettingsUnread: Bool { unread.contains(.settings) }
    /// The list is empty because it is not loaded, not because there is no account.
    var areAccountsUnread: Bool { unread.contains(.accounts) }
    /// `storageError` comes from a failed read. Its text cannot tell: the language may change meanwhile.
    @ObservationIgnored private var showsReadError = false
    @ObservationIgnored private var unlockObserver: NSObjectProtocol?
    @ObservationIgnored private var recoveryTask: Task<Void, Never>?
    @ObservationIgnored private var detectionTask: Task<Void, Never>?
    @ObservationIgnored private var stopping = false
    @ObservationIgnored private var statuslineSource: DispatchSourceFileSystemObject?
    @ObservationIgnored private var statuslineDates: [UUID: Date] = [:]

    init(paths: AppPaths = UsageStore.defaultPaths, apiKeys: any APIKeyStoring = KeychainAPIKeyStore(), http: any HTTPClient = URLSessionHTTPClient(),
         serverKeys: any APIKeyStoring = ServerKeychainStore(), server: ServerProvider? = nil) {
        self.paths = paths
        self.apiKeys = apiKeys
        let server = server ?? ServerProvider(keys: serverKeys)
        self.serverKeys = serverKeys
        self.serverProvider = server
        self.history = HistoryStore(paths: paths)
        self.engine = UsageEngine(deepseek: DeepSeekProvider(keys: apiKeys, http: http), server: server)
        self.apiAccountCoordinator = APIKeyAccountCoordinator(keys: apiKeys)
        loadStoredData()
        maintainHistoryIfDue()
    }
    /// Reads the files not read yet: all of them at launch, then those that were locked.
    private func loadStoredData() {
        let pending = unread
        var failed = false
        func read<T: Decodable>(_ type: T.Type, _ file: StoredFile) -> T? {
            do {
                let value = try paths.read(type, from: file.rawValue)
                unread.remove(file)
                return value
            } catch {
                failed = true
                // Damaged settings or cache can be replaced. Accounts cannot: they may come from a newer version.
                if error is DecodingError, file != .accounts { unread.remove(file) }
                return nil
            }
        }
        // The language comes first and on its own: an unreadable accounts or cache file
        // must not discard the saved choice, and every text below is already translated.
        if pending.contains(.settings) {
            ready = false
            if let saved = read(Settings.self, .settings) { settings = saved }
            ready = true
            applyLanguage()
        }
        // Nothing is shown before the settings that may hide it: accounts wait for them, and the
        // cache, which means nothing alone, waits for its accounts.
        if pending.contains(.accounts), !unread.contains(.settings) {
            accounts = read([Account].self, .accounts) ?? []
            for account in accounts {
                do {
                    try paths.validate(account, among: accounts)
                    if account.provider.isServer, account.server?.bearer == true {
                        _ = try ServerKeychainStore().target(for: account)
                    }
                } catch {
                    if account.provider.isServer { states[account.id] = .error(L("Configuration invalide"), nil) } else { failed = true }
                }
            }
        }
        if pending.contains(.cache), !unread.contains(.accounts), let cache = read(CacheDocument.self, .cache) {
            memory.sent.formUnion(cache.notifications.sent)
            memory.reconnect.merge(cache.notifications.reconnect) { max($0, $1) }
            for item in cache.accounts where states[item.accountId] == nil && accounts.contains(where: { $0.id == item.accountId }) {
                states[item.accountId] = .stale(item.restored, reason: item.server == nil ? L("Identité non vérifiée") : L("Obsolète"))
                knownIdentities[item.accountId] = knownIdentities[item.accountId] ?? item.hashedIdentity
            }
        }
        if failed { storageError = ErrorKind.storage.message; showsReadError = true }
        else if unread.isEmpty { clearReadError() }
    }
    private func clearReadError() {
        if showsReadError { storageError = nil; showsReadError = false }
    }
    /// Reads again the files that were locked at launch. Returns true once, when the last one is read.
    func recoverStoredData() -> Bool {
        guard !unread.isEmpty, !stopping else { return false }
        loadStoredData()
        return unread.isEmpty
    }
    private func resumeAfterUnlock() {
        if recoverStoredData() { resume() }
    }
    /// What launch could not do before the last file was read.
    private func resume() {
        watchStatuslines()
        recoveryTask = Task { [weak self] in
            await self?.detectBinaries()
            guard !Task.isCancelled else { return }
            await self?.schedule()
            await self?.refresh(.scheduled)
        }
    }
    /// Retention and orphan cleanup, at launch then daily, whether or not refreshes succeed.
    /// A missing or unreadable accounts.json is not a list of accounts: nothing is deleted from it.
    private func maintainHistoryIfDue() {
        guard !isDemo, Date().timeIntervalSince(lastHistoryMaintenance ?? .distantPast) > 86400 else { return }
        // Read again now: the file may have been restored or repaired since launch.
        guard let persisted = try? paths.read([Account].self, from: "accounts.json") else {
            // Not a day lost: try again in five minutes.
            lastHistoryMaintenance = Date().addingTimeInterval(300 - 86400)
            return
        }
        lastHistoryMaintenance = Date()
        let history = history, ids = Set(accounts.map(\.id)).union(persisted.map(\.id))
        // Only the server files are size-capped; every other provider keeps its full retention.
        let serverIds = Set(persisted.filter { $0.provider == .server }.map(\.id))
        // Two years of samples take a moment to parse: not on the main thread.
        Task.detached(priority: .utility) { history.maintain(keeping: ids, serverKeeping: serverIds) }
    }
    var enabledAccounts: [Account] { accounts.filter(\.enabled) }
    var isRefreshing: Bool { !active.isEmpty }
    var allFailed: Bool { !enabledAccounts.isEmpty && enabledAccounts.allSatisfy { states[$0.id] != nil && states[$0.id]?.isOK == false } }

    func start() async {
        if isDemo { loadDemo(); return }
        // Files locked at launch are read as soon as the screen is unlocked. The clock below is the fallback.
        unlockObserver = DistributedNotificationCenter.default().addObserver(forName: .init("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in self?.resumeAfterUnlock() }
        }
        // The settings may name other CLIs: without them, detection waits for the unlock.
        if !areSettingsUnread {
            let detection = Task { await detectBinaries() }
            detectionTask = detection
            await detection.value
        }
        guard !stopping else { return }
        if accounts.isEmpty && storageError == nil && !FileManager.default.fileExists(atPath: paths.file("accounts.json").path) {
            commitAccounts(Provider.allCases.filter { $0.automaticallyAdded && binaryPaths[$0] != nil }.map { Account(provider: $0, label: L("Perso")) })
        }
        let monitor = NWPathMonitor(); self.monitor = monitor
        monitor.pathUpdateHandler = { [weak self] path in
            let satisfied = path.status == .satisfied
            Task { @MainActor [weak self] in
                guard let self else { return }; let wasOnline = self.online; self.online = satisfied
                if satisfied && !wasOnline { await self.refresh(.network) }
            }
        }
        monitor.start(queue: DispatchQueue(label: "com.jbd.AIUsage.network"))
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.wakeTask?.cancel()
                self.wakeTask = Task { [weak self] in
                    // Ten seconds awake: a Mac that sleeps again at once is not ready to read anything.
                    do { try await Task.sleep(for: .seconds(10), clock: .suspending) } catch { return }
                    await self?.refresh(.wake)
                }
            }
        }
        clockTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
                self?.now = Date()
                self?.resumeAfterUnlock()
                self?.maintainHistoryIfDue()
            }
        }
        await schedule()
        watchStatuslines()
        await refresh(.scheduled)
    }
    func detectBinaries() async {
        for provider in Provider.allCases where provider.requiresBinary {
            guard !Task.isCancelled, !stopping else { return }
            let path = await BinaryLocator().locate(provider, override: settings.binaryOverride(provider))
            binaryPaths[provider] = path
            if let path, let result = try? await ProcessRunner().run(path, arguments: ["--version"], timeout: 5) {
                let version = String(decoding: result.stdout, as: UTF8.self).components(separatedBy: .whitespacesAndNewlines).first { $0.range(of: #"^\d+\.\d+\.\d+$"#, options: .regularExpression) != nil }
                versions[provider] = version ?? "—"
            }
        }
    }
    private func settingsChanged(from previous: Settings) {
        if settings.language != previous.language { applyLanguage() }
        do {
            guard !unread.contains(.settings) else { throw ErrorKind.storage }
            try paths.write(settings, to: "settings.json")
        } catch { storageError = ErrorKind.storage.message }
        // A display change must not postpone the next scheduled reading.
        if settings.interval != previous.interval { Task { await schedule() } }
    }
    private nonisolated static let isDemo = ["--demo", "--render-demo", "--render-context"].contains(where: ProcessInfo.processInfo.arguments.contains)
    private var isDemo: Bool { Self.isDemo }
    /// The demo saves its settings and cache like the app: never in the real data folder.
    nonisolated static var defaultPaths: AppPaths {
        guard isDemo, ProcessInfo.processInfo.environment["AIUSAGE_DATA_DIR"] == nil else { return AppPaths() }
        return AppPaths(root: FileManager.default.temporaryDirectory.appendingPathComponent("AIUsage-demo"))
    }
    private func applyLanguage() {
        // L() and appLocale() read the resolved code, never "system".
        let language = AppLanguage.resolve(settings.language).rawValue
        if isDemo {
            var arguments = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
            arguments["AIUsageLanguage"] = language
            UserDefaults.standard.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
        } else {
            UserDefaults.standard.set(language, forKey: "AIUsageLanguage")
        }
    }
    private func schedule() async {
        guard !stopping else { return }
        await scheduler.start(interval: settings.interval) { [weak self] in await self?.refresh(.scheduled) }
    }
    func refresh(_ reason: RefreshReason, only id: UUID? = nil) async {
        guard !stopping, !isDemo, unread.isEmpty else { return }
        var targets = enabledAccounts.filter { id == nil || $0.id == id }
        if !online, reason != .manual, reason != .account {
            // A loopback server is readable without a satisfied path; scheduled and wake refreshes
            // simply skip everything else instead of marking remote accounts stale.
            targets = targets.filter { $0.provider.isServer && ($0.server?.isLoopbackBase ?? false) }
            guard !targets.isEmpty else { return }
        }
        await withTaskGroup(of: Void.self) { group in
            for account in targets { group.addTask { await self.refreshOne(account, reason: reason) } }
        }
    }
    private func refreshOne(_ account: Account, reason: RefreshReason) async {
        if active[account.id] != nil, reason == .wake || reason == .network {
            // The running reading started before: its failure must not delay the next one.
            await engine.connectivityRestored(account)
            return
        }
        guard active[account.id] == nil, renewals[account.id] == nil, !stopping,
              !editingAPIKeys.contains(account.id), accounts.contains(account) else { return }
        let settings = settings
        let task = Task { [engine, weak self] in
            await engine.refresh(account: account, settings: settings, reason: reason) { [weak self] in
                await self?.settings.subscriptionCreditsEnabled == true
            }
        }
        active[account.id] = task
        let result = await task.value
        guard active[account.id] == task else { return }
        active[account.id] = nil
        guard !task.isCancelled, !stopping, accounts.contains(where: { $0.enabled && $0.readsSameSource(as: account) }) else { return }
        if case .skipped(let delay) = result {
            let until = delay > 0 ? Date().addingTimeInterval(delay) : nil
            if reason == .account { deferred[account.id] = until }
            else { manualDeferred[account.id] = until }
            return
        }
        deferred[account.id] = nil
        manualDeferred[account.id] = nil
        switch result {
        case .skipped: return
        case .missing: states[account.id] = .cliMissing(account.provider)
        case .success(var usage):
            if let snapshot = usage.server {
                let previous = states[account.id]?.usage
                usage.server = snapshot.retaining(previous?.server)
                if !snapshot.hasSuccess {
                    usage.fetchedAt = previous?.fetchedAt ?? usage.fetchedAt
                    states[account.id] = .stale(usage, reason: snapshot.sources.first?.errorMessage ?? L("Indisponible"))
                    saveCache()
                    return
                }
            }
            applyIdentity(usage.providerIdentity, for: account.id)
            states[account.id] = .ok(usage); connecting.remove(account.id)
            if !isDemo {
                // The user can turn off credits while a provider is responding. Retain the
                // full reading in memory but apply the current preference to the history.
                var reading = usage
                reading.subscriptionCredits = self.settings.visibleCredits(usage)
                if history.record(reading) { historyRevision += 1 }
            }
            queueAlerts(for: account.id)
        case .failure(let error):
            if let identity = error.identity { applyIdentity(identity, for: account.id) }
            let last = states[account.id]?.usage
            if account.provider.isServer {
                let reason = error.kind.serverMessage
                states[account.id] = last.map { .stale($0, reason: reason) } ?? .error(reason, nil)
                saveCache()
                return
            }
            switch error.kind {
            case .needsLogin:
                states[account.id] = .needsLogin; knownIdentities[account.id] = nil; memory.purge(account.id)
            case .permissionRequired: states[account.id] = .permissionRequired
            case .tokenInvalid:
                if account.provider == .claude && reason != .renewed {
                    if reason == .popover { states[account.id] = .renewalPending(last) }
                    else { beginRenewal(account, last: last, settings: settings) }
                } else {
                    states[account.id] = .tokenInvalid(last)
                    await notifyReconnect(account)
                }
            case .network, .timeout, .server, .rateLimited:
                states[account.id] = last.map { .stale($0, reason: error.kind.message) } ?? .error(error.kind.message, nil)
            default: states[account.id] = .error(error.kind.message, last)
            }
        }
        now = Date(); lastRefresh = now; saveCache()
    }
    private func beginRenewal(_ account: Account, last: AccountUsage?, settings: Settings) {
        states[account.id] = .renewing(last)
        renewals[account.id] = Task { [weak self] in
            guard let self else { return }
            let result = await engine.renew(account: account, settings: settings)
            renewals[account.id] = nil
            // The renewal is over even if no reading follows, for example offline or once disabled.
            defer {
                if active[account.id] == nil, renewals[account.id] == nil, case .renewing(let usage) = states[account.id] {
                    states[account.id] = .renewalPending(usage)
                }
            }
            guard !Task.isCancelled, !stopping, accounts.contains(where: { $0.id == account.id && $0.enabled }) else { return }
            switch result {
            case .succeeded: await refresh(.renewed, only: account.id)
            case .deferred: states[account.id] = .renewalPending(states[account.id]?.usage)
            case .failed:
                states[account.id] = .tokenInvalid(states[account.id]?.usage)
                await notifyReconnect(account)
                saveCache()
            }
        }
    }
    private func applyIdentity(_ identity: ProviderIdentity, for id: UUID) {
        let incoming = identity.hashed
        guard incoming != ProviderIdentity() else { return }
        // The history has its own persisted owner: a logout or a cache reset forgets the identity
        // here, and a refresh can reveal a new user without returning any quota.
        if let old = knownIdentities[id] {
            switch old.compare(to: incoming) {
            case .different:
                states[id] = nil; memory.purge(id); identityChanged[id] = Date(); knownIdentities[id] = incoming
                statuslineDates[id] = Date()
                if let account = accounts.first(where: { $0.id == id }) {
                    try? FileManager.default.removeItem(at: StatuslineInstallation(paths: paths).outputURL(account: account))
                }
                if !isDemo {
                    // The samples of the previous owner are kept on disk, under `history/archive/`.
                    do { try history.archive(id) } catch { Log.history("history archive failed") }
                    historyRevision += 1
                }
            case .same: knownIdentities[id] = old.merging(incoming)
            case .incomparable: break
            }
        } else { knownIdentities[id] = incoming }
        // The history has its own persisted owner: a logout or a cache reset forgets the identity
        // here, and a refresh can reveal a new user without returning any quota. Checked after the
        // archive above so that the new owner stays recorded.
        if !isDemo, history.checkOwner(id, hashedIdentity: incoming) { historyRevision += 1 }
    }
    func add(_ account: Account) throws {
        try paths.validate(account, among: accounts)
        if account.configDirMode == .dedicated { try FileManager.default.createDirectory(at: account.resolvedConfigDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]) }
        guard commitAccounts(accounts + [account]) else { throw ErrorKind.storage }
        Task { await refresh(.account, only: account.id) }
    }
    /// Returns false, with the accounts unchanged, when the change could not be saved.
    @discardableResult func update(_ account: Account) -> Bool {
        guard !editingAPIKeys.contains(account.id), let index = accounts.firstIndex(where: { $0.id == account.id }) else { return false }
        var latest = accounts
        latest[index] = account
        guard commitAccounts(latest) else { return false }
        if account.provider == .cursor && account.cursorWebUsageEnabled != true {
            active[account.id]?.cancel(); states[account.id] = .permissionRequired; saveCache(); return true
        }
        if !account.enabled { active[account.id]?.cancel(); renewals[account.id]?.cancel(); Task { await engine.cancel(account.id) } }
        else { Task { await refresh(.account, only: account.id) } }
        return true
    }
    /// The only save path for an API-key account. Errors surface to the editor and
    /// nothing is written to the in-memory accounts before accounts.json succeeds.
    func saveAPIKeyAccount(_ account: Account, apiKey: String?) async throws {
        let id = account.id
        guard !isDemo, editingAPIKeys.insert(id).inserted else { throw ErrorKind.storage }
        defer { editingAPIKeys.remove(id) }
        let previous = accounts.first { $0.id == id }
        var previousState: AccountState?
        // The history is set aside while the key changes, then dropped on success or put back on rollback.
        var staged = false, keyUncertain = false
        let cleanedUp: Bool
        do {
            cleanedUp = try await saveAPIKey(account, apiKey: apiKey, previous: previous) { staged = true; previousState = $0 } rollbackFailed: { keyUncertain = true }
        } catch {
            // Balances of an unknown key must not continue the previous curve.
            if staged, keyUncertain { history.discardStaged(id) }
            else if staged {
                history.restoreStaged(id); historyRevision += 1
                states[id] = previousState; saveCache()
            }
            throw error
        }
        if staged { history.discardStaged(id) }
        if !cleanedUp { storageError = L("Impossible de supprimer la clé du trousseau") }
    }
    private func saveAPIKey(_ account: Account, apiKey: String?, previous: Account?, staged: (AccountState?) -> Void,
                            rollbackFailed: () -> Void) async throws -> Bool {
        let id = account.id
        return try await apiAccountCoordinator.save(account, apiKey: apiKey, previous: previous) {
            // Read now: a reading may have ended while the Keychain was answering.
            let state = states[id]
            try invalidateAPIUsage(id)
            staged(state)
        } rollbackFailed: {
            rollbackFailed()
        } commit: { updated in
            var latest = accounts
            if let index = latest.firstIndex(where: { $0.id == id }) {
                latest[index] = updated
            } else {
                latest.append(updated)
            }
            try writeAccounts(latest)
            accounts = latest
        }
    }

    private func invalidateAPIUsage(_ id: UUID) throws {
        // Abort the edit if the previous balance would survive a restart.
        try writeCache(excluding: id)
        if !isDemo {
            do { try history.stage(id) } catch { saveCache(); throw error }
            historyRevision += 1
        }
        active.removeValue(forKey: id)?.cancel()
        states[id] = nil
        deferred[id] = nil
        manualDeferred[id] = nil
    }
    func saveServerAccount(_ account: Account, apiKey: String?) async throws {
        let id = account.id
        guard !isDemo, account.provider == .server, let config = account.server,
              editingAPIKeys.insert(id).inserted else { throw ErrorKind.invalidConfig }
        defer { editingAPIKeys.remove(id) }
        if let index = accounts.firstIndex(where: { $0.id == id }) {
            guard accounts[index].server == config, apiKey == nil else { throw ErrorKind.invalidConfig }
            var latest = accounts
            latest[index].label = account.label
            latest[index].enabled = account.enabled
            try writeAccounts(latest)
            accounts = latest
            return
        }
        try paths.validate(account, among: accounts)
        _ = try config.effectiveURLs()
        if config.usesMetrics { _ = try MetricsSelection.forConfig(config) }
        var updated = account
        updated.apiKeychainAccount = nil
        updated.apiKeychainService = nil
        if config.bearer {
            guard let apiKey, !apiKey.isEmpty else { throw ErrorKind.keyMissing }
            guard APIKeyFormat.isValid(apiKey) else { throw ErrorKind.keyInvalid }
            updated.apiKeychainService = ServerKeychainStore.service
            updated.apiKeychainAccount = try ServerConfig.keychainAccount(uuid: id, config: config)
        }
        do {
            if config.bearer, let apiKey { try await serverKeys.save(apiKey, for: updated) }
            let latest = accounts + [updated]
            try writeAccounts(latest)
            accounts = latest
        } catch {
            if config.bearer {
                do { try await serverKeys.delete(for: updated) }
                catch { storageError = L("Impossible de supprimer la clé du trousseau") }
            }
            throw error
        }
    }

    func testServerConnection(id: UUID, config: ServerConfig, apiKey: String?) async throws -> ServerTestResult {
        if let tester = serverConnectionTester { return try await tester(config, apiKey) }
        guard !isDemo, !stopping else { throw ServerTestFailure.invalid }
        guard let origin = config.origin else { throw ServerTestFailure.invalid }
        guard await ServerTestThrottle.shared.register(origin) else {
            let remaining = await ServerTestThrottle.shared.remaining(for: origin)
            throw ServerTestFailure.throttled(remaining)
        }
        try Task.checkCancellation()
        let task = Task<ServerTestResult, Error> {
            var key = apiKey
            if config.bearer, let saved = self.accounts.first(where: { $0.id == id }) {
                guard saved.server == config else { throw ErrorKind.invalidConfig }
                key = try await self.serverKeys.read(account: saved)
            }
            return try await self.serverProvider.test(config: config, key: key)
        }
        serverTestTasks[id]?.cancel()
        serverTestTasks[id] = task
        defer { if serverTestTasks[id] == task { serverTestTasks[id] = nil } }
        let result = try await task.value
        guard !Task.isCancelled, serverTestTasks[id] == task else { throw CancellationError() }
        return result
    }
    func cancelServerTest(_ id: UUID) {
        serverTestTasks[id]?.cancel()
        serverTestTasks[id] = nil
    }
    func hasStoredAPIKey(_ account: Account) async -> Bool {
        guard account.apiKeySource == .stored else { return false }
        return (try? await apiKeys.read(account: account)) != nil
    }
    func rename(_ id: UUID, to label: String) -> Bool {
        let name = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !editingAPIKeys.contains(id), let index = accounts.firstIndex(where: { $0.id == id }) else { return false }
        var updated = accounts
        updated[index].label = name
        return commitAccounts(updated)
    }
    func remove(_ id: UUID) async {
        guard editingAPIKeys.insert(id).inserted else { return }
        defer { editingAPIKeys.remove(id) }
        if let account = accounts.first(where: { $0.id == id }), account.provider.usesAPIKey, account.apiKeySource == .stored {
            // Keep the balance on screen until deletion succeeds. Omit it from
            // concurrent cache writes in case the app exits after deleting the key.
            removingStoredKeys.insert(id)
            defer { removingStoredKeys.remove(id) }
            do { try writeCache() } catch { storageError = ErrorKind.storage.message; return }
            do { try await apiKeys.delete(for: account) } catch {
                removingStoredKeys.remove(id)
                saveCache()
                storageError = L("Impossible de supprimer la clé du trousseau")
                return
            }
        }
        if let account = accounts.first(where: { $0.id == id }), account.provider.isServer {
            // Protected deletion: cancel any in-flight read first so nothing re-reads or rewrites
            // the key while it is removed, then delete only this account's item — the reference
            // stored on the account names it. A failure aborts the removal entirely.
            active.removeValue(forKey: id)?.cancel()
            cancelServerTest(id)
            removingStoredKeys.insert(id)
            defer { removingStoredKeys.remove(id) }
            do { try writeCache(excluding: id) } catch { storageError = ErrorKind.storage.message; return }
            do {
                if !isDemo, account.apiKeychainAccount != nil { try await serverKeys.delete(for: account) }
            } catch {
                removingStoredKeys.remove(id)
                saveCache()
                storageError = L("Impossible de supprimer la clé du trousseau")
                return
            }
        }
        if let account = accounts.first(where: { $0.id == id }), account.statuslineEnabled == true {
            do { try StatuslineInstallation(paths: paths).uninstall(account: account) } catch { storageError = ErrorKind.storage.message; return }
        }
        let remaining = accounts.filter { $0.id != id }
        // A stored key may already have been deleted, even if accounts.json fails.
        active.removeValue(forKey: id)?.cancel()
        states[id] = nil
        renewals[id]?.cancel(); Task { await engine.cancel(id) }
        do { try writeAccounts(remaining) }
        catch { storageError = ErrorKind.storage.message; saveCache(); return }
        accounts = remaining
        settings.resetMenuBarVisibility(for: id)
        knownIdentities[id] = nil; memory.purge(id); deferred[id] = nil; manualDeferred[id] = nil
        if !isDemo {
            do { try history.remove(id) } catch { storageError = ErrorKind.storage.message }
            historyRevision += 1
        }
        saveCache()
    }
    /// Publishes a list only once it is saved: the next launch must find what is on screen.
    @discardableResult func commitAccounts(_ latest: [Account]) -> Bool {
        do { try writeAccounts(latest); accounts = latest; return true }
        catch { storageError = ErrorKind.storage.message; return false }
    }
    private func writeAccounts(_ latest: [Account]) throws {
        guard !unread.contains(.accounts) else { throw ErrorKind.storage }
        try paths.write(latest, to: "accounts.json")
    }
    private func writeCache(excluding id: UUID? = nil) throws {
        guard unread.isDisjoint(with: [.accounts, .cache]) else { throw ErrorKind.storage }
        let cached = accounts.filter { $0.id != id && !removingStoredKeys.contains($0.id) }.compactMap { account in
            states[account.id]?.usage.map { CachedAccountUsage($0, knownIdentity: knownIdentities[account.id]) }
        }
        try paths.write(CacheDocument(accounts: cached, notifications: memory), to: "cache.json")
    }
    func saveCache() {
        do { try writeCache() } catch { storageError = ErrorKind.storage.message }
    }
    func clearCache() {
        let wasLastUnread = unread == [.cache]
        unread.remove(.cache)
        // Nothing is left to read: the error only stays if the save below fails.
        if wasLastUnread { clearReadError() }
        states.removeAll(); knownIdentities.removeAll(); memory = .init(); saveCache()
        if wasLastUnread { resume() } else { Task { await refresh(.manual) } }
    }
    func history(for account: UUID, since: Date) async -> [HistorySample] {
        if isDemo { return demoHistory(account).filter { $0.t >= since } }
        let history = self.history
        return await Task.detached(priority: .userInitiated) {
            history.samples(for: account, since: since)
        }.value
    }
    func tokens(accounts ids: [UUID], start: Date, end: Date, width: TimeInterval,
                preset: HistoryPreset? = nil) async -> TokenDerived {
        let history = self.history
        let demo = preset?.samples ?? (isDemo ? Dictionary(uniqueKeysWithValues: ids.map { ($0, demoHistory($0)) }) : nil)
        let refs = preset?.baselines
        let task = Task.detached(priority: .userInitiated) {
            var result = TokenDerived()
            for id in ids where !Task.isCancelled {
                result.collect(account: id, start: start, end: end, width: width) { visit in
                    if let demo {
                        if let ref = refs?[id] { visit(ref) }
                        for sample in demo[id] ?? [] { visit(sample) }
                    } else {
                        history.visitServerSamples(for: id, since: start, until: end, visit)
                    }
                }
            }
            return result
        }
        return await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }
    func clearHistory() {
        if isDemo {
            demoHistoryCleared = true
        } else {
            do { try history.removeAll() } catch { storageError = ErrorKind.storage.message }
        }
        historyRevision += 1
    }
    /// Deterministic 30-day history that ends exactly on the demo panel values.
    private func demoHistory(_ account: UUID) -> [HistorySample] {
        guard !demoHistoryCleared, let usage = states[account]?.usage else { return [] }
        let end = demoCreatedAt
        let start = end.addingTimeInterval(-30 * 86400)
        let step: TimeInterval = 300
        let demoCounters = usage.server?.counters
        var samples: [HistorySample] = []
        var t = start
        while t <= end {
            var windows: [String: HistorySample.Window] = [:]
            for window in usage.windows {
                guard let reset = window.resetsAt, let minutes = window.durationMinutes, minutes > 0 else { continue }
                let duration = TimeInterval(minutes) * 60
                let cycleStart = reset.timeIntervalSince1970 - duration
                func position(_ date: Date) -> Double {
                    let cycles = (date.timeIntervalSince1970 - cycleStart) / duration
                    return cycles - floor(cycles)
                }
                let endPosition = position(end)
                let position = position(t)
                let percent = endPosition > 0 ? min(100, window.percent * position / endPosition) : window.percent
                let cycle = floor((t.timeIntervalSince1970 - cycleStart) / duration)
                windows[window.id] = .init(percent: percent,
                                           resetsAt: Date(timeIntervalSince1970: cycleStart + (cycle + 1) * duration))
            }
            // The demo counters ramp linearly from zero to the panel values, so the token view
            // has a coherent curve without any network.
            var counters: ServerCounters?
            if let demoCounters {
                let progress = max(0, min(1, t.timeIntervalSince(start) / end.timeIntervalSince(start)))
                counters = ServerCounters(scope: demoCounters.scope, generation: demoCounters.generation,
                                          readings: demoCounters.readings.map { reading in
                    ServerCounterReading(model: reading.model, direction: reading.direction, fingerprint: reading.fingerprint,
                                         value: UInt64(Double(reading.value) * progress))
                })
            }
            samples.append(HistorySample(t: t, windows: windows, counters: counters))
            t = t.addingTimeInterval(step)
        }
        return samples
    }
    func login(_ account: Account) async {
        guard account.provider.requiresBinary else { return }
        guard let binary = await BinaryLocator().locate(account.provider, override: settings.binaryOverride(account.provider)) else { states[account.id] = .cliMissing(account.provider); return }
        do {
            if account.configDirMode != .cliDefault { try FileManager.default.createDirectory(at: account.resolvedConfigDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]) }
            let result = try await ProcessRunner().run("/usr/bin/osascript", arguments: ["-e", LoginCommand.appleScript(account: account, binary: binary)], timeout: 15)
            guard result.exitCode == 0 else { throw ErrorKind.process }
            connecting.insert(account.id)
        } catch { states[account.id] = .error(L("Impossible d’ouvrir Terminal. Copiez la commande depuis les réglages."), states[account.id]?.usage) }
    }
    func exportDiagnostic() {
        let panel = NSSavePanel(); panel.nameFieldStringValue = "AIUsage-diagnostic.json"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let report = DiagnosticReport(binaryPaths: Dictionary(uniqueKeysWithValues: binaryPaths.map { ($0.key.rawValue, $0.value) }),
                                      cliVersions: Dictionary(uniqueKeysWithValues: versions.map { ($0.key.rawValue, $0.value) }),
                                      accounts: accounts.map { .init(account: $0, state: states[$0.id]) })
        do { let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]; try encoder.encode(report).write(to: url, options: .atomic) }
        catch { storageError = ErrorKind.storage.message }
    }
    /// Refreshes never wait for an alert: the first one stays on the system permission prompt
    /// until the user answers it.
    private func queueAlerts(for id: UUID) {
        if !alertQueue.contains(id) { alertQueue.append(id) }
        guard alertTask == nil else { return }
        alertTask = Task { [weak self] in
            while let self, !self.stopping, !self.alertQueue.isEmpty {
                await self.sendAlerts(for: self.alertQueue.removeFirst())
            }
            self?.alertTask = nil
        }
    }
    /// The next quota to announce, from the current reading and settings. A failure after that
    /// reading does not cancel the alert.
    private func nextAlert(for id: UUID, excluding handled: Set<NotificationKey> = []) -> (title: String, window: UsageWindow, crossed: [NotificationKey])? {
        let thresholds: [Int] = (settings.notify80 ? [80] : []) + (settings.notify100 ? [100] : [])
        guard !stopping, !thresholds.isEmpty, let account = accounts.first(where: { $0.id == id && $0.enabled }),
              let usage = states[id]?.usage else { return nil }
        let now = Date()
        let keys = memory.candidates(usage: usage, thresholds: thresholds, now: now).filter { !handled.contains($0) }
        guard let id = keys.first?.windowId,
              let window = NotificationMemory.alertWindows(usage.windows, now: now).first(where: { $0.id == id }) else { return nil }
        return (Redaction.redact(account.displayName), window, keys.filter { $0.windowId == id })
    }
    private func sendAlerts(for id: UUID) async {
        guard nextAlert(for: id) != nil else { return }
        let center = UNUserNotificationCenter.current()
        guard (try? await center.requestAuthorization(options: [.alert, .sound])) == true else { return }
        // Read again after each wait: the quota, the account or the settings may have changed.
        // Each alert is tried once per pass, whatever its outcome.
        var handled: Set<NotificationKey> = []
        while let alert = nextAlert(for: id, excluding: handled), let key = alert.crossed.max(by: { $0.threshold < $1.threshold }) {
            // One message per quota, with the value read: 99 % used crosses the 80 % threshold too.
            let content = UNMutableNotificationContent(); content.title = alert.title
            content.body = alert.window.displayLabel() + " — \(Int(alert.window.remainingPercent(at: Date()).rounded())) % " + L("restants")
            // Marked first: quitting while macOS accepts the alert must not send it again at next launch.
            alert.crossed.forEach { memory.mark($0) }
            handled.formUnion(alert.crossed)
            do { try await center.add(UNNotificationRequest(identifier: "\(key.accountId):\(key.windowId):\(key.cycle):\(key.threshold)", content: content, trigger: nil)) }
            catch { memory.sent.subtract(alert.crossed) }
        }
        if !stopping { saveCache() }
    }
    private func notifyReconnect(_ account: Account) async {
        guard settings.notify80 || settings.notify100, Date().timeIntervalSince(memory.reconnect[account.id] ?? .distantPast) >= 86400 else { return }
        let center = UNUserNotificationCenter.current()
        // Reconnection messages do not trigger the first permission prompt: only a crossed quota threshold does.
        guard await center.notificationSettings().authorizationStatus == .authorized else { return }
        guard !Task.isCancelled, !stopping, accounts.contains(where: { $0.id == account.id && $0.enabled }) else { return }
        let content = UNMutableNotificationContent(); content.title = L("Reconnexion requise"); content.body = Redaction.redact(account.displayName)
        do { try await center.add(.init(identifier: "reconnect:\(account.id)", content: content, trigger: nil)); memory.reconnect[account.id] = Date() } catch {}
    }
    func stop() async {
        stopping = true; clockTask?.cancel(); wakeTask?.cancel(); alertTask?.cancel(); recoveryTask?.cancel(); detectionTask?.cancel(); monitor?.cancel(); statuslineSource?.cancel()
        if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
        if let unlockObserver { DistributedNotificationCenter.default().removeObserver(unlockObserver) }
        for task in serverTestTasks.values { task.cancel() }
        let reads = Array(active.values), jobs = Array(renewals.values)
        for task in reads { task.cancel() }
        for task in jobs { task.cancel() }
        await scheduler.stop(); await engine.stop()
        for task in reads { _ = await task.value }
        for task in jobs { await task.value }
        await recoveryTask?.value; await detectionTask?.value
        saveCache()
        await ProcessCleanup.wait()
    }
    private func loadDemo() {
        accounts = [Account(provider: .claude, label: "Studio"), Account(provider: .codex, label: "Personal"),
                    Account(provider: .server, label: "Demo",
                            server: ServerConfig(baseURL: "http://127.0.0.1:8384"))]
        let created = Date()
        let reset = created.addingTimeInterval(15000)
        states[accounts[0].id] = .ok(.init(accountId: accounts[0].id, identity: .init(email: "studio@example.com", plan: "max", tier: "default_claude_max_20x"), windows: [
            .init(id: "claude:session::", label: L("Session 5 h"), percent: 11, resetsAt: reset, durationMinutes: 300),
            .init(id: "claude:weekly_all::", label: L("Semaine"), percent: 54, resetsAt: Date().addingTimeInterval(86400), durationMinutes: 10080),
            .init(id: "claude:weekly_scoped:fable:", label: "Semaine · Fable", percent: 87, resetsAt: reset, durationMinutes: 10080, isActive: true)], source: "demo"))
        states[accounts[1].id] = .ok(.init(accountId: accounts[1].id, identity: .init(email: "alex@example.com", plan: "pro"), windows: [
            .init(id: "codex:codex:primary", label: L("Semaine"), percent: 16, resetsAt: reset, durationMinutes: 10080, isActive: true),
            .init(id: "codex:spark:primary", label: L("Session 5 h"), group: "GPT-5.3-Codex-Spark", percent: 0, resetsAt: reset, durationMinutes: 300),
            .init(id: "codex:spark:secondary", label: L("Semaine"), group: "GPT-5.3-Codex-Spark", percent: 0, resetsAt: reset, durationMinutes: 10080)], source: "demo"))
        // The demo server account answers from fixed values: the demo never touches the network.
        let demoCounters = ServerCounters(scope: .server, generation: "demo", readings: [
            ServerCounterReading(model: nil, direction: .input, value: 4_812_340),
            ServerCounterReading(model: nil, direction: .output, value: 1_204_870),
            ServerCounterReading(model: "demo-14b", direction: .input, value: 3_010_002),
            ServerCounterReading(model: "demo-14b", direction: .output, value: 812_301)])
        states[accounts[2].id] = .ok(.init(accountId: accounts[2].id, windows: [], fetchedAt: created, source: "demo",
                                           server: ServerSnapshot(sources: [
                ServerSourceSnapshot(kind: .models, state: .success, date: created, models: ["demo-14b"]),
                ServerSourceSnapshot(kind: .metrics, state: .success, date: created, models: ["demo-14b"],
                                     counters: demoCounters, scope: .server)], updatedAt: created)))
        serverConnectionTester = { _, _ in
            ServerTestResult(snapshots: [
                ServerSourceSnapshot(kind: .models, state: .success, date: Date(), models: ["demo-14b"]),
                ServerSourceSnapshot(kind: .metrics, state: .success, date: Date(), models: ["demo-14b"],
                                     counters: demoCounters, scope: .server)], fetchedAt: Date())
        }
        demoCreatedAt = created
        now = created
        lastRefresh = created
    }
    private static var statuslineHelper: URL? {
        Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("aiusage-cli")
    }
    func toggleStatusline(_ account: Account, enabled: Bool) {
        // The demo accounts point at the real Claude Code folder.
        guard !isDemo else { return }
        let installation = StatuslineInstallation(paths: paths)
        var updated = account; updated.statuslineEnabled = enabled
        do {
            if enabled {
                guard let helper = Self.statuslineHelper else { throw ErrorKind.process }
                try installation.install(account: account, helper: helper)
                if !update(updated) { try installation.uninstall(account: account) }
            } else {
                // Saved first: uninstalling cannot be undone without touching the user's own changes.
                guard update(updated) else { return }
                do { try installation.uninstall(account: account) } catch { update(account); throw error }
            }
            watchStatuslines()
        } catch { storageError = L("Impossible de modifier la statusline. Vérifiez le dossier et la sauvegarde existante.") }
    }
    private func watchStatuslines() {
        statuslineSource?.cancel(); statuslineSource = nil
        guard accounts.contains(where: { $0.statuslineEnabled == true }) else { return }
        if let helper = Self.statuslineHelper { try? StatuslineInstallation(paths: paths).updateHelper(from: helper) }
        let directory = paths.file("statusline")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let fd = open(directory.path, O_EVTONLY)
        guard fd >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: .write, queue: .main)
        source.setEventHandler { [weak self] in Task { @MainActor [weak self] in self?.readStatuslines() } }
        source.setCancelHandler { close(fd) }; source.resume(); statuslineSource = source
    }
    private func readStatuslines() {
        for account in enabledAccounts where account.statuslineEnabled == true {
            let url = StatuslineInstallation(paths: paths).outputURL(account: account)
            guard let data = try? Data(contentsOf: url), let snapshot = try? JSONDecoder().decode(StatuslineSnapshot.self, from: data),
                  snapshot.fetchedAt > (statuslineDates[account.id] ?? .distantPast),
                  let usage = states[account.id]?.usage else { continue }
            statuslineDates[account.id] = snapshot.fetchedAt
            let merged = snapshot.merging(into: usage)
            // An older file brings nothing: keep the reason of the last failure on screen.
            guard merged != usage else { continue }
            switch states[account.id] {
            case .ok: states[account.id] = .ok(merged)
            // Local data does not repair a refused session, nor end its renewal.
            case .tokenInvalid: states[account.id] = .tokenInvalid(merged)
            case .renewing: states[account.id] = .renewing(merged)
            case .renewalPending: states[account.id] = .renewalPending(merged)
            default: states[account.id] = .stale(merged, reason: L("Données locales de Claude Code"))
            }
        }
        saveCache()
    }
}
