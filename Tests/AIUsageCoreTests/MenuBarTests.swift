import Foundation
import Testing
@testable import AIUsageCore

@Suite struct MenuBarTests {
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let all = Set(ClaudeMenuBarWindow.allCases)
    let def = ClaudeMenuBarWindow.defaultSelection

    private func usage(_ windows: [UsageWindow]) -> AccountUsage {
        AccountUsage(accountId: UUID(), windows: windows, fetchedAt: now, source: "test")
    }

    @Test func claudeDefaultSelectionShowsChosenWindows() {
        let week = UsageWindow(id: "claude:weekly_all::", label: "Semaine", percent: 69, resetsAt: now.addingTimeInterval(3600))
        let fable = UsageWindow(id: "claude:weekly_scoped:fable:", label: "Semaine · Fable", percent: 93, resetsAt: now.addingTimeInterval(3600))
        let values = usage([week, fable]).menuBarValues(provider: .claude, claudeWindows: def, at: now)
        #expect(values.map(\.text) == ["31%", "7%"])
        #expect(values.map(\.label) == [week.displayLabel(), fable.displayLabel()])
        #expect(values.map(\.tone) == [.normal, .warning])
        #expect(values.allSatisfy { !$0.unconfirmed })
        #expect(values.allSatisfy { !$0.blocked })
    }

    @Test func claudeKeepsPanelOrderAndFilters() {
        let session = UsageWindow(id: "claude:session::", label: "Session 5 h", percent: 11, resetsAt: now.addingTimeInterval(3600))
        let week = UsageWindow(id: "claude:weekly_all::", label: "Semaine", percent: 54, resetsAt: now.addingTimeInterval(3600))
        let fable = UsageWindow(id: "claude:weekly_scoped:fable:", label: "Semaine · Fable", percent: 87, resetsAt: now.addingTimeInterval(3600))
        let account = usage([session, week, fable])
        #expect(account.menuBarValues(provider: .claude, claudeWindows: all, at: now).map(\.text) == ["89%", "46%", "13%"])
        #expect(account.menuBarValues(provider: .claude, claudeWindows: def, at: now).map(\.text) == ["46%", "13%"])
        #expect(account.menuBarValues(provider: .claude, claudeWindows: [.session], at: now).map(\.text) == ["89%"])
    }

    @Test func claudeFallsBackToTheLowestValue() {
        let week = UsageWindow(id: "claude:weekly_all::", label: "Semaine", percent: 69, resetsAt: now.addingTimeInterval(3600))
        let fable = UsageWindow(id: "claude:weekly_scoped:fable:", label: "Semaine · Fable", percent: 93, resetsAt: now.addingTimeInterval(3600))
        let account = usage([week, fable])
        for selection in [Set<ClaudeMenuBarWindow>([.session]), []] as [Set<ClaudeMenuBarWindow>] {
            let values = account.menuBarValues(provider: .claude, claudeWindows: selection, at: now)
            #expect(values.count == 1)
            #expect(values[0].text == "7%")
            #expect(values[0].label == nil)
        }
    }

    @Test func claudeIgnoresUnknownWindowKinds() {
        let legacy = UsageWindow(id: "claude:legacy:new_quota", label: "Provider allowance", percent: 50)
        let week = UsageWindow(id: "claude:weekly_all::", label: "Semaine", percent: 40, resetsAt: now.addingTimeInterval(3600))
        #expect(usage([legacy, week]).menuBarValues(provider: .claude, claudeWindows: all, at: now).map(\.text) == ["60%"])
        let values = usage([legacy]).menuBarValues(provider: .claude, claudeWindows: all, at: now)
        #expect(values.map(\.text) == ["50%"])
        #expect(values[0].label == nil)
    }

    @Test func claudeUnconfirmedResetMarksOnlyItsWindow() {
        // A reset time equal to now counts as unconfirmed.
        let week = UsageWindow(id: "claude:weekly_all::", label: "Semaine", percent: 69, resetsAt: now.addingTimeInterval(3600))
        let fable = UsageWindow(id: "claude:weekly_scoped:fable:", label: "Semaine · Fable", percent: 93, resetsAt: now)
        let values = usage([week, fable]).menuBarValues(provider: .claude, claudeWindows: all, at: now)
        #expect(values[0].unconfirmed == false); #expect(values[0].text == "31%")
        #expect(values[1].unconfirmed == true); #expect(values[1].text == "≈7%")
    }

    @Test func claudeBlockedWindowIsCritical() {
        let session = UsageWindow(id: "claude:session::", label: "Session 5 h", percent: 50, resetsAt: now.addingTimeInterval(3600), severity: .blocked)
        let week = UsageWindow(id: "claude:weekly_all::", label: "Semaine", percent: 40, resetsAt: now.addingTimeInterval(3600), severity: .normal)
        let values = usage([session, week]).menuBarValues(provider: .claude, claudeWindows: all, at: now)
        #expect(values[0].blocked == true); #expect(values[0].tone == .critical)
        #expect(values[1].blocked == false); #expect(values[1].tone == .normal)
    }

    @Test func toneThresholdsUseTheUnroundedValue() {
        func value(remaining: Double) -> MenuBarValue {
            let window = UsageWindow(id: "claude:weekly_all::", label: "Semaine", percent: 100 - remaining,
                                     resetsAt: now.addingTimeInterval(3600), severity: .normal)
            return usage([window]).menuBarValues(provider: .claude, claudeWindows: def, at: now)[0]
        }
        #expect(value(remaining: 5).tone == .critical)
        #expect(value(remaining: 6).tone == .warning)
        #expect(value(remaining: 20).tone == .warning)
        #expect(value(remaining: 21).tone == .normal)
        let fivePointFour = value(remaining: 5.4)
        #expect(fivePointFour.text == "5%"); #expect(fivePointFour.tone == .warning)
        let twentyPointFour = value(remaining: 20.4)
        #expect(twentyPointFour.text == "20%"); #expect(twentyPointFour.tone == .normal)
    }

    @Test func extraCreditsFollowTheSettings() {
        let week = UsageWindow(id: "claude:weekly_all::", label: "Semaine", percent: 54, resetsAt: now.addingTimeInterval(3600))
        let extra = UsageWindow(id: "claude:extra_usage::", label: "Crédits supplémentaires", percent: 25, resetsAt: now.addingTimeInterval(3600))
        let account = usage([week, extra])
        #expect(account.menuBarValues(provider: .claude, claudeWindows: all, at: now).map(\.text) == ["46%", "75%"])
        #expect(account.menuBarValues(provider: .claude, claudeWindows: def, at: now).map(\.text) == ["46%"])
        var settings = Settings()
        settings.claudeMenuBarSelection = all
        settings.extraUsage = true
        #expect(settings.claudeMenuBarWindowsShown == all)
        settings.extraUsage = false
        #expect(settings.claudeMenuBarWindowsShown == all.subtracting([.extraUsage]))
        #expect(settings.claudeMenuBarSelection == all)
    }

    @Test func weeklyScopedCoversServicesToo() {
        let week = UsageWindow(id: "claude:weekly_all::", label: "Semaine", percent: 40, resetsAt: now.addingTimeInterval(3600))
        let fable = UsageWindow(id: "claude:weekly_scoped:fable:", label: "Semaine · Fable", percent: 93, resetsAt: now.addingTimeInterval(3600))
        let cowork = UsageWindow(id: "claude:weekly_scoped:cowork:", label: "Semaine · Cowork", percent: 50, resetsAt: now.addingTimeInterval(3600))
        let values = usage([week, fable, cowork]).menuBarValues(provider: .claude, claudeWindows: def, at: now)
        #expect(values.map(\.text) == ["60%", "7%", "50%"])
        #expect(values[2].label == cowork.displayLabel())
    }

    @Test func excludedWindowHasNoEffect() {
        let week = UsageWindow(id: "claude:weekly_all::", label: "Semaine", percent: 40, resetsAt: now.addingTimeInterval(3600))
        let session = UsageWindow(id: "claude:session::", label: "Session 5 h", percent: 100, resetsAt: now.addingTimeInterval(-3600), severity: .blocked)
        let values = usage([week, session]).menuBarValues(provider: .claude, claudeWindows: def, at: now)
        #expect(values.count == 1)
        #expect(values[0].text == "60%")
        #expect(values[0].unconfirmed == false)
        #expect(values[0].blocked == false)
        #expect(values[0].tone == .normal)
    }

    @Test func fallbackAggregatesEveryWindow() {
        // The blocked session is excluded from the display, but the fallback still counts it.
        let week = UsageWindow(id: "claude:weekly_all::", label: "Semaine", percent: 40, resetsAt: now.addingTimeInterval(-3600), severity: .blocked)
        let fable = UsageWindow(id: "claude:weekly_scoped:fable:", label: "Semaine · Fable", percent: 90, resetsAt: now.addingTimeInterval(3600))
        let values = usage([week, fable]).menuBarValues(provider: .claude, claudeWindows: [.session], at: now)
        #expect(values.count == 1)
        #expect(values[0].text == "≈10%")
        #expect(values[0].unconfirmed == true)
        #expect(values[0].blocked == true)
        #expect(values[0].tone == .critical)
    }

    @Test func otherProvidersKeepASingleValue() {
        let session = UsageWindow(id: "codex:codex:primary", label: "Session", percent: 16, resetsAt: now.addingTimeInterval(3600), durationMinutes: 300)
        let week = UsageWindow(id: "codex:codex:secondary", label: "Semaine", percent: 60, resetsAt: now.addingTimeInterval(3600), durationMinutes: 10080)
        let account = usage([session, week])
        for selection in [all, def, [], [ClaudeMenuBarWindow.session]] {
            let values = account.menuBarValues(provider: .codex, claudeWindows: selection, at: now)
            #expect(values.count == 1)
            #expect(values[0].text == account.remainingPercentText(at: now))
            #expect(values[0].text == "40%")
            #expect(values[0].label == nil)
            #expect(values[0].tone == .normal)
        }
        // An unconfirmed reset on the window that does not give the minimum still marks the value.
        let unconfirmed = usage([
            UsageWindow(id: "codex:codex:primary", label: "Session", percent: 16, resetsAt: now, durationMinutes: 300),
            week,
        ])
        let marked = unconfirmed.menuBarValues(provider: .codex, claudeWindows: all, at: now)
        #expect(marked[0].unconfirmed == true); #expect(marked[0].text == "≈40%")
        // A blocked window makes the single value critical.
        let blocked = usage([
            UsageWindow(id: "codex:codex:primary", label: "Session", percent: 16, resetsAt: now.addingTimeInterval(3600), durationMinutes: 300, severity: .blocked),
            week,
        ])
        let critical = blocked.menuBarValues(provider: .codex, claudeWindows: all, at: now)
        #expect(critical[0].blocked == true); #expect(critical[0].tone == .critical)
    }

    @Test func emptyWindowsGiveNoValue() {
        #expect(usage([]).menuBarValues(provider: .claude, claudeWindows: all, at: now).isEmpty)
        #expect(usage([]).menuBarValues(provider: .codex, claudeWindows: all, at: now).isEmpty)
    }

    @Test func windowIDPrefixes() {
        #expect(ClaudeMenuBarWindow(windowID: "claude:session::") == .session)
        #expect(ClaudeMenuBarWindow(windowID: "claude:weekly_all::") == .weekly)
        #expect(ClaudeMenuBarWindow(windowID: "claude:weekly_scoped:fable:") == .weeklyScoped)
        #expect(ClaudeMenuBarWindow(windowID: "claude:extra_usage::") == .extraUsage)
        #expect(ClaudeMenuBarWindow(windowID: "claude:legacy:new_quota") == nil)
        #expect(ClaudeMenuBarWindow(windowID: "claude:monthly::") == nil)
        #expect(ClaudeMenuBarWindow(windowID: "codex:codex:primary") == nil)
    }

    @Test func settingsDecodeOldFilesAndStoreStrings() throws {
        // A settings.json without the new key still decodes and gets the default selection.
        let old = Data(#"{"claudeBinary":"","codexBinary":"","extraUsage":false,"interval":300,"language":"fr","notify100":false,"notify80":false,"perAccountMenu":false,"showPercent":true}"#.utf8)
        let decoded = try JSONDecoder().decode(Settings.self, from: old)
        #expect(decoded.menuBarColorsEnabled)
        #expect(decoded.claudeMenuBarWindows == nil)
        #expect(decoded.claudeMenuBarSelection == def)
        var settings = Settings()
        settings.claudeMenuBarWindows = ["session", "future"]
        #expect(settings.claudeMenuBarSelection == [.session])
        settings.claudeMenuBarWindows = []
        #expect(settings.claudeMenuBarSelection.isEmpty)
        settings.claudeMenuBarSelection = [.extraUsage, .session]
        #expect(settings.claudeMenuBarWindows == ["session", "extraUsage"])
        let roundTripped = try JSONDecoder().decode(Settings.self, from: JSONEncoder().encode(settings))
        #expect(roundTripped.claudeMenuBarSelection == settings.claudeMenuBarSelection)
    }
}