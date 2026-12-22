import Foundation
import Testing
@testable import AIUsage
@testable import AIUsageCore

private let balanceBody = #"{"is_available":true,"balance_infos":[{"currency":"USD","total_balance":"5.00"}]}"#

private struct FixedBalance: HTTPClient {
    func get(_ request: URLRequest) async throws -> HTTPResult { .init(data: Data(balanceBody.utf8), status: 200) }
}
/// Answers once released, or fails like URLSession does when its task is cancelled.
private actor HeldBalance: HTTPClient {
    private(set) var started = false
    private var released = false
    func release() { released = true }
    func get(_ request: URLRequest) async throws -> HTTPResult {
        started = true
        while !released {
            do { try await Task.sleep(for: .milliseconds(5)) } catch { throw ErrorKind.network }
        }
        return .init(data: Data(balanceBody.utf8), status: 200)
    }
    func waitUntilStarted() async throws {
        for _ in 0..<1000 where !started { try await Task.sleep(for: .milliseconds(5)) }
        try #require(started)
    }
}
/// One value per Keychain target, like the real store.
private actor KeyBox: APIKeyStoring {
    private(set) var items: [String: String] = [:]
    private func name(_ account: Account) -> String { account.apiKeySource == .stored ? account.id.uuidString : "\(account.apiKeychainService ?? "")/\(account.apiKeychainAccount ?? "")" }
    func read(account: Account) throws -> String {
        guard let key = items[name(account)] else { throw ErrorKind.keyMissing }
        return key
    }
    func save(_ key: String, for account: Account) { items[name(account)] = key }
    func delete(for account: Account) { items[name(account)] = nil }
}

@Suite @MainActor struct StoredDataProtectionTests {
    private let paths = AppPaths(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    private func account() -> Account { Account(provider: .deepseek, label: "Test", apiKeySource: .stored) }

    @Test func unreadableAccountsFileIsNeverReplaced() async throws {
        defer { try? FileManager.default.removeItem(at: paths.root) }
        try paths.prepare()
        let original = Data(#"[{"provider":"from-a-newer-version"}]"#.utf8), cache = Data(#"{"kept":true}"#.utf8)
        try original.write(to: paths.file("accounts.json")); try cache.write(to: paths.file("cache.json"))
        let store = UsageStore(paths: paths, apiKeys: KeyBox(), http: FixedBalance())
        #expect(store.storageError != nil)
        await #expect(throws: ErrorKind.storage) { try await store.saveAPIKeyAccount(account(), apiKey: "test-key") }
        #expect(throws: ErrorKind.storage) { try store.add(Account(provider: .codex)) }
        #expect(!store.commitAccounts([account()])); store.saveCache()
        #expect(store.accounts.isEmpty)
        #expect(try Data(contentsOf: paths.file("accounts.json")) == original)
        #expect(try Data(contentsOf: paths.file("cache.json")) == cache)
    }

    @Test func savedFilesStayReadableBehindALockedScreen() throws {
        defer { try? FileManager.default.removeItem(at: paths.root) }
        func protection(_ name: String) throws -> FileProtectionType? {
            try FileManager.default.attributesOfItem(atPath: paths.file(name).path)[.protectionKey] as? FileProtectionType
        }
        try paths.write(["kept"], to: "new.json")
        #expect(try protection("new.json") == .completeUntilFirstUserAuthentication)
        #expect(try paths.read([String].self, from: "new.json") == ["kept"])
        // A file of an earlier version: it can only be converted once the screen is unlocked.
        try Data(#"["kept"]"#.utf8).write(to: paths.file("old.json"), options: .completeFileProtectionUnlessOpen)
        guard (try? Data(contentsOf: paths.file("old.json"))) != nil else { return }
        #expect(try paths.read([String].self, from: "old.json") == ["kept"])
        #expect(try protection("old.json") == .completeUntilFirstUserAuthentication)
    }

    @Test func filesLockedAtLaunchAreKeptThenTakenOver() async throws {
        defer { try? FileManager.default.removeItem(at: paths.root) }
        let keys = KeyBox(), account = account(), names = ["settings.json", "accounts.json", "cache.json"]
        do {
            let store = UsageStore(paths: paths, apiKeys: keys, http: FixedBalance())
            store.settings.interval = 900
            try await store.saveAPIKeyAccount(account, apiKey: "test-key")
            await store.refresh(.account, only: account.id)
        }
        func setMode(_ mode: Int, _ names: [String]) throws {
            for name in names { try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: paths.file(name).path) }
        }
        let saved = try names.map { try Data(contentsOf: paths.file($0)) }
        // Like a locked screen: the files are there and cannot be opened.
        try setMode(0o000, names)
        let store = UsageStore(paths: paths, apiKeys: keys, http: FixedBalance())
        #expect(store.accounts.isEmpty && store.storageError != nil && !store.recoverStoredData())
        store.settings.notify80.toggle(); store.saveCache()
        #expect(!store.commitAccounts([]))
        // Values the user may have hidden wait for the settings.
        try setMode(0o600, ["accounts.json", "cache.json"])
        #expect(!store.recoverStoredData() && store.areSettingsUnread && store.accounts.isEmpty && store.states.isEmpty)
        #expect(store.areAccountsUnread)
        // Only the cache is still closed: it must not be replaced, and no reading starts without it.
        try setMode(0o000, ["cache.json"]); try setMode(0o600, ["settings.json"])
        #expect(!store.recoverStoredData() && store.accounts == [account])
        store.saveCache(); await store.refresh(.manual)
        #expect(store.states.isEmpty)
        try setMode(0o600, names)
        #expect(try names.map { try Data(contentsOf: paths.file($0)) } == saved)
        #expect(store.recoverStoredData() && store.storageError == nil)
        #expect(store.settings.interval == 900)
        #expect(store.states[account.id]?.usage?.balances?.first?.amount == 5)
        store.saveCache()
        #expect(store.storageError == nil && !store.recoverStoredData())
        await store.refresh(.manual)
        #expect(store.states[account.id]?.isOK == true)
    }

    @Test func resettingALockedCacheEndsTheError() async throws {
        defer { try? FileManager.default.removeItem(at: paths.root) }
        try paths.write([Account](), to: "accounts.json"); try paths.write(CacheDocument(), to: "cache.json")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: paths.file("cache.json").path)
        let store = UsageStore(paths: paths, apiKeys: KeyBox(), http: FixedBalance())
        #expect(store.storageError != nil)
        store.storageError = "The same error, shown in another language"
        store.clearCache()
        #expect(store.storageError == nil && !store.recoverStoredData())
        #expect(try paths.read(CacheDocument.self, from: "cache.json") != nil)
        await store.stop()
    }

    @Test func closedDataFolderIsNotAnEmptyOne() async throws {
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: paths.root.path)
            try? FileManager.default.removeItem(at: paths.root)
        }
        try paths.write([account()], to: "accounts.json")
        #expect(try paths.read([Account].self, from: "missing.json") == nil)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: paths.root.path)
        let store = UsageStore(paths: paths, apiKeys: KeyBox(), http: FixedBalance())
        #expect(store.storageError != nil)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: paths.root.path)
        #expect(!store.commitAccounts([]))
        #expect(store.recoverStoredData() && store.accounts.count == 1)
    }

    @Test func changeThatCannotBeSavedIsNotShown() async throws {
        defer { try? FileManager.default.removeItem(at: paths.root) }
        let store = UsageStore(paths: paths, apiKeys: KeyBox(), http: FixedBalance()), account = account()
        try await store.saveAPIKeyAccount(account, apiKey: "test-key")
        try FileManager.default.removeItem(at: paths.file("accounts.json"))
        try FileManager.default.createDirectory(at: paths.file("accounts.json"), withIntermediateDirectories: false)
        var disabled = account; disabled.enabled = false
        #expect(!store.update(disabled))
        #expect(store.accounts == [account] && store.storageError != nil)
    }

    @Test func sameKeyTypedAgainKeepsHistory() async throws {
        defer { try? FileManager.default.removeItem(at: paths.root) }
        let store = UsageStore(paths: paths, apiKeys: KeyBox(), http: FixedBalance()), account = account()
        try await store.saveAPIKeyAccount(account, apiKey: "test-key")
        await store.refresh(.account, only: account.id)
        let history = HistoryStore(paths: paths)
        #expect(history.samples(for: account.id, since: .distantPast).count == 1)
        try await store.saveAPIKeyAccount(account, apiKey: "test-key")
        #expect(history.samples(for: account.id, since: .distantPast).count == 1)
        #expect(store.states[account.id]?.isOK == true)
        try await store.saveAPIKeyAccount(account, apiKey: "test-other")
        #expect(history.samples(for: account.id, since: .distantPast).isEmpty)
    }

    @Test func missingKeychainItemKeepsTheTypedKeyAndHistory() async throws {
        defer { try? FileManager.default.removeItem(at: paths.root) }
        let keys = KeyBox(), store = UsageStore(paths: paths, apiKeys: keys, http: FixedBalance()), account = account()
        try await store.saveAPIKeyAccount(account, apiKey: "test-key")
        await store.refresh(.account, only: account.id)
        var external = account
        external.apiKeySource = .keychainItem; external.apiKeychainService = "mistyped"; external.apiKeychainAccount = "me"
        await #expect(throws: ErrorKind.keyMissing) { try await store.saveAPIKeyAccount(external, apiKey: nil) }
        #expect(try await keys.read(account: account) == "test-key")
        #expect(HistoryStore(paths: paths).samples(for: account.id, since: .distantPast).count == 1)
        #expect(store.accounts == [account])
    }

    @Test func missingReplacementKeepsTheKeychainItemInUse() async throws {
        defer { try? FileManager.default.removeItem(at: paths.root) }
        let keys = KeyBox(), store = UsageStore(paths: paths, apiKeys: keys, http: FixedBalance())
        var account = account()
        account.apiKeySource = .keychainItem; account.apiKeychainService = "deepseek"; account.apiKeychainAccount = "me"
        await keys.save("test-key", for: account)
        try await store.saveAPIKeyAccount(account, apiKey: nil)
        await store.refresh(.account, only: account.id)
        var mistyped = account; mistyped.apiKeychainAccount = "mee"
        await #expect(throws: ErrorKind.keyMissing) { try await store.saveAPIKeyAccount(mistyped, apiKey: nil) }
        #expect(HistoryStore(paths: paths).samples(for: account.id, since: .distantPast).count == 1)
        #expect(store.accounts == [account] && store.states[account.id]?.isOK == true)
    }

    @Test func rolledBackKeyKeepsTheBalanceOnScreenAndInTheCache() async throws {
        defer { try? FileManager.default.removeItem(at: paths.root) }
        let store = UsageStore(paths: paths, apiKeys: KeyBox(), http: FixedBalance()), account = account()
        try await store.saveAPIKeyAccount(account, apiKey: "test-key")
        await store.refresh(.account, only: account.id)
        try FileManager.default.removeItem(at: paths.file("accounts.json"))
        try FileManager.default.createDirectory(at: paths.file("accounts.json"), withIntermediateDirectories: false)
        await #expect(throws: ErrorKind.storage) { try await store.saveAPIKeyAccount(account, apiKey: "test-other") }
        #expect(store.states[account.id]?.usage?.balances?.first?.amount == 5)
        #expect(try paths.read(CacheDocument.self, from: "cache.json")?.accounts.first?.balances?.first?.amount == 5)
    }

    @Test func historyThatCannotBeSetAsideKeepsTheCache() async throws {
        let folder = paths.file("history").path
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder)
            try? FileManager.default.removeItem(at: paths.root)
        }
        let keys = KeyBox(), store = UsageStore(paths: paths, apiKeys: keys, http: FixedBalance()), account = account()
        try await store.saveAPIKeyAccount(account, apiKey: "test-key")
        await store.refresh(.account, only: account.id)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder)
        await #expect(throws: (any Error).self) { try await store.saveAPIKeyAccount(account, apiKey: "test-other") }
        #expect(try await keys.read(account: account) == "test-key")
        #expect(try paths.read(CacheDocument.self, from: "cache.json")?.accounts.first?.balances?.first?.amount == 5)
    }

    @Test func renamingDuringAReadingKeepsItsResult() async throws {
        defer { try? FileManager.default.removeItem(at: paths.root) }
        let http = HeldBalance(), store = UsageStore(paths: paths, apiKeys: KeyBox(), http: http), account = account()
        try await store.saveAPIKeyAccount(account, apiKey: "test-key")
        let reading = Task { await store.refresh(.account, only: account.id) }
        try await http.waitUntilStarted()
        #expect(store.rename(account.id, to: "Renamed"))
        await http.release(); await reading.value
        #expect(store.states[account.id]?.usage?.balances?.first?.amount == 5)
    }
}

@Suite struct InterruptedReadingTests {
    @Test func cancelledReadingDoesNotDelayTheNextOne() async throws {
        let http = HeldBalance(), keys = KeyBox()
        let account = Account(provider: .deepseek, apiKeySource: .stored)
        await keys.save("test-key", for: account)
        let engine = UsageEngine(deepseek: DeepSeekProvider(keys: keys, http: http))
        let reading = Task { await engine.refresh(account: account, settings: Settings(), reason: .account) }
        try await http.waitUntilStarted()
        reading.cancel()
        guard case .failure(let failure) = await reading.value else { Issue.record("Expected a cancelled reading"); return }
        #expect(failure.kind == .cancelled)
        // Only the minimum interval remains, not the ten-minute backoff of a failure.
        guard case .skipped(let delay) = await engine.refresh(account: account, settings: Settings(), reason: .account) else {
            Issue.record("Expected the minimum interval"); return
        }
        #expect(delay > 0 && delay <= 120)
    }

    @Test func cancellationNeverHidesAPauseAskedByTheProvider() {
        #expect(UsageEngine.failure(ErrorKind.network, cancelled: true).kind == .cancelled)
        #expect(UsageEngine.failure(ErrorKind.network, cancelled: false).kind == .network)
        #expect(UsageEngine.failure(ProviderFailure(.rateLimited, retryAfter: 900), cancelled: true).retryAfter == 900)
        #expect(UsageEngine.failure(ErrorKind.policy, cancelled: true).kind == .policy)
    }

    @Test func refusalReceivedAfterCancellationIsKept() async throws {
        let reading = Task {
            try await UsageEngine.limited(until: .now + .seconds(30)) { () async throws -> Int in
                // The timer stops first; the provider's answer arrives a little later.
                while !Task.isCancelled { await Task.yield() }
                await Task.detached { try? await Task.sleep(for: .milliseconds(50)) }.value
                throw ProviderFailure(.rateLimited, retryAfter: 900)
            }
        }
        reading.cancel()
        do { _ = try await reading.value; Issue.record("Expected a refusal") }
        catch { #expect((error as? ProviderFailure)?.retryAfter == 900) }
        await #expect(throws: ErrorKind.timeout) {
            try await UsageEngine.limited(until: .now + .milliseconds(20)) { try await Task.sleep(for: .seconds(30)) }
        }
    }

    @Test func processThatStopsReadingFailsAtTheDeadline() async throws {
        let session = try ProcessSession(executable: "/bin/sleep", arguments: ["20"], environment: [:])
        defer { session.close() }
        let start = Date()
        await #expect(throws: ErrorKind.timeout) {
            try await session.send(Data(repeating: 65, count: 1_000_000), until: .now.advanced(by: .milliseconds(300)))
        }
        #expect(Date().timeIntervalSince(start) < 5)
    }

    @Test func processThatReadsLateStillReceivesEverything() async throws {
        // It first fills its own output, then reads: neither side may wait for the other forever.
        let script = "import sys,time; sys.stdout.write('x'*200000+'\\n'); sys.stdout.flush(); time.sleep(0.3); print(len(sys.stdin.readline())); sys.stdout.flush()"
        let session = try ProcessSession(executable: "/usr/bin/python3", arguments: ["-c", script], environment: [:])
        defer { session.close() }
        let deadline = AwakeClock.now.advanced(by: .seconds(20))
        try await session.send(Data(repeating: 65, count: 300_000) + Data([10]), until: deadline)
        #expect(try await session.nextLine(until: deadline).count == 200_000)
        #expect(try await session.nextLine(until: deadline) == Data("300001".utf8))
    }

    @Test func serverPauseStartsBeforeTheSlowSourceAnswers() async throws {
        struct Limited: ServerFetching {
            func fetch(_ request: URLRequest) async throws -> ServerHTTPResponse {
                if request.url?.lastPathComponent == "models" { return .init(data: Data(), status: 429, retryAfter: "900") }
                try await Task.sleep(for: .seconds(60))
                throw ErrorKind.network
            }
        }
        let pauses = ServerOriginPauses(jitter: { 0 }), config = ServerConfig(baseURL: "https://test.invalid")
        let provider = ServerProvider(http: Limited(), pauses: pauses), origin = try #require(config.origin)
        let reading = Task { try await provider.test(config: config, key: nil) }
        defer { reading.cancel() }
        for _ in 0..<1000 where await pauses.remaining(for: origin) == 0 { try await Task.sleep(for: .milliseconds(5)) }
        #expect(await pauses.remaining(for: origin) > 800)
    }
}

@Suite struct UnexpectedValueTests {
    @Test func accountWithoutItsFolderPointsNowhere() {
        let account = Account(provider: .claude, configDirMode: .custom)
        #expect(account.configPath == "/var/empty")
        #expect(account.environment["CLAUDE_CONFIG_DIR"] == "/var/empty" && !account.keychainService.isEmpty)
    }

    @Test func claudeAnswerWithoutAnyKnownFieldIsRefused() throws {
        for body in ["{}", #"{"error":{"type":"overloaded"}}"#] {
            #expect(throws: DecodingError.self) { try JSONDecoder().decode(ClaudeUsageResponse.self, from: Data(body.utf8)) }
        }
        // An account without quotas still has the fields, all null.
        let empty = try JSONDecoder().decode(ClaudeUsageResponse.self, from: Data(#"{"five_hour":null,"seven_day":null}"#.utf8))
        #expect(ClaudeUsageMapper.map(empty).isEmpty)
    }

    @Test func roundedResetDoesNotRepeatAnAlert() {
        var memory = NotificationMemory()
        let now = Date(), id = UUID()
        func usage(reset: TimeInterval) -> AccountUsage {
            .init(accountId: id, windows: [.init(id: "gemini:daily", label: "Q", percent: 85, resetsAt: now.addingTimeInterval(reset))], source: "test")
        }
        memory.candidates(usage: usage(reset: 7200), thresholds: [80], now: now).forEach { memory.mark($0) }
        for shift in [-59.0, 45, 60] { #expect(memory.candidates(usage: usage(reset: 7200 + shift), thresholds: [80], now: now).isEmpty) }
        #expect(memory.candidates(usage: usage(reset: 7200 + 86400), thresholds: [80], now: now).count == 1)
    }

    @Test func windowsSharingAnIdentifierAlertOnce() {
        var memory = NotificationMemory()
        let windows = [20.0, 85, 85].map { UsageWindow(id: "claude:weekly_scoped::", label: "Q", percent: $0) }
        let usage = AccountUsage(accountId: UUID(), windows: windows, source: "test")
        let keys = memory.candidates(usage: usage, thresholds: [80], now: Date())
        #expect(keys.count == 1); keys.forEach { memory.mark($0) }
        #expect(memory.candidates(usage: usage, thresholds: [80], now: Date()).isEmpty)
        // Equally consumed with different resets, in any order: still one alert.
        let now = Date()
        func pair(_ first: TimeInterval, _ second: TimeInterval, _ percent: Double = 100) -> AccountUsage {
            .init(accountId: usage.accountId, windows: [
                .init(id: "q", label: "Q", percent: 100, resetsAt: now.addingTimeInterval(first)),
                .init(id: "q", label: "Q", percent: percent, resetsAt: now.addingTimeInterval(second))], source: "test")
        }
        memory.candidates(usage: pair(3600, 7200), thresholds: [80], now: now).forEach { memory.mark($0) }
        #expect(memory.candidates(usage: pair(3600, 7200), thresholds: [80], now: now).isEmpty)
        #expect(memory.candidates(usage: pair(7200, 3600), thresholds: [80], now: now).isEmpty)
        // Either window may take the lead between two readings.
        func lead(_ first: Double, _ second: Double) -> AccountUsage {
            var usage = pair(20000, 40000, second); usage.windows[0].percent = first; return usage
        }
        for (first, second, alerts) in [(85.0, 84.0, 1), (85, 86, 1), (87, 86, 0), (87, 88, 0)] {
            let keys = memory.candidates(usage: lead(first, second), thresholds: [80], now: now)
            #expect(keys.count == alerts); keys.forEach { memory.mark($0) }
        }
        // An expired window does not silence the other one.
        #expect(memory.candidates(usage: pair(-1, 90000, 85), thresholds: [80], now: now).count == 1)
    }

    @Test func impossibleResetDateIsDropped() {
        for seconds in [1e20, -1e20, .infinity] {
            let window = UsageWindow(id: "q", label: "Q", percent: 90, resetsAt: Date(timeIntervalSince1970: seconds))
            #expect(window.resetsAt == nil)
            var memory = NotificationMemory()
            #expect(memory.candidates(usage: .init(accountId: UUID(), windows: [window], source: "test"), thresholds: [80], now: Date()).count == 1)
        }
    }
}
