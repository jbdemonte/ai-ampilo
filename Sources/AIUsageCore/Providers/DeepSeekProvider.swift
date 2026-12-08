import Foundation

public struct DeepSeekBalanceResponse: Decodable, Sendable {
    public struct Info: Decodable, Sendable {
        public var currency: String
        public var totalBalance: String
        enum CodingKeys: String, CodingKey { case currency; case totalBalance = "total_balance" }
    }
    public var isAvailable: Bool
    public var balanceInfos: [Info]
    enum CodingKeys: String, CodingKey { case isAvailable = "is_available"; case balanceInfos = "balance_infos" }

    public func balances() throws -> [Balance] {
        // An empty list is only meaningful when the account cannot call the API.
        if balanceInfos.isEmpty && isAvailable { throw ErrorKind.malformed }
        return try balanceInfos.map { info in
            guard info.currency.range(of: #"^[A-Z]{3}\z"#, options: .regularExpression) != nil,
                  info.totalBalance.range(of: #"^-?[0-9]+(\.[0-9]+)?\z"#, options: .regularExpression) != nil,
                  let amount = Decimal(string: info.totalBalance, locale: Locale(identifier: "en_US_POSIX")) else {
                throw ErrorKind.malformed
            }
            return Balance(currency: info.currency, amount: amount)
        }
    }
}

public struct DeepSeekProvider: UsageProvider {
    private let keys: any APIKeyStoring
    private let http: any HTTPClient
    public init(keys: any APIKeyStoring = KeychainAPIKeyStore(), http: any HTTPClient = URLSessionHTTPClient()) {
        self.keys = keys; self.http = http
    }

    public func fetch(account: Account, binary: String, includeExtras: Bool = false, forceIdentity: Bool = false) async throws -> AccountUsage {
        do {
            let key = try await keys.read(account: account)
            guard APIKeyFormat.isValid(key) else { throw ErrorKind.keyMissing }
            var request = URLRequest(url: URL(string: "https://api.deepseek.com/user/balance")!)
            request.timeoutInterval = 20
            request.cachePolicy = .reloadIgnoringLocalCacheData
            request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            let response = try await http.get(request)
            switch response.status {
            case 200: break
            case 401: throw ErrorKind.keyInvalid
            case 403: throw ErrorKind.accessDenied
            case 429: throw ProviderFailure(.rateLimited, retryAfter: ClaudeProvider.retryAfter(response.retryAfter))
            case 500...599: throw ErrorKind.server
            default: throw ErrorKind.malformed
            }
            guard let decoded = try? JSONDecoder().decode(DeepSeekBalanceResponse.self, from: response.data) else {
                throw ErrorKind.malformed
            }
            return .init(accountId: account.id, identity: .init(plan: "apiKey"), windows: [], source: "deepseek-balance",
                         balances: try decoded.balances(), balanceAvailable: decoded.isAvailable)
        } catch {
            if let failure = error as? ProviderFailure { throw failure }
            throw ProviderFailure(error as? ErrorKind ?? .malformed)
        }
    }
}
