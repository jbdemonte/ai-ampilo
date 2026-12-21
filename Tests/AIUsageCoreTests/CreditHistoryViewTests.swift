import Foundation
import Testing
@testable import AIUsage
@testable import AIUsageCore

@Suite struct CreditHistoryViewTests {
    let claude = Account(provider: .claude)
    let codex = Account(provider: .codex)
    let deepSeek = Account(provider: .deepseek)

    @Test func firstCreditAppearsAlongsideExistingChoices() {
        let week = HistorySeries(account: claude.id, key: "claude:weekly_all::")
        let fable = HistorySeries(account: claude.id, key: "claude:weekly_scoped:fable:")
        let credit = HistorySeries(account: claude.id, key: "balance:credits:EUR")
        let all = [week, fable, credit]
        var selection = HistorySelection()
        selection.update([week, fable], showCredits: true)
        #expect(selection.activeSeries == [week, fable])
        selection.toggle(fable)
        selection.update(all, showCredits: true)
        #expect(selection.activeSeries == [week, credit])
        selection.toggle(credit)
        selection.update(all, showCredits: true)
        #expect(selection.activeSeries == [week])
        selection.toggle(credit)
        selection.toggle(week)
        selection.toggle(credit)
        #expect(selection.activeSeries == [credit])
        selection.update(all, showCredits: false)
        #expect(selection.series == [week, fable])
        #expect(selection.activeSeries == [week, fable])
        selection.update(all, showCredits: true)
        #expect(selection.activeSeries == all)
    }

    @Test func groupsSeparateUnitsAndDeepSeekKeepsOneCurrency() {
        let week = HistorySeries(account: claude.id, key: "claude:weekly_all::")
        let scoped = HistorySeries(account: claude.id, key: "claude:weekly_scoped:fable:")
        let eur = HistorySeries(account: claude.id, key: "balance:credits:EUR")
        let usd = HistorySeries(account: claude.id, key: "balance:credits:USD")
        let count = HistorySeries(account: codex.id, key: "balance:credits:count")
        let deepUSD = HistorySeries(account: deepSeek.id, key: "balance:USD")
        let deepCNY = HistorySeries(account: deepSeek.id, key: "balance:CNY")
        let all = [week, scoped, eur, usd, count, deepUSD, deepCNY]
        var selection = HistorySelection()
        selection.update(all, showCredits: true)
        let accounts = [claude, codex, deepSeek]
        let groups = HistoryChartGroup.groups(accounts: accounts, active: selection.activeSeries)
        #expect(groups.map(\.items) == [[week, scoped], [eur], [usd], [count], [deepUSD]])
        #expect(Set(groups.map(\.id)).count == groups.count)
        selection.toggle(deepCNY)
        selection.toggle(week)
        selection.update(all, showCredits: true)
        #expect(selection.activeSeries == [scoped, eur, usd, count, deepCNY])
        #expect(HistoryChartGroup.groups(accounts: accounts, active: selection.activeSeries).first?.id == groups.first?.id)
        selection.update(all, showCredits: false)
        #expect(selection.activeSeries == [scoped, deepCNY])
        #expect(selection.series == [week, scoped, deepUSD, deepCNY])
        selection.update(all, showCredits: true)
        #expect(selection.activeSeries == [scoped, eur, usd, count, deepCNY])
    }

    @Test func hoverUsesRealUnitsAndNeverExtrapolatesBeforeTrackingOrInsideGaps() throws {
        let count = HistorySeries(account: codex.id, key: "balance:credits:count")
        let money = HistorySeries(account: claude.id, key: "balance:credits:USD")
        let balance = try #require(money.balance)
        #expect(balance.unit == "USD")
        #expect(balance.formatted(12.5, language: "fr") == formatBalance(.init(currency: "USD", amount: 12.5), language: "fr"))
        #expect(count.balance?.unit == "cr")
        #expect(count.balance?.formatted(12.5, language: "fr") == "12,5 cr")
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let points = [HistoryPoint(t: start, value: 12.5, segment: 0),
                      HistoryPoint(t: start.addingTimeInterval(3600), value: 8, segment: 1)]
        for mode in [HistoryMode.remaining, .cumulative] {
            #expect(count.hoverPoint(at: start.addingTimeInterval(-1), points: points, mode: mode) == nil)
            #expect(count.hoverPoint(at: start, points: points, mode: mode)?.value == 12.5)
            #expect(count.hoverPoint(at: start.addingTimeInterval(1800), points: points, mode: mode) == nil)
            #expect(count.hoverPoint(at: points[1].t, points: points, mode: mode)?.value == 8)
            #expect(count.hoverPoint(at: points[1].t.addingTimeInterval(2701), points: points, mode: mode) == nil)
        }
    }

    @MainActor @Test(arguments: [true, false])
    func codexHistoryRespectsPreferenceAndNeverSeedsFromCache(enabled: Bool) async throws {
        let paths = AppPaths(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: paths.root) }
        var settings = Settings()
        settings.subscriptionCreditsEnabled = enabled
        settings.setMenuBarVisibility(false, of: .credits, for: codex.id)
        settings.codexBinary = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("scripts/fake-codex.py").path
        try paths.write(settings, to: "settings.json")
        try paths.write([codex], to: "accounts.json")
        let store = UsageStore(paths: paths)
        await store.refresh(.manual)
        #expect(store.states[codex.id]?.usage?.subscriptionCredits == .count(250.75))
        #expect(store.settings.visibleCredits(store.states[codex.id]?.usage) == (enabled ? .count(250.75) : nil))
        #expect(MenuBarEntry(account: codex, store: store).choices.last?.visible == false)
        let samples = await store.history(for: codex.id, since: .distantPast)
        #expect(samples.count == 1)
        #expect(samples.first?.windows.count == 3)
        #expect(samples.first?.balances["credits:count"] == (enabled ? 250.75 : nil))
        store.clearHistory()
        let restarted = UsageStore(paths: paths)
        #expect(restarted.states[codex.id]?.usage?.subscriptionCredits == .count(250.75))
        #expect(await restarted.history(for: codex.id, since: .distantPast).isEmpty)
    }
}
