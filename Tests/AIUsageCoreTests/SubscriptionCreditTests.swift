import Foundation
import Testing
@testable import AIUsageCore
@testable import AIUsage

private func decodeCreditFixture<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
    try JSONDecoder().decode(type, from: Data(json.utf8))
}

@Suite struct SubscriptionCreditTests {
    let week = UsageWindow(id: "claude:weekly_all::", label: "Semaine", percent: 69)
    let scoped = UsageWindow(id: "claude:weekly_scoped:fable:", label: "Fable", percent: 93)
    let money = Balance(currency: "EUR", amount: Decimal(1250) / 100)

    @Test(arguments: [false, true])
    func bothMenusKeepQuotaOrderAndSeparateCredits(perAccount: Bool) throws {
        var settings = try decodeCreditFixture(Settings.self, #"{"interval":300,"showPercent":true,"notify80":false,"notify100":false,"perAccountMenu":false,"extraUsage":false,"language":"fr","claudeBinary":"","codexBinary":""}"#)
        settings.perAccountMenu = perAccount
        #expect(settings.showSubscriptionCredits == nil)
        #expect(settings.subscriptionCreditsEnabled)
        let usage = AccountUsage(accountId: UUID(), windows: [week, scoped], source: "fixture", subscriptionCredits: .money(money))
        func menu(_ usage: AccountUsage) -> MenuBarEntry {
            MenuBarEntry(account: Account(id: usage.accountId, provider: .claude), state: .ok(usage), settings: settings, now: Date())
        }
        let initial = menu(usage)
        #expect(initial.parts.map(\.text).joined() == "31% - 7% - " + formatBalance(money))
        #expect(initial.parts.map(\.tone) == [.normal, nil, .warning, nil, .normal])
        let announcement = L("Solde de crédits") + " " + formatBalance(money)
        #expect((perAccount ? initial.individualValue : initial.summary).hasSuffix(announcement))
        #expect(initial.individualHelp.hasSuffix(announcement))
        var other = usage
        other.accountId = UUID()
        other.subscriptionCredits = nil
        #expect(menu(other).parts.map(\.text).joined() == "31% - 7%")
        #expect(!menu(other).summary.contains(L("Solde de crédits")))
        var withExtra = usage
        withExtra.windows.append(.init(id: "claude:extra_usage::", label: "Extra", percent: 75))
        settings.claudeMenuBarSelection = [.weekly, .extraUsage]
        #expect(menu(withExtra).parts.map(\.text).joined() == "31% - " + formatBalance(money))
        settings.extraUsage = true
        #expect(menu(withExtra).parts.map(\.text).joined() == "31% - 25% - " + formatBalance(money))
        settings.showPercent = false
        #expect(menu(usage).summary.contains(announcement))
        settings.subscriptionCreditsEnabled = false
        #expect(menu(withExtra).parts.map(\.text).joined() == "31% - 25%")
        #expect(!menu(usage).individualHelp.contains(announcement))
        #expect(!menu(usage).summary.contains(announcement))
        #expect(try JSONDecoder().decode(Settings.self, from: JSONEncoder().encode(settings)).showSubscriptionCredits == false)
    }

    @Test func formatsAndCreditOnlyDisplay() {
        let count = SubscriptionCredits.count(Decimal(125) / 10)
        #expect(count.formatted(compact: true, language: "fr") == "12,5 cr")
        #expect(count.formatted(language: "en") == "12.5")
        #expect(SubscriptionCredits.count(Decimal(12346) / 1000).formatted(language: "fr") == "12,35")
        #expect(SubscriptionCredits.money(money).formatted(language: "fr") == formatBalance(money, language: "fr"))
        #expect(SubscriptionCredits.unlimited.formatted(language: "en") == "Unlimited")
        var usage = AccountUsage(accountId: UUID(), windows: [], source: "fixture", subscriptionCredits: .count(0))
        func menu(_ usage: AccountUsage) -> MenuBarEntry {
            MenuBarEntry(account: Account(id: usage.accountId, provider: .codex), state: .ok(usage), settings: Settings(), now: Date())
        }
        #expect(menu(usage).parts.map(\.text) == ["0 cr"])
        #expect(menu(usage).summary == L("Solde de crédits") + " 0")
        #expect(menu(usage).individualHelp == menu(usage).summary)
        usage.subscriptionCredits = .unlimited
        #expect(menu(usage).parts.map(\.text) == ["∞"])
        #expect(menu(usage).individualValue.contains(L("Illimité")))
        usage.subscriptionCredits = nil
        #expect(menu(usage).parts.map(\.text) == ["—"])
    }

    @Test func cacheAndStatuslinePreserveBalanceWithoutChangingQuotasOrAlerts() throws {
        let now = Date()
        let usage = AccountUsage(accountId: UUID(), windows: [week], fetchedAt: now, source: "fixture")
        let old = try JSONEncoder().encode(CachedAccountUsage(usage))
        #expect(try JSONDecoder().decode(CachedAccountUsage.self, from: old).restored.subscriptionCredits == nil)
        var credited = usage
        credited.subscriptionCredits = .money(money)
        let cache = try JSONEncoder().encode(CachedAccountUsage(credited))
        let restored = try JSONDecoder().decode(CachedAccountUsage.self, from: cache).restored
        #expect(restored.subscriptionCredits == .money(money))
        #expect(restored.balances == nil)
        #expect(HistorySample(restored).windows == HistorySample(usage).windows)
        #expect(HistorySample(restored).balances == ["credits:EUR": 12.5])
        #expect(restored.remainingPercent(at: now) == 31)
        var memory = NotificationMemory()
        #expect(memory.candidates(usage: restored, thresholds: [80, 100], now: now).isEmpty)
        let newer = try StatuslineSnapshot.capture(Data(#"{"rate_limits":{"seven_day":{"used_percentage":90}}}"#.utf8), now: now.addingTimeInterval(60))
        let merged = newer.merging(into: restored)
        #expect(merged.fetchedAt == restored.fetchedAt)
        #expect(merged.windows.first?.percent == 90)
        #expect(merged.subscriptionCredits == .money(money))
        #expect(newer.merging(into: usage).fetchedAt == newer.fetchedAt)
    }

    @Test func codexReadsOnlyTheAccountBalance() throws {
        func credits(_ primary: String, _ fallback: String = "null") throws -> SubscriptionCredits? {
            let json = """
            {"rateLimits":{"credits":\(primary),"primary":{"usedPercent":12}},
             "rateLimitsByLimitId":{"codex":{"credits":\(fallback),"primary":{"usedPercent":12}},
             "model":{"credits":{"hasCredits":true,"balance":"1000"}}}}
            """
            let response = try decodeCreditFixture(CodexRateLimits.self, json)
            #expect(CodexRateLimitsMapper.map(response).map(\.percent) == [12])
            return response.subscriptionCredits
        }
        let valid = #"{"hasCredits":true,"unlimited":false,"balance":"12.50"}"#
        #expect(try credits(valid, valid) == .count(Decimal(125) / 10))
        #expect(try credits("null", valid) == .count(Decimal(125) / 10))
        #expect(try credits(#"{"unlimited":true,"hasCredits":false}"#, valid) == .unlimited)
        #expect(try credits(#"{"hasCredits":false,"balance":"23"}"#, valid) == nil)
        #expect(try credits(#"{"hasCredits":true,"balance":"0"}"#) == .count(0))
        for invalid in ["null", "true", #""bad""#, "[]", "{}", #"{"hasCredits":true,"balance":15}"#,
                        #"{"hasCredits":"true","balance":"12"}"#, #"{"hasCredits":true,"balance":null}"#] {
            #expect(try credits(invalid) == nil)
        }
        for raw in ["1e3", "1.2.3", "12,30", "2 cr", " 15", "NaN", "1\\n", "９", ""] {
            #expect(try credits(#"{"hasCredits":true,"balance":"\#(raw)"}"#) == nil)
        }
    }

    @Test func grokReadsCentsSeparatelyFromTheAllowance() throws {
        let quota = try decodeCreditFixture(GrokQuotaResponse.self, #"{"config":{"creditUsagePercent":87,"monthlyLimit":{"val":100},"used":{"val":1},"prepaidBalance":{"val":1250}}}"#)
        #expect(try quota.windows().first?.percent == 87)
        #expect(quota.subscriptionCredits == .money(.init(currency: "USD", amount: Decimal(125) / 10)))
        for zero in ["{}", #"{"val":0}"#] {
            let only = try decodeCreditFixture(GrokQuotaResponse.self, #"{"config":{"prepaidBalance":\#(zero)}}"#)
            #expect(try only.windows().isEmpty)
            #expect(only.subscriptionCredits == .money(.init(currency: "USD", amount: 0)))
        }
        for invalid in ["null", "42", "[]", #"{"val":null}"#, #"{"val":true}"#, #"{"val":2.5}"#, #"{"other":1}"#] {
            let result = try decodeCreditFixture(GrokQuotaResponse.self, #"{"config":{"creditUsagePercent":10,"prepaidBalance":\#(invalid)}}"#)
            #expect(result.subscriptionCredits == nil)
            #expect(try result.windows().first?.percent == 10)
        }
    }
}
