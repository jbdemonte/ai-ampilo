import Foundation
import Testing
@testable import AIUsageCore
@testable import AIUsage

private actor DeepSeekHTTP: HTTPClient {
    var requests: [URLRequest] = []
    var result: HTTPResult
    init(status: Int = 200, body: String = #"{"is_available":true,"balance_infos":[{"currency":"USD","total_balance":"110.00","granted_balance":"10.00","topped_up_balance":"100.00"}]}"#, retryAfter: String? = nil) {
        result = .init(data: Data(body.utf8), status: status, retryAfter: retryAfter)
    }
    func get(_ request: URLRequest) -> HTTPResult { requests.append(request); return result }
}

private actor FakeAPIKeyStore: APIKeyStoring {
    var readResult: Result<String, ErrorKind>
    var deleteError: ErrorKind?
    var saved: [String] = []
    var deleted: [Account] = []
    init(key: String? = "sk-test_123") {
        if let key { readResult = .success(key) } else { readResult = .failure(.keyMissing) }
    }
    func read(account: Account) async throws -> String { try readResult.get() }
    func save(_ key: String, for account: Account) async throws {
        saved.append(key)
        readResult = .success(key)
    }
    func delete(for account: Account) async throws {
        if let deleteError { throw deleteError }
        deleted.append(account)
        readResult = .failure(.keyMissing)
    }
    func setDeleteError(_ error: ErrorKind) { deleteError = error }
}

private final class FakeProcessRunner: ProcessInputRunning, @unchecked Sendable {
    struct Call: Sendable {
        var executable: String
        var arguments: [String]
        var input: Data
    }
    private let lock = NSLock()
    private var calls: [Call] = []
    private var results: [ProcessResult]
    init(_ results: [ProcessResult] = []) { self.results = results }
    func run(_ executable: String, arguments: [String], environment: [String: String], timeout: TimeInterval, input: Data) async throws -> ProcessResult {
        try lock.withLock {
            calls.append(.init(executable: executable, arguments: arguments, input: input))
            guard !results.isEmpty else { throw ErrorKind.process }
            return results.removeFirst()
        }
    }
    var recorded: [Call] { lock.withLock { calls } }
}

private func keychainResult(_ text: String = "", code: Int32 = 0) -> ProcessResult {
    .init(stdout: Data(text.utf8), stderr: Data(), exitCode: code)
}
private func decodedDeepSeek(_ json: String) throws -> DeepSeekBalanceResponse {
    try JSONDecoder().decode(DeepSeekBalanceResponse.self, from: Data(json.utf8))
}
private func deepSeekAccount(source: APIKeySource? = .stored, id: UUID = UUID()) -> Account {
    Account(id: id, provider: .deepseek, apiKeySource: source)
}
private func decimal(_ value: String) -> Decimal {
    Decimal(string: value, locale: Locale(identifier: "en_US_POSIX"))!
}

@Suite struct DeepSeekDecodingTests {
    @Test func oneAndTwoCurrencies() throws {
        let one = try decodedDeepSeek(#"{"is_available":true,"balance_infos":[{"currency":"USD","total_balance":"110.00"}]}"#)
        let oneBalances = try one.balances()
        #expect(oneBalances == [Balance(currency: "USD", amount: decimal("110.00"))])
        let two = try decodedDeepSeek(#"{"is_available":true,"balance_infos":[{"currency":"USD","total_balance":"110.00"},{"currency":"CNY","total_balance":"-0.50"}]}"#)
        let balances = try two.balances()
        #expect(balances.map(\.currency) == ["USD", "CNY"])
        #expect(balances.map(\.amount) == [decimal("110.00"), decimal("-0.50")])
    }
    @Test func emptyListRequiresUnavailableAccount() throws {
        let unavailable = try decodedDeepSeek(#"{"is_available":false,"balance_infos":[]}"#)
        let unavailableBalances = try unavailable.balances()
        #expect(unavailableBalances.isEmpty)
        let available = try decodedDeepSeek(#"{"is_available":true,"balance_infos":[]}"#)
        #expect(throws: ErrorKind.malformed) { try available.balances() }
    }
    @Test(arguments: [
        #"{"is_available":true,"balance_infos":[{"currency":"USD","total_balance":"12,5"}]}"#,
        #"{"is_available":true,"balance_infos":[{"currency":"USD","total_balance":"1.2.3"}]}"#,
        #"{"is_available":true,"balance_infos":[{"currency":"usd","total_balance":"1.00"}]}"#,
        #"{"is_available":true,"balance_infos":[{"currency":"US","total_balance":"1.00"}]}"#
    ]) func invalidAmountsAndCurrencies(json: String) throws {
        let response = try decodedDeepSeek(json)
        #expect(throws: ErrorKind.malformed) { try response.balances() }
    }
}

@Suite struct DeepSeekProviderTests {
    @Test func requestCarriesKeyOnlyInTheAuthorizationHeader() async throws {
        let http = DeepSeekHTTP(), account = deepSeekAccount()
        let usage = try await DeepSeekProvider(keys: FakeAPIKeyStore(key: "sk-test_123"), http: http)
            .fetch(account: account, binary: "")
        let request = try #require(await http.requests.first)
        #expect(request.url?.absoluteString == "https://api.deepseek.com/user/balance")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer sk-test_123")
        #expect(request.value(forHTTPHeaderField: "Accept") == "application/json")
        #expect(request.timeoutInterval == 20)
        #expect(usage.balances == [Balance(currency: "USD", amount: decimal("110.00"))])
        #expect(usage.balanceAvailable == true)
        #expect(usage.windows.isEmpty)
        #expect(usage.source == "deepseek-balance")
        #expect(usage.identity?.plan == "apiKey")
        #expect(usage.providerIdentity == ProviderIdentity())
    }
    @Test func statusCodesMapToExpectedErrors() async throws {
        let expected: [Int: ErrorKind] = [401: .keyInvalid, 403: .accessDenied, 429: .rateLimited, 500: .server, 418: .malformed]
        for (status, kind) in expected {
            let http = DeepSeekHTTP(status: status, retryAfter: "900")
            do {
                _ = try await DeepSeekProvider(keys: FakeAPIKeyStore(), http: http).fetch(account: deepSeekAccount(), binary: "")
                Issue.record("Expected failure for \(status)")
            } catch {
                let failure = try #require(error as? ProviderFailure)
                #expect(failure.kind == kind)
                if status == 429 { #expect(failure.retryAfter == 900) }
            }
        }
    }
    @Test func malformedBodyIsRejected() async throws {
        for body in [#"{"is_available":true}"#, #"{"is_available":true,"balance_infos":[]}"#, "not json"] {
            do {
                _ = try await DeepSeekProvider(keys: FakeAPIKeyStore(), http: DeepSeekHTTP(body: body)).fetch(account: deepSeekAccount(), binary: "")
                Issue.record("Expected malformed response")
            } catch {
                #expect((error as? ProviderFailure)?.kind == .malformed)
            }
        }
    }
    @Test func invalidKeyNeverReachesTheNetwork() async throws {
        for key in ["bad key!", "sk-test\n", String(repeating: "a", count: 257)] {
            let runner = FakeProcessRunner([keychainResult(key + "\n")]), http = DeepSeekHTTP()
            let provider = DeepSeekProvider(keys: KeychainAPIKeyStore(runner: runner), http: http)
            do {
                _ = try await provider.fetch(account: deepSeekAccount(), binary: "")
                Issue.record("Expected key rejection")
            } catch {
                #expect((error as? ProviderFailure)?.kind == .keyMissing)
            }
            #expect(await http.requests.isEmpty)
        }
    }
}

@Suite struct KeychainAPIKeyStoreTests {
    @Test func storedItemArguments() async throws {
        let id = UUID(), runner = FakeProcessRunner([keychainResult("sk-test_123\n")])
        let key = try await KeychainAPIKeyStore(runner: runner).read(account: deepSeekAccount(id: id))
        #expect(key == "sk-test_123")
        let call = try #require(runner.recorded.first)
        #expect(call.executable == "/usr/bin/security")
        #expect(call.arguments == ["find-generic-password", "-s", KeychainAPIKeyStore.widgetService, "-a", id.uuidString, "-w"])
    }
    @Test func candidatesListMatchingNamesWithoutReadingSecrets() async throws {
        let dump = """
        keychain: "/Users/x/Library/Keychains/login.keychain-db"
        version: 512
        class: "genp"
        attributes:
            0x00000007 <blob>="duo-deepseek"
            "acct"<blob>="duo"
            "svce"<blob>="duo-deepseek"
        keychain: "/Users/x/Library/Keychains/login.keychain-db"
        class: "genp"
        attributes:
            "acct"<blob>="DeepSeek-work"
            "svce"<blob>="api-keys"
        keychain: "/Users/x/Library/Keychains/login.keychain-db"
        class: "genp"
        attributes:
            "acct"<blob>="11111111-1111-4111-8111-111111111111"
            "svce"<blob>="\(KeychainAPIKeyStore.widgetService)"
        keychain: "/Users/x/Library/Keychains/login.keychain-db"
        class: "genp"
        attributes:
            "acct"<blob>=<NULL>
            "svce"<blob>="deepseek-no-account"
        keychain: "/Users/x/Library/Keychains/login.keychain-db"
        class: "genp"
        attributes:
            "acct"<blob>=0x64C3A9  "d\\303\\251"
            "svce"<blob>="deepseek-hex"
        keychain: "/Users/x/Library/Keychains/login.keychain-db"
        class: "genp"
        attributes:
            "acct"<blob>=0x610A62  "a\\012b"
            "svce"<blob>="deepseek-control"
        keychain: "/Users/x/Library/Keychains/login.keychain-db"
        class: "genp"
        attributes:
            "acct"<blob>="work"
            "svce"<blob>="keychain: deepseek-work"
        keychain: "/Users/x/Library/Keychains/login.keychain-db"
        class: "genp"
        attributes:
            "acct"<blob>="twice"
            "svce"<blob>="deepseek-twice"
        keychain: "/Users/x/Library/Keychains/other.keychain-db"
        class: "genp"
        attributes:
            "acct"<blob>="twice"
            "svce"<blob>="deepseek-twice"
        keychain: "/Users/x/Library/Keychains/login.keychain-db"
        class: "inet"
        attributes:
            "acct"<blob>="me"
            "srvr"<blob>="platform.deepseek.com"
            "svce"<blob>="deepseek-web"
        keychain: "/Users/x/Library/Keychains/login.keychain-db"
        class: "genp"
        attributes:
            "acct"<blob>="jbd"
            "svce"<blob>="Claude Code-credentials"
        """
        let runner = FakeProcessRunner([keychainResult(dump)])
        let items = try await KeychainAPIKeyStore(runner: runner).candidates(matching: "deepseek")
        #expect(items == [.init(service: "api-keys", account: "DeepSeek-work"),
                          .init(service: "duo-deepseek", account: "duo"), .init(service: "keychain: deepseek-work", account: "work")])
        #expect(runner.recorded.map(\.arguments) == [["dump-keychain"]])
        let failing = FakeProcessRunner([keychainResult(code: 1)])
        await #expect(throws: ErrorKind.process) { try await KeychainAPIKeyStore(runner: failing).candidates(matching: "deepseek") }
    }
    @Test func externalItemArguments() async throws {
        var account = deepSeekAccount(source: .keychainItem)
        account.apiKeychainService = "duo-deepseek"
        account.apiKeychainAccount = "duo"
        let runner = FakeProcessRunner([keychainResult("sk-external\n")])
        let key = try await KeychainAPIKeyStore(runner: runner).read(account: account)
        #expect(key == "sk-external")
        let call = try #require(runner.recorded.first)
        #expect(call.arguments == ["find-generic-password", "-s", "duo-deepseek", "-a", "duo", "-w"])
    }
    @Test func missingOrReservedReferencesFailWithoutProcess() async throws {
        var reserved = deepSeekAccount(source: .keychainItem)
        reserved.apiKeychainService = KeychainAPIKeyStore.widgetService
        reserved.apiKeychainAccount = "duo"
        var missingService = deepSeekAccount(source: .keychainItem)
        missingService.apiKeychainAccount = "duo"
        var missingAccount = deepSeekAccount(source: .keychainItem)
        missingAccount.apiKeychainService = "duo-deepseek"
        let accounts = [deepSeekAccount(source: nil), missingAccount, reserved, missingService]
        for account in accounts {
            let runner = FakeProcessRunner()
            do {
                _ = try await KeychainAPIKeyStore(runner: runner).read(account: account)
                Issue.record("Expected missing key")
            } catch { #expect(error as? ErrorKind == .keyMissing) }
            #expect(runner.recorded.isEmpty)
        }
    }
    @Test func exit44MissingAndMalformedOutput() async throws {
        let missing = FakeProcessRunner([keychainResult("", code: 44)])
        do { _ = try await KeychainAPIKeyStore(runner: missing).read(account: deepSeekAccount()); Issue.record("Expected missing key") }
        catch { #expect(error as? ErrorKind == .keyMissing) }
        for key in ["bad key!", "sk-test\n", String(repeating: "a", count: 257)] {
            let malformed = FakeProcessRunner([keychainResult(key + "\n")])
            do { _ = try await KeychainAPIKeyStore(runner: malformed).read(account: deepSeekAccount()); Issue.record("Expected invalid key") }
            catch { #expect(error as? ErrorKind == .keyMissing) }
        }
        let failed = FakeProcessRunner([keychainResult("", code: 1)])
        do { _ = try await KeychainAPIKeyStore(runner: failed).read(account: deepSeekAccount()); Issue.record("Expected process failure") }
        catch { #expect(error as? ErrorKind == .process) }
    }
    @Test func saveValidatesBeforeStartingSecurityAndUsesStdinOnly() async throws {
        let invalid = FakeProcessRunner()
        for key in ["bad key!", "sk-test\n", String(repeating: "a", count: 257)] {
            do { try await KeychainAPIKeyStore(runner: invalid).save(key, for: deepSeekAccount()); Issue.record("Expected invalid key") }
            catch { #expect(error as? ErrorKind == .keyInvalid) }
        }
        #expect(invalid.recorded.isEmpty)

        let id = UUID(), key = "sk-test_123"
        let runner = FakeProcessRunner([keychainResult(), keychainResult(key + "\n")])
        try await KeychainAPIKeyStore(runner: runner).save(key, for: deepSeekAccount(id: id))
        let calls = runner.recorded
        #expect(calls.count == 2)
        #expect(calls[0].arguments == ["-i"])
        #expect(calls[0].input == Data("add-generic-password -U -s com.jbd.AIUsage.deepseek -a \(id.uuidString) -w \(key)\n".utf8))
        #expect(!calls[0].arguments.joined().contains(key))
        #expect(calls[1].arguments.first == "find-generic-password")
    }
    @Test func saveDetectsSilentFailure() async throws {
        let runner = FakeProcessRunner([keychainResult(), keychainResult("sk-other\n")])
        do { try await KeychainAPIKeyStore(runner: runner).save("sk-test_123", for: deepSeekAccount()); Issue.record("Expected storage failure") }
        catch { #expect(error as? ErrorKind == .storage) }
    }
    @Test func deleteOnlyTargetsTheWidgetItem() async throws {
        let id = UUID(), runner = FakeProcessRunner([keychainResult(), keychainResult("", code: 44)]), store = KeychainAPIKeyStore(runner: runner)
        try await store.delete(for: deepSeekAccount(id: id))
        try await store.delete(for: deepSeekAccount(id: id)) // Missing widget item (44).
        try await store.delete(for: deepSeekAccount(source: .keychainItem, id: id))
        let calls = runner.recorded
        #expect(calls.count == 2)
        for call in calls {
            #expect(call.arguments == ["delete-generic-password", "-s", KeychainAPIKeyStore.widgetService, "-a", id.uuidString])
            #expect(!call.arguments.contains("duo-deepseek"))
        }
        let failed = FakeProcessRunner([keychainResult("", code: 1)])
        do { try await KeychainAPIKeyStore(runner: failed).delete(for: deepSeekAccount()); Issue.record("Expected storage failure") }
        catch { #expect(error as? ErrorKind == .storage) }
    }
}

private actor SuspendedBalance: HTTPClient {
    var started = false
    private var resume: CheckedContinuation<HTTPResult, Never>?
    func get(_ request: URLRequest) async -> HTTPResult {
        started = true
        return await withCheckedContinuation { resume = $0 }
    }
    func finish() {
        let body = #"{"is_available":true,"balance_infos":[{"currency":"USD","total_balance":"99.00"}]}"#
        resume?.resume(returning: .init(data: Data(body.utf8), status: 200))
        resume = nil
    }
}

@Suite @MainActor struct DeepSeekAccountStoreTests {
    private let paths = AppPaths(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))

    @Test func newAccountWriteFailureDeletesTheCreatedKey() async throws {
        defer { try? FileManager.default.removeItem(at: paths.root) }
        let keys = FakeAPIKeyStore(key: nil), store = UsageStore(paths: paths, apiKeys: keys)
        // Force an atomic accounts.json write to fail.
        try FileManager.default.createDirectory(at: paths.file("accounts.json"), withIntermediateDirectories: true)
        let account = deepSeekAccount()
        await #expect(throws: ErrorKind.storage) { try await store.saveAPIKeyAccount(account, apiKey: "test-new") }
        #expect(await keys.deleted == [account])
        #expect(store.accounts.isEmpty)
    }

    @Test func failedReplacementRestoresThePreviousKey() async throws {
        defer { try? FileManager.default.removeItem(at: paths.root) }
        let keys = FakeAPIKeyStore(), store = UsageStore(paths: paths, apiKeys: keys)
        let account = deepSeekAccount()
        try await store.saveAPIKeyAccount(account, apiKey: "test-original")
        let history = HistoryStore(paths: paths)
        #expect(history.record(AccountUsage(accountId: account.id, windows: [], source: "test", balances: [.init(currency: "USD", amount: 5)])))
        let config = paths.file("accounts.json")
        try FileManager.default.moveItem(at: config, to: paths.file("backup.json"))
        try FileManager.default.createDirectory(at: config, withIntermediateDirectories: false)
        await #expect(throws: ErrorKind.storage) { try await store.saveAPIKeyAccount(account, apiKey: "test-replacement") }
        #expect(try await keys.read(account: account) == "test-original")
        // The rollback also brings back the balance history set aside for the replacement.
        #expect(history.samples(for: account.id, since: .distantPast).count == 1)
        #expect(store.accounts == [account])
    }

    @Test func missingOrInvalidStoredKeyHasNoSideEffects() async throws {
        defer { try? FileManager.default.removeItem(at: paths.root) }
        let keys = FakeAPIKeyStore(key: nil), store = UsageStore(paths: paths, apiKeys: keys)
        let account = deepSeekAccount()
        await #expect(throws: ErrorKind.keyMissing) { try await store.saveAPIKeyAccount(account, apiKey: "") }
        await #expect(throws: ErrorKind.keyInvalid) { try await store.saveAPIKeyAccount(account, apiKey: " test-key") }
        #expect(await keys.saved.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: paths.file("accounts.json").path))
    }

    @Test func storedAndExternalItemsHaveIndependentLifetimes() async throws {
        defer { try? FileManager.default.removeItem(at: paths.root) }
        let keys = FakeAPIKeyStore(), store = UsageStore(paths: paths, apiKeys: keys)
        let account = deepSeekAccount()
        try await store.saveAPIKeyAccount(account, apiKey: "test-new")
        let usage = AccountUsage(accountId: account.id, windows: [], source: "fixture", balances: [.init(currency: "USD", amount: 42)])
        store.states[account.id] = .ok(usage)
        store.saveCache()
        await keys.setDeleteError(.storage)
        await store.remove(account.id)
        #expect(store.accounts == [account])
        #expect(store.states[account.id]?.usage == usage)
        #expect(try paths.read(CacheDocument.self, from: "cache.json")?.accounts.first?.balances == usage.balances)
        #expect(store.storageError != nil)

        var external = account
        external.apiKeySource = .keychainItem
        external.apiKeychainService = "test-service"
        external.apiKeychainAccount = "test-account"
        store.storageError = nil
        try await store.saveAPIKeyAccount(external, apiKey: nil)
        #expect(store.accounts == [external])
        #expect(try paths.read([Account].self, from: "accounts.json") == [external])
        #expect(store.storageError != nil)
        await store.remove(account.id)
        #expect(store.accounts.isEmpty)
    }

    @Test func changedKeyCannotRecoverOldBalanceAfterRestartOr401() async throws {
        defer { try? FileManager.default.removeItem(at: paths.root) }
        let keys = FakeAPIKeyStore(), http = DeepSeekHTTP()
        let store = UsageStore(paths: paths, apiKeys: keys, http: http)
        var account = deepSeekAccount()
        let first = "test-old-secret", second = "test-new-secret"
        try await store.saveAPIKeyAccount(account, apiKey: first)
        #expect(await http.requests.isEmpty)
        await store.refresh(.account, only: account.id)
        #expect(store.states[account.id]?.usage?.balances?.first?.amount == 110)
        account.label = "Renamed"
        try await store.saveAPIKeyAccount(account, apiKey: "")
        #expect(store.states[account.id]?.usage?.balances?.first?.amount == 110)
        try await store.saveAPIKeyAccount(account, apiKey: second)
        #expect(store.states[account.id] == nil)
        await store.refresh(.account, only: account.id)
        #expect(store.deferred[account.id] != nil)
        #expect(await http.requests.count == 1)
        let restarted = UsageStore(paths: paths, apiKeys: keys, http: DeepSeekHTTP(status: 401))
        #expect(restarted.states[account.id] == nil)
        await restarted.refresh(.account, only: account.id)
        guard case .error(_, nil) = restarted.states[account.id] else {
            Issue.record("Expected an error with no cached balance"); return
        }
        let diagnostic = DiagnosticReport(binaryPaths: [:], cliVersions: [:],
                                          accounts: [.init(account: account, state: restarted.states[account.id])])
        for data in [try Data(contentsOf: paths.file("accounts.json")), try Data(contentsOf: paths.file("cache.json")),
                     try JSONEncoder().encode(diagnostic)] {
            let contents = String(decoding: data, as: UTF8.self)
            for key in [first, second] {
                #expect(!contents.contains(key) && !contents.contains(digest(key)))
            }
        }
        await restarted.remove(account.id)
        #expect(await keys.deleted == [account])
    }

    @Test func editorAndManualButtonShowTheirOwnRetryDelays() async throws {
        defer { try? FileManager.default.removeItem(at: paths.root) }
        let store = UsageStore(paths: paths, apiKeys: FakeAPIKeyStore(), http: DeepSeekHTTP(status: 500))
        let account = deepSeekAccount()
        try await store.saveAPIKeyAccount(account, apiKey: "test-key")
        await store.refresh(.account, only: account.id)
        await store.refresh(.account, only: account.id)
        let editorDeadline = try #require(store.deferred[account.id])
        #expect(editorDeadline.timeIntervalSinceNow > 120)
        await store.refresh(.popover, only: account.id)
        let manualDeadline = try #require(store.manualDeferred[account.id])
        #expect(manualDeadline < editorDeadline)
        #expect(manualDeadline.timeIntervalSinceNow <= 121)
        #expect(store.deferred[account.id] == editorDeadline)
    }

    @Test func lateBalanceCannotRepopulateCacheAfterRotation() async throws {
        defer { try? FileManager.default.removeItem(at: paths.root) }
        let http = SuspendedBalance()
        let store = UsageStore(paths: paths, apiKeys: FakeAPIKeyStore(), http: http)
        let account = deepSeekAccount()
        try await store.saveAPIKeyAccount(account, apiKey: "test-original")
        let reading = Task { await store.refresh(.account, only: account.id) }
        while !(await http.started) { await Task.yield() }
        try await store.saveAPIKeyAccount(account, apiKey: "test-replacement")
        await http.finish()
        await reading.value
        #expect(store.states[account.id] == nil)
        #expect(try paths.read(CacheDocument.self, from: "cache.json")?.accounts.isEmpty == true)
    }
}

private actor RecordingProvider: UsageProvider {
    let usage: AccountUsage
    var binaries: [String] = []
    init(_ usage: AccountUsage) { self.usage = usage }
    func fetch(account: Account, binary: String, includeExtras: Bool, forceIdentity: Bool) async throws -> AccountUsage {
        binaries.append(binary)
        return usage
    }
}

@Suite struct DeepSeekEngineTests {
    private func usage(for account: Account) -> AccountUsage {
        AccountUsage(accountId: account.id, identity: .init(plan: "apiKey"), windows: [], source: "deepseek-balance",
                     balances: [Balance(currency: "USD", amount: decimal("110.00"))], balanceAvailable: true)
    }
    @Test func refreshesWithoutABinary() async {
        let account = Account(provider: .deepseek)
        let provider = RecordingProvider(usage(for: account))
        let engine = UsageEngine(deepseek: provider)
        guard case .success(let fetched) = await engine.refresh(account: account, settings: Settings(), reason: .manual) else {
            Issue.record("Expected success"); return
        }
        #expect(fetched.balances?.first == Balance(currency: "USD", amount: decimal("110.00")))
        #expect(await provider.binaries == [""])
        await engine.stop()
    }
    @Test func accountRefreshRefusedByRateGateIsSkippedWithDelay() async {
        let account = Account(provider: .deepseek)
        let engine = UsageEngine(deepseek: RecordingProvider(usage(for: account)))
        _ = await engine.refresh(account: account, settings: Settings(), reason: .account)
        guard case .skipped(let delay) = await engine.refresh(account: account, settings: Settings(), reason: .account) else {
            Issue.record("Expected rate gate skip"); return
        }
        #expect(delay > 0)
        await engine.stop()
    }
}

@Suite struct DeepSeekCompatibilityTests {
    @Test func multipleAPIKeyAccountsAllowedButCursorStillRefused() throws {
        let first = Account(provider: .deepseek), second = Account(provider: .deepseek)
        try AppPaths().validate(second, among: [first])
        #expect(Provider.deepseek.supportsMultipleAccounts)
        #expect(!Provider.cursor.supportsMultipleAccounts)
        #expect(throws: ErrorKind.invalidConfig) { try AppPaths().validate(Account(provider: .cursor), among: [Account(provider: .cursor)]) }
        #expect(throws: ErrorKind.invalidConfig) {
            try AppPaths().validate(Account(provider: .deepseek, configDirMode: .custom, configDir: URL(fileURLWithPath: "/tmp/deepseek-test")), among: [])
        }
    }
    @Test func oldAccountsAndCacheStillDecode() throws {
        let oldAccount = Data(#"[{"id":"11111111-1111-1111-1111-111111111111","provider":"claude","label":"Old","configDirMode":"cliDefault","enabled":true,"createdAt":0}]"#.utf8)
        let accounts = try JSONDecoder().decode([Account].self, from: oldAccount)
        #expect(accounts[0].apiKeySource == nil)
        let oldCache = Data(#"{"version":1,"accounts":[{"accountId":"11111111-1111-1111-1111-111111111111","windows":[],"fetchedAt":0,"source":"test","hashedIdentity":{}}],"notifications":{"sent":[],"reconnect":[]}}"#.utf8)
        let cache = try JSONDecoder().decode(CacheDocument.self, from: oldCache)
        #expect(cache.accounts[0].balances == nil)
        #expect(cache.accounts[0].balanceAvailable == nil)
        #expect(cache.accounts[0].restored.balances == nil)
    }
    @Test func balancesSurviveTheCacheRoundTrip() throws {
        let balances = [Balance(currency: "USD", amount: decimal("110.00")),
                        Balance(currency: "CNY", amount: decimal("12.50"))]
        let usage = AccountUsage(accountId: UUID(), identity: .init(plan: "apiKey"), windows: [], source: "deepseek-balance",
                                 balances: balances, balanceAvailable: false)
        let data = try JSONEncoder().encode(CacheDocument(accounts: [.init(usage)]))
        let restored = try JSONDecoder().decode(CacheDocument.self, from: data).accounts[0].restored
        #expect(restored.balances == balances)
        #expect(restored.balanceAvailable == false)
    }
}
