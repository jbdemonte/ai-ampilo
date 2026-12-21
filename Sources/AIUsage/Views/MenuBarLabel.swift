import SwiftUI
import AIUsageCore

/// Both the status button and its context menu come from the same unfiltered reading.
/// A hidden field remains a choice even though it contributes no text or separator.
struct MenuBarEntry {
    struct Choice {
        let field: MenuBarField
        let title: String
        let visible: Bool
        let enabled: Bool
    }

    let account: Account
    private let colorsEnabled: Bool
    private(set) var choices: [Choice] = []
    /// A nil tone marks secondary text such as a separator.
    private(set) var parts: [(text: String, tone: MenuBarTone?)] = []
    private(set) var summary = ""
    private(set) var individualHelp = ""
    private(set) var individualValue = ""

    init(account: Account, state: AccountState?, settings: AIUsageCore.Settings, now: Date) {
        self.account = account
        colorsEnabled = settings.menuBarColorsEnabled
        let usage = state?.usage
        func choice(_ field: MenuBarField, _ title: String, enabled: Bool = true) -> Choice {
            Choice(field: field, title: title, visible: settings.showsInMenuBar(field, for: account.id), enabled: enabled)
        }

        if account.provider.isServer {
            let stale = state?.isOK != true
            if let snapshot = usage?.server {
                if stale || !snapshot.hasSuccess { appendValue("!", tone: .critical) }
                else if snapshot.sources.contains(where: { $0.state == .stale || $0.state == .error }) {
                    appendValue("…", tone: .warning)
                }
            } else { parts = [("—", nil)] }
            summary = serverSpokenSummary(usage, stale: stale)
            individualHelp = summary
            individualValue = summary
            return
        }

        if account.provider.hasBalance {
            let balance = choice(.balance, L("Solde"))
            choices = [balance]
            let insufficient = usage?.balanceAvailable == false
            if balance.visible {
                let amount = usage?.balances?.first.map { formatBalance($0) } ?? "—"
                appendValue(amount, tone: insufficient || usage?.balances?.isEmpty == true ? .critical : .normal)
                summary = L("Solde") + " " + amount
            }
            if insufficient { summary = L("Solde insuffisant pour appeler l’API") }
            individualHelp = summary
            individualValue = summary
            return
        }

        // Resolve the Claude window selection and any fallback before applying local choices.
        let values = usage?.menuBarValues(provider: account.provider, claudeWindows: settings.claudeMenuBarWindowsShown, at: now) ?? []
        let credits = settings.visibleCredits(usage)
        var quotas: [MenuBarValue] = []
        for value in values {
            let item = choice(value.windowID.map(MenuBarField.window) ?? .minimum, value.label ?? L("Quota restant"))
            choices.append(item)
            guard item.visible else { continue }
            appendValue(value.text, tone: value.tone)
            quotas.append(value)
        }
        // Distinguish an unavailable reading from a deliberate icon-only display.
        if values.isEmpty, credits == nil {
            let quota = choice(.minimum, L("Quota restant"))
            choices.append(quota)
            if quota.visible { parts.append(("—", .normal)) }
        }

        var creditSummary: String?
        if [.claude, .codex, .grok].contains(account.provider) {
            let item = choice(.credits, L("Solde de crédits"), enabled: settings.subscriptionCreditsEnabled)
            choices.append(item)
            if item.visible, let credits {
                appendValue(credits.formatted(compact: true), tone: .normal)
                creditSummary = item.title + " " + credits.formatted()
            }
        }

        guard !parts.isEmpty else { return }
        var phrases = quotas.map { value in
            (value.label.map { $0 + " " } ?? "") + String(format: L("%d pour cent restants"), Int(value.remaining.rounded()))
                + (value.unconfirmed ? " — " + L("Réinitialisation non confirmée") : "")
        }
        if let creditSummary { phrases.append(creditSummary) }
        summary = phrases.isEmpty ? "—" : phrases.joined(separator: ", ")
        let note = quotas.contains { $0.unconfirmed } ? " — " + L("Réinitialisation non confirmée") : ""
        individualHelp = quotas.isEmpty && creditSummary != nil ? summary
            : L("Quota restant") + note + (creditSummary.map { " — " + $0 } ?? "")
        if creditSummary == nil, let first = quotas.first, first.label == nil {
            individualValue = first.text + note
        } else {
            individualValue = summary
        }
    }

    private mutating func appendValue(_ text: String, tone: MenuBarTone) {
        if !parts.isEmpty { parts.append((" - ", nil)) }
        parts.append((text, colorsEnabled ? tone : .normal))
    }

    @MainActor init(account: Account, store: UsageStore) {
        self.init(account: account, state: store.states[account.id], settings: store.settings, now: store.now)
    }
}

/// A snapshot keeps the status item's measured width in sync with its content.
struct MenuBarLabel: View {
    let entries: [MenuBarEntry]
    let placeholder: String?

    init(store: UsageStore) {
        entries = store.enabledAccounts.map { MenuBarEntry(account: $0, store: store) }
        placeholder = !store.settings.showPercent || entries.isEmpty
            ? (store.allFailed ? "exclamationmark.triangle" : "gauge.with.dots.needle.33percent") : nil
    }

    var body: some View {
        HStack(spacing: 4) {
            if let placeholder {
                Image(systemName: placeholder).symbolRenderingMode(.monochrome)
            } else {
                percentages.monospacedDigit()
            }
        }.fixedSize()
    }

    private var percentages: Text {
        var result = Text("")
        for (index, entry) in entries.enumerated() {
            if index > 0 { result = result + Text("  |  ").foregroundColor(.secondary) }
            result = result + Text(Image(systemName: entry.account.provider.symbol))
            if !entry.parts.isEmpty { result = result + Text(" ") }
            for part in entry.parts {
                let color: Color = switch part.tone {
                case .critical: .red
                case .warning: .orange
                case .normal: .primary
                case nil: .secondary
                }
                result = result + Text(part.text).foregroundColor(color)
            }
        }
        return result
    }

    var accessibilityTitle: String {
        if entries.contains(where: { $0.choices.contains { !$0.visible } }) { return L("Comptes") }
        if !entries.isEmpty, entries.allSatisfy({ $0.account.provider.hasBalance }) { return L("Solde") }
        if entries.contains(where: { $0.account.provider.isServer || $0.account.provider.hasBalance }) { return L("Comptes") }
        return L("Quota restant")
    }

    var accessibilitySummary: String {
        entries.map { entry in
            entry.account.displayName + (entry.summary.isEmpty ? "" : ": " + entry.summary)
        }.joined(separator: "; ")
    }
}
