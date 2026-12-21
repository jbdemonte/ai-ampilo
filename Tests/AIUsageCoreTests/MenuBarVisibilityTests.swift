import Foundation
import Testing
@testable import AIUsage
@testable import AIUsageCore

@Suite struct MenuBarVisibilityTests {
    let codex = Account(provider: .codex)
    let claude = Account(provider: .claude)
    let week = UsageWindow(id: "claude:weekly_all::", label: "Semaine", percent: 69)
    let fable = UsageWindow(id: "claude:weekly_scoped:fable:", label: "Semaine · Fable", percent: 93, resetsAt: .distantPast)
    let codexWindow = UsageWindow(id: "codex:codex:primary", label: "Session", percent: 1)
    let money = Balance(currency: "EUR", amount: 12.5)

    private func entry(_ account: Account, _ settings: Settings, _ windows: [UsageWindow],
                       _ credits: SubscriptionCredits? = nil) -> MenuBarEntry {
        let reading = AccountUsage(accountId: account.id, windows: windows, source: "fixture", subscriptionCredits: credits)
        return MenuBarEntry(account: account, state: .ok(reading), settings: settings, now: Date())
    }

    @Test(arguments: [false, true])
    func colorsChangeOnlyTheMenuBarTones(perAccount: Bool) {
        var settings = Settings()
        settings.perAccountMenu = perAccount
        let critical = UsageWindow(id: week.id, label: week.label, percent: 99)
        func reading() -> MenuBarEntry { entry(claude, settings, [critical, fable], .money(money)) }
        let original = reading()
        #expect(original.parts.map(\.tone) == [.critical, nil, .warning, nil, .normal])
        settings.menuBarColorsEnabled = false
        let withoutColors = reading()
        #expect(withoutColors.parts.map(\.tone) == [.normal, nil, .normal, nil, .normal])
        #expect(withoutColors.parts.map(\.text) == original.parts.map(\.text))
        #expect(withoutColors.individualHelp == original.individualHelp)
        #expect(withoutColors.summary == original.summary)
        settings.menuBarColorsEnabled = true
        #expect(reading().parts.map(\.tone) == original.parts.map(\.tone))
    }

    @Test func monochromeKeepsServerMarkersAndInsufficientBalanceWarnings() {
        var settings = Settings()
        settings.menuBarColorsEnabled = false
        let deepSeek = Account(provider: .deepseek)
        let funds = AccountUsage(accountId: deepSeek.id, windows: [], source: "fixture", balances: [money], balanceAvailable: false)
        let balance = MenuBarEntry(account: deepSeek, state: .ok(funds), settings: settings, now: Date())
        #expect(balance.parts.first?.tone == .normal)
        #expect(balance.summary == L("Solde insuffisant pour appeler l’API"))
        let server = Account(provider: .server)
        let failed = ServerSourceSnapshot(kind: .metrics, state: .error)
        let ok = ServerSourceSnapshot(kind: .models, state: .success)
        for (sources, marker) in [([failed], "!"), ([ok, failed], "…")] {
            let usage = AccountUsage(accountId: server.id, windows: [], source: "fixture", server: .init(sources: sources))
            let result = MenuBarEntry(account: server, state: .ok(usage), settings: settings, now: Date())
            #expect(result.parts.first?.text == marker)
            #expect(result.parts.first?.tone == .normal)
        }
    }

    @MainActor @Test func movingAccountsPreservesDisplayChoicesOnRestart() throws {
        let paths = AppPaths(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: paths.root) }
        let disabled = Account(provider: .gemini, enabled: false)
        try paths.write([claude, codex, disabled], to: "accounts.json")
        let store = UsageStore(paths: paths)
        store.settings.menuBarColorsEnabled = false
        store.settings.setMenuBarVisibility(false, of: .credits, for: codex.id)
        AccountsTab(store: store).moveAccounts(from: IndexSet(integer: 1), to: 0)
        #expect(MenuBarLabel(store: store).entries.map(\.account.id) == [codex.id, claude.id])
        let restarted = UsageStore(paths: paths)
        #expect(restarted.accounts.map(\.id) == [codex.id, claude.id, disabled.id])
        #expect(!restarted.settings.menuBarColorsEnabled)
        #expect(!restarted.settings.showsInMenuBar(.credits, for: codex.id))
        #expect(restarted.settings.showsInMenuBar(.credits, for: claude.id))
        AccountsTab(store: restarted).moveAccounts(from: IndexSet(integer: 0), to: 2)
        #expect(restarted.enabledAccounts.map(\.id) == [claude.id, codex.id])
    }

    @Test func hideAndRestoreOneOfTwoCodexBalances() throws {
        let second = Account(provider: .codex, label: "Work")
        var settings = Settings()
        settings.setMenuBarVisibility(false, of: .credits, for: codex.id)
        let hidden = entry(codex, settings, [codexWindow], .count(250))
        #expect(hidden.choices.map(\.field) == [.minimum, .credits])
        #expect(hidden.choices.map(\.visible) == [true, false])
        #expect(hidden.parts.map(\.text) == ["99%"])
        #expect(hidden.individualValue == "99%")
        #expect(!hidden.summary.contains("250"))
        #expect(!hidden.individualHelp.contains(L("Solde de crédits")))
        #expect(entry(second, settings, [codexWindow], .count(250)).parts.map(\.text).joined() == "99% - 250 cr")
        #expect(entry(claude, settings, [week], .money(money)).parts.last?.text == formatBalance(money))

        settings.perAccountMenu = true
        settings.language = "en"
        settings = try JSONDecoder().decode(Settings.self, from: JSONEncoder().encode(settings))
        let absent = MenuBarEntry(account: codex, state: nil, settings: settings, now: Date())
        #expect(absent.choices.last?.visible == false)
        #expect(absent.parts.map(\.text) == ["—"])
        #expect(entry(codex, settings, [codexWindow], .unlimited).parts.map(\.text) == ["99%"])
        settings.setMenuBarVisibility(true, of: .credits, for: codex.id)
        #expect(entry(codex, settings, [codexWindow], .count(250)).parts.map(\.text).joined() == "99% - 250 cr")
        #expect(!String(decoding: try JSONEncoder().encode(settings), as: UTF8.self).contains(codex.id.uuidString))
    }

    @Test func claudeFiltersAfterSelectionAndKeepsTheFallbackSeparate() {
        var settings = Settings()
        let windows = [week, fable]
        settings.setMenuBarVisibility(false, of: .window(fable.id), for: claude.id)
        let one = entry(claude, settings, windows, .money(money))
        #expect(one.choices.map(\.field) == [.window(week.id), .window(fable.id), .credits])
        #expect(one.choices.map(\.title) == [week.displayLabel(), fable.displayLabel(), L("Solde de crédits")])
        #expect(one.parts.map(\.text) == ["31%", " - ", formatBalance(money)])
        #expect(!one.summary.contains("Fable"))
        #expect(!one.individualHelp.contains(L("Réinitialisation non confirmée")))
        settings.setMenuBarVisibility(false, of: .window(week.id), for: claude.id)
        #expect(entry(claude, settings, windows, .money(money)).parts.map(\.text) == [formatBalance(money)])
        settings.setMenuBarVisibility(false, of: .credits, for: claude.id)
        let empty = entry(claude, settings, windows, .money(money))
        #expect(empty.parts.isEmpty && empty.individualHelp.isEmpty && empty.individualValue.isEmpty && empty.summary.isEmpty)
        settings.claudeMenuBarSelection = [.session]
        let fallback = entry(claude, settings, windows)
        #expect(fallback.parts.map(\.text) == ["≈7%"])
        #expect(fallback.choices.first?.field == .minimum)
        settings.setMenuBarVisibility(false, of: .minimum, for: claude.id)
        #expect(entry(claude, settings, windows).parts.isEmpty)
        settings.claudeMenuBarSelection = [.weeklyScoped]
        settings.setMenuBarVisibility(true, of: .window(fable.id), for: claude.id)
        let restored = entry(claude, settings, windows)
        #expect(restored.parts.map(\.tone) == [.warning])
        #expect(restored.summary.contains("Fable"))
    }

    @Test func globalCreditSwitchPreservesLocalChoiceAndCreditOnlyBalances() {
        let grok = Account(provider: .grok)
        var settings = Settings()
        for credits: SubscriptionCredits in [.money(money), .count(0), .unlimited] {
            let only = entry(grok, settings, [], credits)
            #expect(only.choices.map(\.field) == [.credits])
            #expect(only.parts.map(\.text) == [credits.formatted(compact: true)])
            settings.setMenuBarVisibility(false, of: .credits, for: grok.id)
            #expect(entry(grok, settings, [], credits).parts.isEmpty)
            settings.subscriptionCreditsEnabled = false
            let disabled = entry(grok, settings, [week], credits)
            #expect(disabled.choices.last?.enabled == false)
            #expect(disabled.choices.last?.visible == false)
            #expect(entry(codex, settings, [codexWindow], .unlimited).parts.map(\.text) == ["99%"])
            settings.subscriptionCreditsEnabled = true
            #expect(entry(grok, settings, [], credits).parts.isEmpty)
            settings.setMenuBarVisibility(true, of: .credits, for: grok.id)
        }
    }

    @Test func deepSeekAndServerKeepTheirOwnPresentation() {
        var settings = Settings()
        settings.subscriptionCreditsEnabled = false
        let account = Account(provider: .deepseek)
        let reading = AccountUsage(accountId: account.id, windows: [], source: "fixture", balances: [money], balanceAvailable: false)
        let first = MenuBarEntry(account: account, state: .ok(reading), settings: settings, now: Date())
        #expect(first.choices.map(\.field) == [.balance])
        #expect(first.parts.first?.tone == .critical)
        #expect(first.parts.first?.text == formatBalance(money))
        settings.setMenuBarVisibility(false, of: .balance, for: account.id)
        let hidden = MenuBarEntry(account: account, state: .ok(reading), settings: settings, now: Date())
        #expect(hidden.parts.isEmpty && hidden.choices.first?.visible == false)
        #expect(hidden.summary == L("Solde insuffisant pour appeler l’API"))
        var available = reading
        available.balanceAvailable = true
        let normal = MenuBarEntry(account: account, state: .ok(available), settings: settings, now: Date())
        #expect(normal.summary.isEmpty && normal.individualHelp.isEmpty)
        let server = MenuBarEntry(account: Account(provider: .server), state: nil, settings: settings, now: Date())
        #expect(server.choices.isEmpty)
        #expect(server.parts.map(\.text) == ["—"])
    }

    @Test func unknownKeysDoNotHideExistingFields() throws {
        let data = try JSONEncoder().encode(Settings())
        var object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        object["hiddenMenuBarValues"] = [codex.id.uuidString: ["future"]]
        let settings = try JSONDecoder().decode(Settings.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(entry(codex, settings, [codexWindow], .count(250)).parts.map(\.text).joined() == "99% - 250 cr")
    }

    @MainActor @Test func settingsFollowTheAccountAndAreRemovedOnlyOnSuccessfulDeletion() async throws {
        let paths = AppPaths(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: paths.root) }
        try paths.write([codex, claude], to: "accounts.json")
        let store = UsageStore(paths: paths)
        store.settings.setMenuBarVisibility(false, of: .credits, for: codex.id)
        store.settings.setMenuBarVisibility(false, of: .credits, for: claude.id)
        #expect(store.rename(codex.id, to: "Renamed"))
        store.accounts[0].enabled = false
        store.accounts[0].enabled = true
        store.settings.showPercent = false
        let restarted = UsageStore(paths: paths)
        #expect(MenuBarLabel(store: restarted).placeholder != nil)
        #expect(!restarted.settings.showsInMenuBar(.credits, for: codex.id))
        restarted.settings.showPercent = true
        await restarted.remove(codex.id)
        let saved = try #require(try paths.read(Settings.self, from: "settings.json"))
        #expect(saved.showsInMenuBar(.credits, for: codex.id))
        #expect(!saved.showsInMenuBar(.credits, for: claude.id))

        // A directory in place of the test accounts file forces the atomic write to fail.
        try FileManager.default.moveItem(at: paths.file("accounts.json"), to: paths.file("previous.json"))
        try FileManager.default.createDirectory(at: paths.file("accounts.json"), withIntermediateDirectories: false)
        await restarted.remove(claude.id)
        #expect(restarted.storageError != nil)
        #expect(restarted.accounts.contains { $0.id == claude.id })
        #expect(!restarted.settings.showsInMenuBar(.credits, for: claude.id))
    }
}
