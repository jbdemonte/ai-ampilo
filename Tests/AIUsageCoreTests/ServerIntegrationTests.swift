import Foundation
import Testing
@testable import AIUsageCore
@testable import AIUsage

private let serverDate = Date(timeIntervalSince1970: 1_800_000_000)
private func counters(_ n: UInt64, _ scope: ServerScope = .server, generation: String? = nil) -> ServerCounters {
    .init(scope: scope, generation: generation, readings: [.init(model: "A:B", direction: .input, value: n)])
}

private func usage(_ id: UUID, _ offset: Int, _ values: ServerCounters) -> AccountUsage {
    let date = serverDate.addingTimeInterval(Double(offset))
    let source = ServerSourceSnapshot(kind: .json, state: .success, date: date, counters: values)
    return AccountUsage(accountId: id, windows: [], fetchedAt: date, source: "server",
                        server: .init(sources: [source], updatedAt: date))
}

private func tempServerPaths() -> AppPaths {
    AppPaths(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
}

@Suite struct TokenHistoryTests {
    @Test func restartBaselineZeroScopeAndGap() throws {
        let paths = tempServerPaths(), id = UUID()
        defer { try? FileManager.default.removeItem(at: paths.root) }
        let history = HistoryStore(paths: paths)
        for (i, n) in [100, 130, 4, 12].enumerated() {
            #expect(history.record(usage(id, i * 120, counters(UInt64(n)))))
        }
        let reopened = HistoryStore(paths: paths)
        #expect(!reopened.record(usage(id, 400, counters(12))))
        #expect(reopened.record(usage(id, 4800, counters(12))))
        #expect(reopened.record(usage(id, 5000, counters(200, .personal))))
        #expect(reopened.record(usage(id, 5100, counters(209, .personal))))
        let start = serverDate.addingTimeInterval(120), end = serverDate.addingTimeInterval(5100)
        var result = TokenDerived()
        result.collect(account: id, start: start, end: end, width: 120) { visit in
            reopened.visitServerSamples(for: id, since: start, until: end, visit)
        }
        let key = try #require(result.series.first { $0.scope == .server })
        let personal = try #require(result.series.first { $0.scope == .personal })
        #expect(result.totals[key]?.tokens == 38)
        #expect(result.totals[key]?.overlappingStart == true)
        #expect(result.totals[key]?.rupture == true)
        #expect(result.totals[key]?.catchUp == true)
        #expect(result.buckets[key]?.map(\.value) == [30, 8, 0])
        #expect(result.totals[personal]?.tokens == 9)
        #expect(result.series.count == 2)
        try reopened.removeAll()
        #expect(reopened.samples(for: id, since: .distantPast).isEmpty)
    }

    @Test func compareBeforeGrouping() throws {
        func sample(_ a: Int, _ b: Int) throws -> ServerCounters {
            let text = "in_total{replica=\"first\"} \(a)\nin_total{replica=\"second\"} \(b)"
            let reading = try ServerPrometheusParser.parse(Data(text.utf8), selection: .init(input: "in_total", output: nil, modelLabel: nil), fetchedAt: serverDate)
            return try #require(reading.counters)
        }
        let old = try sample(100, 100), next = try sample(5, 120)
        let observation = try #require(ServerTokenMath.observation(previous: old, previousAt: serverDate,
            next: next, nextAt: serverDate.addingTimeInterval(60)))
        #expect(observation.rupture && observation.partialCoverage)
        #expect(observation.deltas.map(\.tokens) == [20])
        let line = HistorySample(t: serverDate, counters: next).line
        #expect(!line.contains("replica") && !line.contains("first"))
        #expect(HistorySample(line: line)?.counters == next)
        for generation in [nil, "2"] as [String?] {
            let delta = ServerTokenMath.observation(previous: counters(2, generation: generation), previousAt: serverDate,
                next: counters(999, generation: "3"), nextAt: serverDate.addingTimeInterval(60))
            #expect(delta?.rupture == true && delta?.deltas.isEmpty == true)
        }
    }

    @Test func capIsServerOnlyAndKeepsWholeLines() throws {
        let paths = tempServerPaths(), id = UUID(), other = UUID()
        defer { try? FileManager.default.removeItem(at: paths.root) }
        let size = HistorySample(usage(id, 0, counters(1))).line.utf8.count + 1
        let store = HistoryStore(paths: paths, serverFileCap: size * 2)
        for i in 0..<4 {
            for account in [id, other] { #expect(store.record(usage(account, i, counters(UInt64(i))))) }
        }
        store.maintain(keeping: [id, other], serverKeeping: [id], now: serverDate)
        #expect(store.samples(for: id, since: .distantPast).compactMap { $0.counters?.readings.first?.value } == [2, 3])
        #expect(store.samples(for: other, since: .distantPast).count == 4)
        store.maintain(keeping: [id, other], serverKeeping: [id], now: serverDate.addingTimeInterval(731 * 86400))
        #expect(store.samples(for: id, since: .distantPast).isEmpty)
    }

    @Test func localDaysHaveCalendarBoundaries() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "Europe/Paris"))
        for (month, day, hours) in [(3, 29, 23), (10, 25, 25)] {
            let noon = try #require(calendar.date(from: DateComponents(year: 2026, month: month, day: day, hour: 12)))
            let start = localDayStart(noon, calendar: calendar)
            let next = localDayStart(noon.addingTimeInterval(86400), calendar: calendar)
            #expect(next.timeIntervalSince(start) == Double(hours * 3600))
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AMPILO_YEAR_TEST"] == "1"))
    func streamedYear() throws {
        let paths = tempServerPaths(), id = UUID()
        defer { try? FileManager.default.removeItem(at: paths.root) }
        let url = paths.file("history/\(id.uuidString).jsonl")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: url)
        let handle = try FileHandle(forWritingTo: url)
        let values = ServerCounters(readings: (0..<20).map { .init(model: "demo\($0)", direction: .input, value: 10) })
        let template = HistorySample(t: serverDate, counters: values).line
        var batch = Data()
        let count = 365 * 288
        for i in 0..<count {
            let line = template.replacingOccurrences(of: "1800000000", with: String(1800000000 + i * 300))
            batch.append(contentsOf: (line + "\n").utf8)
            if batch.count > 262144 { try handle.write(contentsOf: batch); batch.removeAll(keepingCapacity: true) }
        }
        try handle.write(contentsOf: batch)
        let size = try handle.offset()
        try handle.close()
        var result = TokenDerived()
        let end = serverDate.addingTimeInterval(365 * 86400)
        let duration = ContinuousClock().measure {
            result.collect(account: id, start: serverDate, end: end, width: HistoryRange.d365.bucket) { visit in
                HistoryStore(paths: paths).visitServerSamples(for: id, since: serverDate, until: end, visit)
            }
        }
        #expect(result.series.count == 20)
        print("Year fixture \(size) bytes, \(count) samples, \(duration)")
    }
}

private actor ServerFakeKeys: APIKeyStoring {
    var key: String?
    var failDeletion = false
    func refuseDeletion() { failDeletion = true }
    func read(account: Account) throws -> String {
        guard let key else { throw ErrorKind.keyMissing }
        return key
    }
    func save(_ key: String, for account: Account) { self.key = key }
    func delete(for account: Account) throws {
        if failDeletion { throw ErrorKind.storage }
        key = nil
    }
}

private actor StubServer: ServerFetching {
    let status: Int
    var calls = 0
    init(_ status: Int = 200) { self.status = status }
    func fetch(_ request: URLRequest) throws -> ServerHTTPResponse {
        calls += 1
        if request.url?.lastPathComponent == "models" {
            return .init(data: Data(#"{"data":[{"id":"sample"}]}"#.utf8), status: 200)
        }
        return .init(data: Data("vllm:prompt_tokens_total 40".utf8), status: status, retryAfter: "900")
    }
}

@Suite struct ServerConnectionTests {
    @MainActor @Test func renameKeepsKeyAndHistoryAndFailedDeleteKeepsAccount() async throws {
        let paths = tempServerPaths(), keys = ServerFakeKeys(), http = StubServer()
        defer { try? FileManager.default.removeItem(at: paths.root) }
        let store = UsageStore(paths: paths, serverKeys: keys, server: ServerProvider(http: http, keys: keys))
        let account = Account(provider: .server, server: .init(baseURL: "http://127.0.0.1:8384", bearer: true))
        try await store.saveServerAccount(account, apiKey: "test-key-marker")
        store.online = false
        await store.refresh(.scheduled)
        #expect(await http.calls == 2)
        var renamed = try #require(store.accounts.first)
        renamed.label = "Second"
        try await store.saveServerAccount(renamed, apiKey: nil)
        #expect(await keys.key == "test-key-marker")
        #expect(await store.history(for: account.id, since: .distantPast).count == 1)
        for file in ["accounts.json", "cache.json", "history/\(account.id.uuidString).jsonl"] {
            let content = try String(contentsOf: paths.file(file), encoding: .utf8)
            #expect(!content.contains("test-key-marker"))
            if file != "accounts.json" { #expect(!content.contains("127.0.0.1")) }
        }
        await keys.refuseDeletion()
        await store.remove(account.id)
        #expect(store.accounts.count == 1)
    }

    @MainActor @Test func failedSaveRollsBackKey() async throws {
        let paths = tempServerPaths(), keys = ServerFakeKeys()
        defer { try? FileManager.default.removeItem(at: paths.root) }
        let store = UsageStore(paths: paths, serverKeys: keys)
        try FileManager.default.createDirectory(at: paths.file("accounts.json"), withIntermediateDirectories: true)
        let account = Account(provider: .server, server: .init(baseURL: "https://example.org", bearer: true))
        await #expect(throws: (any Error).self) { try await store.saveServerAccount(account, apiKey: "fixture") }
        #expect(await keys.key == nil)
        #expect(store.accounts.isEmpty)
    }

    @Test func partialSuccessAndSharedPause() async throws {
        let pauses = ServerOriginPauses(jitter: { 0 }), stub = StubServer(429)
        let provider = ServerProvider(http: stub, pauses: pauses)
        let config = ServerConfig(baseURL: "https://example.org/api")
        let start = ContinuousClock.now
        let result = try await provider.fetchResult(account: .init(provider: .server, server: config))
        #expect(start.duration(to: .now) < .seconds(5))
        #expect(result.usage.server?.hasSuccess == true)
        #expect(result.limitation?.retryAfter == 900)
        #expect(result.usage.server?.counters == nil)
        await #expect(throws: ProviderFailure.self) { try await provider.test(config: config, key: nil) }
        #expect(await stub.calls == 2)
        let origin = try #require(config.origin)
        #expect(await pauses.remaining(for: origin) > 890)
    }

    @Test func failedSourceKeepsDatedValuesWithoutRecording() async throws {
        let config = ServerConfig(baseURL: "https://example.org")
        let account = Account(provider: .server, server: config)
        let old = try await ServerProvider(http: StubServer()).fetchResult(account: account)
        let partial = try await ServerProvider(http: StubServer(500)).fetchResult(account: account)
        let merged = try #require(partial.usage.server?.retaining(old.usage.server))
        #expect(merged.sources.last?.state == .stale)
        #expect(merged.sources.last?.date == old.usage.server?.sources.last?.date)
        #expect(merged.counters == nil)
    }

    @Test func responseCodesAndInvalidMetrics() async throws {
        for (status, kind) in [(401, ErrorKind.keyInvalid), (403, .accessDenied), (500, .server)] {
            let config = ServerConfig(baseURL: "https://example.org", mode: .prometheus)
            let result = try await ServerProvider(http: StubServer(status)).test(config: config, key: nil)
            #expect(result.snapshots.first?.errorCode == kind.rawValue)
        }
        for body in ["# TYPE count gauge\ncount 12", "count{} 2\ncount{a=\"\"} 3"] {
            #expect(throws: ServerParseError.self) {
                try ServerPrometheusParser.parse(Data(body.utf8), selection: .init(input: "count", output: nil, modelLabel: nil), fetchedAt: serverDate)
            }
        }
    }
}

private final class FixtureProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        guard let url = request.url, request.cachePolicy == .reloadIgnoringLocalCacheData,
              request.value(forHTTPHeaderField: "Cookie") == nil else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let path = url.lastPathComponent
        if path == "timeout" || path == "cancel" {
            client?.urlProtocol(self, didFailWithError: URLError(path == "timeout" ? .timedOut : .cancelled))
            return
        }
        let headers = ["Content-Type": path == "open" ? "application/openmetrics-text" : "text/plain",
                       "Set-Cookie": "marker=1; Path=/", "Location": "https://redirect.invalid/"]
        let response = HTTPURLResponse(url: url, statusCode: path == "redirect" ? 302 : 200,
                                       httpVersion: nil, headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .allowed)
        client?.urlProtocol(self, didLoad: path == "large" ? Data(count: ServerHTTPClient.maxResponseBytes + 1) : Data("ok".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

@Suite struct ServerTransportTests {
    @Test func implicitCredentialsAndRedirectsAreRefused() async throws {
        for method in [NSURLAuthenticationMethodHTTPBasic, NSURLAuthenticationMethodHTTPDigest,
                       NSURLAuthenticationMethodClientCertificate, NSURLAuthenticationMethodNTLM] {
            #expect(ServerNoRedirect.disposition(for: method) == .cancelAuthenticationChallenge)
        }
        #expect(ServerNoRedirect.disposition(for: NSURLAuthenticationMethodServerTrust) == .performDefaultHandling)
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let source = try #require(URL(string: "https://example.org"))
        let response = try #require(HTTPURLResponse(url: source, statusCode: 307, httpVersion: nil, headerFields: nil))
        let target = try #require(URL(string: "https://other.invalid"))
        let redirect = await withCheckedContinuation { (continuation: CheckedContinuation<URLRequest?, Never>) in
            ServerNoRedirect().urlSession(session, task: session.dataTask(with: source), willPerformHTTPRedirection: response,
                                          newRequest: URLRequest(url: target)) { continuation.resume(returning: $0) }
        }
        #expect(redirect == nil)
    }

    @Test func sessionIsBoundedAndDoesNotReuseCookies() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FixtureProtocol.self]
        let client = ServerHTTPClient(configuration: config)
        func get(_ path: String) async throws -> ServerHTTPResponse {
            try await client.fetch(URLRequest(url: URL(string: "https://test.invalid/" + path)!))
        }
        #expect(config.urlCache == nil && config.urlCredentialStorage == nil && config.httpCookieStorage == nil)
        #expect(config.timeoutIntervalForResource == 15)
        #expect(try await get("first").data == Data("ok".utf8))
        #expect(try await get("redirect").status == 302)
        for (path, error) in [("timeout", ErrorKind.timeout), ("cancel", .cancelled), ("open", .malformed), ("large", .malformed)] {
            do {
                _ = try await get(path)
                Issue.record("Expected a transport error for \(path)")
            } catch let kind as ErrorKind { #expect(kind == error) }
        }
    }

    @Test func lineLimitPrecedesPublication() async throws {
        struct Large: ServerFetching {
            func fetch(_ request: URLRequest) throws -> ServerHTTPResponse {
                let models = (0..<128).map { ["name": String($0) + String(repeating: "\"", count: 250),
                                              "input_tokens_total": 1, "output_tokens_total": 2] as [String: Any] }
                return .init(data: try JSONSerialization.data(withJSONObject: ["version": 1, "models": models]), status: 200)
            }
        }
        let result = try await ServerProvider(http: Large()).test(config: .init(baseURL: "https://test.invalid", mode: .customJSON), key: nil)
        #expect(!result.ok)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AMPILO_LOCAL_FIXTURE"] != nil))
    func loopbackWithExampleBearer() async throws {
        let port = try #require(Int(ProcessInfo.processInfo.environment["AMPILO_LOCAL_FIXTURE"] ?? ""))
        let provider = ServerProvider()
        for mode in ServerMode.allCases {
            let config = ServerConfig(baseURL: "http://127.0.0.1:\(port)", mode: mode, bearer: true)
            let result = try await provider.test(config: config, key: "demo-key")
            #expect(result.snapshots.count == (mode == .automatic ? 2 : 1))
            #expect(result.snapshots.allSatisfy { $0.state == .success })
            if mode != .openAIModels { #expect(result.snapshots.last?.counters?.readings.count == 2) }
        }
    }
}

private actor RecordingKeyRunner: ProcessInputRunning {
    var calls: [[String]] = []
    func run(_ executable: String, arguments: [String], environment: [String: String], timeout: TimeInterval, input: Data) -> ProcessResult {
        calls.append(arguments)
        return ProcessResult(stdout: Data(), stderr: Data(), exitCode: 0)
    }
}

@Suite struct ServerReviewTests {
    @MainActor @Test func damagedServerIsIsolatedAndRemovable() async throws {
        let paths = tempServerPaths()
        defer { try? FileManager.default.removeItem(at: paths.root) }
        let config = ServerConfig(baseURL: "https://example.org", bearer: true)
        var broken = Account(provider: .server, server: config)
        broken.apiKeychainAccount = try ServerConfig.keychainAccount(uuid: broken.id, config: config)
        broken.apiKeychainService = ServerKeychainStore.service
        broken.server?.baseURL = "http://example.org"
        let other = Account(provider: .codex)
        try paths.write([broken, other], to: "accounts.json")
        let cached = AccountUsage(accountId: other.id, windows: [], source: "fixture")
        try paths.write(CacheDocument(accounts: [.init(cached)]), to: "cache.json")
        let runner = RecordingKeyRunner()
        let store = UsageStore(paths: paths, serverKeys: ServerKeychainStore(runner: runner))
        #expect(store.storageError == nil)
        #expect(store.states[broken.id]?.category == "error")
        #expect(store.states[other.id]?.usage?.source == "fixture")
        await store.remove(broken.id)
        #expect(store.accounts == [other])
        #expect(await runner.calls.first?.last == broken.apiKeychainAccount)
        broken.id = UUID()
        try await ServerKeychainStore(runner: runner).delete(for: broken)
        #expect(await runner.calls.count == 1)
    }

    @Test func absentSourceIsOptionalOnlyWithSuccessfulDiscovery() async throws {
        let provider = ServerProvider(http: StubServer(404))
        var config = ServerConfig(baseURL: "https://example.org")
        let automatic = try await provider.test(config: config, key: nil)
        #expect(automatic.snapshots.last?.state == .notExposed)
        config.mode = .prometheus
        let single = try await provider.test(config: config, key: nil)
        #expect(single.snapshots.first?.errorCode == ErrorKind.serverPath.rawValue)
        struct Offline: ServerFetching {
            func fetch(_ request: URLRequest) -> ServerHTTPResponse {
                .init(data: Data(#"{"version":1,"models":[],"status":"offline"}"#.utf8), status: 200)
            }
        }
        config.mode = .customJSON
        let offline = try await ServerProvider(http: Offline()).test(config: config, key: nil)
        #expect(offline.snapshots.first?.errorCode == ErrorKind.serverOffline.rawValue)
    }

    @Test func oldBaselineAloneIsNotANewReading() {
        var derived = TokenDerived()
        derived.collect(account: UUID(), start: serverDate, end: serverDate.addingTimeInterval(3600), width: 300) {
            $0(.init(t: serverDate.addingTimeInterval(-3600), counters: counters(10)))
        }
        #expect(derived.waitingAccounts.isEmpty && derived.totals.isEmpty)
    }
}
