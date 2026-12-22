import Foundation
import Testing
@testable import AIUsageCore

private let firstOrg = "dbe411c5-ecf9-4d05-bc22-445311a47ad1"
private let otherOrg = "dbe411c5-ecf9-4d05-bc22-445311a47ad2"
private let creditUsage = #"{"seven_day":{"utilization":69},"extra_usage":{"is_enabled":true,"utilization":null,"monthly_limit":null}}"#
private let prepaid = #"{"balance":{"money":{"amount_minor":1250,"currency":"EUR","exponent":2}},"amount":9999,"currency":"USD","promo_tranches":[{"remaining_amount_minor_units":200}]}"#

private struct CreditRunner: ProcessRunning {
    var org: String = firstOrg
    func run(_ executable: String, arguments: [String], environment: [String: String], timeout: TimeInterval) async throws -> ProcessResult {
        let id = environment["CLAUDE_CONFIG_DIR"] == "/tmp/other" ? otherOrg : org
        let value = arguments == ["--version"] ? "2.1.270" : #"{"loggedIn":true,"orgId":"\#(id)"}"#
        return ProcessResult(stdout: Data(value.utf8), stderr: Data(), exitCode: 0)
    }
}

private actor CreditHTTP: HTTPClient {
    let usage: String, body: String
    let status: Int, usageStatus: Int
    let delay: Duration
    var paths: [String] = []
    var creditsRequested: Date?
    init(usage: String = creditUsage, body: String = prepaid, status: Int = 200, usageStatus: Int = 200, delay: Duration = .zero) {
        self.usage = usage; self.body = body; self.status = status; self.usageStatus = usageStatus; self.delay = delay
    }
    func get(_ request: URLRequest) async throws -> HTTPResult {
        let path = try #require(request.url?.path)
        paths.append(path)
        #expect(request.url?.scheme == "https")
        #expect(request.url?.host == "api.anthropic.com")
        #expect(request.httpMethod == "GET")
        if path == "/api/oauth/usage" { return HTTPResult(data: Data(usage.utf8), status: usageStatus) }
        #expect(request.timeoutInterval > 0 && request.timeoutInterval <= 5)
        creditsRequested = Date()
        if delay > .zero { try await Task.sleep(for: delay) }
        return HTTPResult(data: Data(body.utf8), status: status, retryAfter: "900")
    }
}

@Suite struct ClaudeCreditTests {
    let account = Account(provider: .claude)
    let expected = SubscriptionCredits.money(.init(currency: "EUR", amount: Decimal(1250) / 100))
    var settings: Settings {
        var settings = Settings()
        settings.claudeBinary = "/usr/bin/true"
        return settings
    }
    private func provider(_ http: CreditHTTP, org: String = firstOrg) -> ClaudeProvider {
        ClaudeProvider(credentials: FakeCredentials(), runner: CreditRunner(org: org), http: http)
    }
    private func read(_ provider: ClaudeProvider, for account: Account? = nil, budget: Duration = .seconds(45)) async throws -> AccountUsage {
        let credits = ClaudeProvider.CreditRequest(gate: RateGate(provider: .claude), deadline: .now + budget, stillEnabled: { true })
        return try await provider.fetch(account: account ?? self.account, binary: "/fixture", includeExtras: false, forceIdentity: true, credits: credits)
    }

    @Test func primaryBalanceWinsEvenWithoutExtraUsage() async throws {
        let money = #"{"amount_minor":1250,"currency":"EUR","exponent":2}"#
        for value in [money, #"{"money":\#(money)}"#] {
            let http = CreditHTTP(usage: #"{"spend":{"enabled":true,"balance":\#(value)},"extra_usage":{"is_enabled":true,"utilization":18},"seven_day":{"utilization":69}}"#)
            let usage = try await read(provider(http))
            #expect(usage.windows.map(\.percent) == [69])
            #expect(usage.subscriptionCredits == expected)
            #expect(await http.paths == ["/api/oauth/usage"])
        }
    }

    @Test func engineReadsPrepaidEvenWithoutASpendingCap() async throws {
        let http = CreditHTTP()
        let engine = UsageEngine(claude: provider(http))
        guard case .success(let usage) = await engine.refresh(account: account, settings: settings, reason: .manual) else {
            Issue.record("Expected a complete reading"); return
        }
        #expect(usage.subscriptionCredits == expected)
        #expect(usage.windows.map(\.percent) == [69])
        #expect(await http.paths == ["/api/oauth/usage", "/api/oauth/organizations/\(firstOrg)/prepaid/credits"])
        let data = try JSONEncoder().encode(CachedAccountUsage(usage))
        let text = String(decoding: data, as: UTF8.self)
        #expect(!text.contains(firstOrg))
        #expect(!text.contains("tranches"))
        #expect(!text.contains("fixture-token"))
    }

    @Test func recognizesCreditSignalsAndKeepsExplicitZero() async throws {
        for field in [#""spend":{"balance":null}"#, #""spend":{"enabled":true}"#, #""extra_usage":{"credits_ever_enabled":true}"#] {
            let http = CreditHTTP(usage: "{\(field)}", body: #"{"amount":0,"currency":"USD"}"#)
            let usage = try await read(provider(http))
            #expect(usage.subscriptionCredits == .money(.init(currency: "USD", amount: 0)))
            #expect(usage.windows.isEmpty)
        }
    }

    @Test func neverEstimatesAPrepaidBalance() async throws {
        for json in [#"{"spend":{"used":{"amount_minor":5},"limit":{"amount_minor":50}}}"#,
                     #"{"extra_usage":{"monthly_limit":5000,"used_credits":10}}"#, #"{"spend":42}"#,
                     #"{"spend":{"balance":{"amount_minor":5,"currency":"EUR","exponent":8}}}"#,
                     #"{"extra_usage":{"is_enabled":false,"utilization":"bad"}}"#] {
            let http = CreditHTTP(usage: json)
            let usage = try await read(provider(http))
            #expect(usage.subscriptionCredits == nil)
            #expect(await http.paths == ["/api/oauth/usage"])
        }
        let http = CreditHTTP()
        let usage = try await read(provider(http, org: "../other"))
        #expect(usage.subscriptionCredits == nil)
        #expect(await http.paths.count == 1)
    }

    @Test func optOutAndChangesDuringRefreshPreventTheExtraCall() async {
        for optOut in [false, true] {
            let http = CreditHTTP()
            let engine = UsageEngine(claude: provider(http))
            var preference = settings
            preference.subscriptionCreditsEnabled = !optOut
            guard case .success(let usage) = await engine.refresh(account: account, settings: preference, reason: .manual,
                                                                  creditsStillEnabled: { optOut }) else {
                Issue.record("Expected quotas"); return
            }
            #expect(usage.subscriptionCredits == nil)
            #expect(usage.windows.count == 1)
            #expect(await http.paths.count == 1)
        }
        let http = CreditHTTP(usageStatus: 500)
        let engine = UsageEngine(claude: provider(http))
        guard case .failure(let failure) = await engine.refresh(account: account, settings: settings, reason: .manual) else {
            Issue.record("Expected a primary request failure"); return
        }
        #expect(failure.kind == .server)
        #expect(await http.paths.count == 1)
    }

    @Test func moneyScalesAndMalformedCreditFields() throws {
        func decoded(_ body: String, extra: String = "null") throws -> Balance? {
            let response = try JSONDecoder().decode(ClaudePrepaidResponse.self, from: Data(body.utf8))
            let usage = try JSONDecoder().decode(ClaudeUsageResponse.self, from: Data(#"{"extra_usage":\#(extra)}"#.utf8))
            return response.creditBalance(extra: usage.extra_usage)
        }
        let yen = #"{"amount":1250,"currency":"JPY"}"#
        #expect(try decoded(yen, extra: #"{"decimal_places":0,"currency":"JPY"}"#) == Balance(currency: "JPY", amount: 1250))
        #expect(try decoded(yen) == nil)
        let eur = #"{"amount":1250,"currency":"EUR"}"#
        #expect(try decoded(eur)?.amount == Decimal(125) / 10)
        #expect(try decoded(eur, extra: #"{"decimal_places":3,"currency":"EUR"}"#)?.amount == Decimal(125) / 100)
        for extra in [#"{"decimal_places":3,"currency":"USD"}"#, #"{"decimal_places":7,"currency":"EUR"}"#,
                      #"{"decimal_places":"2","currency":"EUR"}"#] {
            #expect(try decoded(eur, extra: extra) == nil)
        }
        for body in [#"{"amount":true,"currency":"USD"}"#, #"{"amount":1.5,"currency":"USD"}"#,
                     #"{"balance":{"money":{"amount_minor":1,"currency":"usd","exponent":2}}}"#,
                     #"{"balance":{"money":{"amount_minor":1,"currency":"USD","exponent":-1}}}"#,
                     #"{"balance":{"money":{"amount_minor":1,"currency":"A1A","exponent":2}}}"#] {
            #expect(try decoded(body) == nil)
        }
    }

    @Test func changedLoginCannotRequestThePreviousOrganizationsBalance() async throws {
        let http = CreditHTTP()
        let credentials = FakeCredentials()
        let client = ClaudeProvider(credentials: credentials, runner: CreditRunner(), http: http)
        let credits = ClaudeProvider.CreditRequest(gate: RateGate(provider: .claude), deadline: .now + .seconds(45), stillEnabled: { true })
        _ = try await client.fetch(account: account, binary: "/fixture", includeExtras: false, forceIdentity: false, credits: credits)
        await credentials.change("different-fixture")
        let other = Account(id: account.id, provider: .claude, configDirMode: .custom, configDir: URL(fileURLWithPath: "/tmp/other"))
        _ = try await client.fetch(account: other, binary: "/fixture", includeExtras: false, forceIdentity: false, credits: credits)
        let paths = await http.paths.filter { $0.hasSuffix("/credits") }
        #expect(paths == ["/api/oauth/organizations/\(firstOrg)/prepaid/credits", "/api/oauth/organizations/\(otherOrg)/prepaid/credits"])
    }

    @Test(arguments: [401, 403])
    func denialIsScopedToTheIdentity(status: Int) async throws {
        let http = CreditHTTP(body: "{}", status: status)
        let client = provider(http)
        let other = Account(provider: .claude, configDirMode: .custom, configDir: URL(fileURLWithPath: "/tmp/other"))
        for target in [account, account, other] {
            let usage = try await read(client, for: target)
            #expect(usage.windows.count == 1)
            #expect(usage.subscriptionCredits == nil)
        }
        #expect(await client.hadUnauthorized(account) == false)
        let paths = await http.paths.filter { $0.hasSuffix("/credits") }
        #expect(paths == ["/api/oauth/organizations/\(firstOrg)/prepaid/credits", "/api/oauth/organizations/\(otherOrg)/prepaid/credits"])
    }

    @Test(arguments: [429, 403])
    func hardPauseSurvivesQuotaSuccess(status: Int) async {
        let http = CreditHTTP(body: #"{"error":{"message":"Only authorized for use with Claude Code"}}"#, status: status)
        let engine = UsageEngine(claude: provider(http))
        guard case .success(let usage) = await engine.refresh(account: account, settings: settings, reason: .manual),
              case .skipped(let delay) = await engine.refresh(account: account, settings: settings, reason: .manual) else {
            Issue.record("Expected to keep quotas and pause future reads"); return
        }
        #expect(usage.windows.count == 1)
        #expect(usage.subscriptionCredits == nil)
        #expect(delay > (status == 429 ? 890 : 21590))
        #expect(await http.paths.count == 2)
    }

    @Test func quotasKeepTheirOwnDateDuringTheCreditRequest() async throws {
        let http = CreditHTTP(delay: .milliseconds(300))
        let usage = try await read(provider(http))
        #expect(usage.subscriptionCredits == expected)
        #expect(usage.fetchedAt <= (try #require(await http.creditsRequested)))
    }

    @Test func failingOrSlowComplementKeepsQuotas() async throws {
        for http in [CreditHTTP(body: "invalid"), CreditHTTP(status: 500), CreditHTTP(delay: .seconds(10))] {
            let start = ContinuousClock.now
            let usage = try await read(provider(http), budget: .milliseconds(700))
            #expect(ContinuousClock.now - start < .seconds(2))
            #expect(usage.subscriptionCredits == nil)
            #expect(usage.windows.count == 1)
            #expect(await http.paths.count == 2)
        }
        let http = CreditHTTP()
        let usage = try await read(provider(http), budget: .milliseconds(50))
        #expect(usage.windows.count == 1)
        #expect(await http.paths.count == 1)
    }
}
