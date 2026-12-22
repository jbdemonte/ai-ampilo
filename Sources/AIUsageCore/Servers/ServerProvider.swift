import Foundation

/// One refresh of a server account: the assembled usage plus, on partial success, the longest
/// rate-limit seen on a failed source, for the engine to forward to the gate.
public struct ServerFetchResult: Sendable {
    public var usage: AccountUsage
    public var limitation: ProviderFailure?
    public init(usage: AccountUsage, limitation: ProviderFailure? = nil) {
        self.usage = usage; self.limitation = limitation
    }
}

/// One connection test of a draft configuration: a per-source snapshot in configuration order.
/// Only the rate limit is shared with saved accounts.
public struct ServerTestResult: Sendable {
    public var snapshots: [ServerSourceSnapshot]
    public var fetchedAt: Date
    public init(snapshots: [ServerSourceSnapshot], fetchedAt: Date) {
        self.snapshots = snapshots; self.fetchedAt = fetchedAt
    }
    /// One usable source suffices for the test to count as successful.
    public var ok: Bool { snapshots.contains { $0.state == .success } }
}

/// Reads a user-owned server: read-only, no interception, no prompt content. The transport is
/// dedicated (`ServerHTTPClient`), the key comes from the reserved Keychain service, and no
/// received value ever appears in an error.
public actor ServerProvider: UsageProvider {
    /// The whole refresh budget, below the engine's 45 s backstop.
    public static let budget: TimeInterval = 40

    private let http: any ServerFetching
    private let keys: any APIKeyStoring
    private let pauses: ServerOriginPauses
    private let now: @Sendable () -> Date

    public init(http: any ServerFetching = ServerHTTPClient(), keys: any APIKeyStoring = ServerKeychainStore(),
                pauses: ServerOriginPauses = .shared, now: @escaping @Sendable () -> Date = Date.init) {
        self.http = http; self.keys = keys; self.pauses = pauses; self.now = now
    }

    public func fetch(account: Account, binary: String, includeExtras: Bool, forceIdentity: Bool) async throws -> AccountUsage {
        try await fetchResult(account: account).usage
    }

    public func fetchResult(account: Account) async throws -> ServerFetchResult {
        guard account.provider == .server, let config = account.server else { throw ProviderFailure(.invalidConfig) }
        let key = config.bearer ? try await keys.read(account: account) : nil
        let result = try await request(config, key: key)
        if !result.snapshot.hasSuccess, let failure = result.limitation ?? result.failure {
            throw failure
        }
        let usage = AccountUsage(accountId: account.id, windows: [], fetchedAt: result.snapshot.updatedAt,
                                 source: "server", server: result.snapshot)
        return ServerFetchResult(usage: usage, limitation: result.limitation)
    }

    public func test(config: ServerConfig, key: String?) async throws -> ServerTestResult {
        let snapshot = try await request(config, key: key).snapshot
        return ServerTestResult(snapshots: snapshot.sources, fetchedAt: snapshot.updatedAt)
    }

    private func request(_ config: ServerConfig, key: String?) async throws
        -> (snapshot: ServerSnapshot, limitation: ProviderFailure?, failure: ProviderFailure?) {
        let urls = try config.effectiveURLs()
        guard let origin = config.origin else { throw ErrorKind.invalidConfig }
        let remaining = await pauses.remaining(for: origin)
        guard remaining == 0 else { throw ProviderFailure(.rateLimited, retryAfter: remaining) }
        if config.bearer, !APIKeyFormat.isValid(key ?? "") { throw ErrorKind.keyMissing }
        let selection = config.usesMetrics ? try MetricsSelection.forConfig(config) : nil
        let fetchedAt = now()
        typealias Outcome = (ServerSourceKind, Result<ServerSourceReading, ProviderFailure>)
        let results = await withTaskGroup(of: Outcome.self) { group in
            for (kind, url) in urls {
                group.addTask {
                    do {
                        try Task.checkCancellation()
                        let reading = try await self.readSource(kind: kind, url: url, config: config,
                            key: config.bearer ? key : nil, selection: selection, fetchedAt: fetchedAt)
                        if let counters = reading.counters,
                           HistorySample(t: fetchedAt, counters: counters).line.utf8.count >= 65536 {
                            throw ErrorKind.serverLimit
                        }
                        return (kind, .success(reading))
                    } catch let failure as ProviderFailure {
                        return (kind, .failure(failure))
                    } catch {
                        return (kind, .failure(.init(error as? ErrorKind ?? .network)))
                    }
                }
            }
            var results = [ServerSourceKind: Result<ServerSourceReading, ProviderFailure>]()
            for await (kind, result) in group {
                results[kind] = result
                // At once: the other source may still be slow, and this read may be cancelled meanwhile.
                if case .failure(let error) = result, error.kind == .rateLimited { await pauses.pause(origin, retryAfter: error.retryAfter) }
            }
            return results
        }
        try Task.checkCancellation()
        let partial = config.mode == .automatic && results.values.contains { result in
            if case .success = result { return true }
            return false
        }
        var sources = [ServerSourceSnapshot]()
        var limitation: ProviderFailure?
        var failure: ProviderFailure?
        for (kind, _) in urls {
            switch results[kind] {
            case .success(let reading):
                sources.append(.init(kind: kind, state: reading.offline ? .stale : .success,
                    date: reading.offline ? nil : fetchedAt, errorCode: reading.offline ? ErrorKind.serverOffline.rawValue : nil,
                    models: reading.models,
                    extraModels: reading.extraModels, counters: reading.counters, scope: reading.scope))
            case .failure(let error):
                if error.kind == .rateLimited, limitation == nil || (error.retryAfter ?? 0) > (limitation?.retryAfter ?? 0) {
                    limitation = error
                }
                let absent = partial && error.kind == .serverPath
                if !absent { failure = failure ?? error }
                sources.append(.init(kind: kind, state: absent ? .notExposed : .error,
                                     errorCode: absent ? nil : error.kind.rawValue))
            case nil: throw CancellationError()
            }
        }
        return (.init(sources: sources, updatedAt: fetchedAt), limitation, failure)
    }

    private func readSource(kind: ServerSourceKind, url: URL, config: ServerConfig, key: String?,
                            selection: MetricsSelection?, fetchedAt: Date) async throws -> ServerSourceReading {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        if kind == .metrics {
            // The text exposition 0.0.4; an OpenMetrics answer is refused by the parser.
            request.setValue("text/plain;version=0.0.4", forHTTPHeaderField: "Accept")
        } else {
            request.setValue("application/json", forHTTPHeaderField: "Accept")
        }
        if let key { request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization") }
        let response: ServerHTTPResponse
        do {
            response = try await http.fetch(request)
        } catch let failure as ProviderFailure { throw failure }
        catch let kind as ErrorKind { throw ProviderFailure(kind) }
        catch { throw ProviderFailure(Task.isCancelled ? .cancelled : .network) }

        switch response.status {
        case 200: break
        case 401: throw ProviderFailure(.keyInvalid, retryAfter: nil)
        case 403: throw ProviderFailure(.accessDenied)
        case 404: throw ProviderFailure(.serverPath) // the source does not expose this path
        case 429: throw ProviderFailure(.rateLimited, retryAfter: ClaudeProvider.retryAfter(response.retryAfter))
        case 500...599: throw ProviderFailure(.server)
        default: throw ProviderFailure(.malformed)
        }
        do {
            switch kind {
            case .models: return try ServerModelsParser.parse(response.data, fetchedAt: fetchedAt)
            case .metrics: return try ServerPrometheusParser.parse(response.data, selection: selection ?? MetricsSelection(input: nil, output: nil, modelLabel: nil), fetchedAt: fetchedAt)
            case .json: return try ServerJSONParser.parse(response.data, fetchedAt: fetchedAt)
            }
        } catch let error as ServerParseError {
            throw ProviderFailure(error.kind)
        }
    }
}
