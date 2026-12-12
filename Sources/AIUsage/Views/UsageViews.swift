import SwiftUI
import AIUsageCore

func quotaColor(_ remaining: Double, blocked: Bool = false) -> Color { blocked || remaining <= 5 ? .red : remaining <= 20 ? .orange : .accentColor }

func balanceSummary(_ usage: AccountUsage?) -> String {
    if usage?.balanceAvailable == false { return L("Solde insuffisant pour appeler l’API") }
    return L("Solde") + " " + (usage?.balances?.first.map { formatBalance($0) } ?? "—")
}

func spokenMenuBarValue(_ v: MenuBarValue) -> String {
    (v.label.map { $0 + " " } ?? "") + String(format: L("%d pour cent restants"), Int(v.remaining.rounded()))
        + (v.unconfirmed ? " — " + L("Réinitialisation non confirmée") : "")
}

struct DeferredRefreshLabel: View {
    let until: Date
    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            if until > context.date {
                Text(L("possible dans") + " " + String(Int(ceil(until.timeIntervalSince(context.date)))) + " s")
                    .foregroundStyle(.secondary)
            }
        }
    }
}

struct MenuBarLabel: View {
    var store: UsageStore
    var body: some View {
        HStack(spacing: 4) {
            if store.settings.showPercent, !store.enabledAccounts.isEmpty {
                percentages.monospacedDigit()
            } else {
                Image(systemName: store.allFailed ? "exclamationmark.triangle" : "gauge.with.dots.needle.33percent").symbolRenderingMode(.monochrome)
            }
        }.fixedSize().help(accessibilitySummary)
            .accessibilityLabel(accessibilityTitle)
            .accessibilityValue(accessibilitySummary)
    }
    // MenuBarExtra extracts a single Text for the native status item.
    private var percentages: Text {
        var result = Text("")
        for (accountIndex, account) in store.enabledAccounts.enumerated() {
            if accountIndex > 0 { result = result + Text("  |  ").foregroundColor(.secondary) }
            result = result + Text(Image(systemName: account.provider.symbol)) + Text(" ")
            let usage = store.states[account.id]?.usage
            if let balances = usage?.balances {
                if let first = balances.first {
                    result = result + Text(formatBalance(first))
                        .foregroundColor(usage?.balanceAvailable == false ? .red : .primary)
                } else {
                    result = result + Text("—").foregroundColor(.red)
                }
            } else {
                let values = usage?.menuBarValues(provider: account.provider, claudeWindows: store.settings.claudeMenuBarWindowsShown, at: store.now) ?? []
                if values.isEmpty { result = result + Text("—") }
                else {
                    for (index, value) in values.enumerated() {
                        if index > 0 { result = result + Text(" - ").foregroundColor(.secondary) }
                        result = result + Text(value.text).foregroundColor(value.tone == .critical ? .red : value.tone == .warning ? .orange : .primary)
                    }
                }
            }
        }
        return result
    }
    private var accessibilityTitle: String {
        let accounts = store.enabledAccounts
        guard !accounts.isEmpty else { return L("Quota restant") }
        if accounts.allSatisfy({ $0.provider.usesAPIKey }) { return L("Solde") }
        return accounts.contains(where: { $0.provider.usesAPIKey }) ? L("Comptes") : L("Quota restant")
    }
    private var accessibilitySummary: String {
        store.enabledAccounts.map { account in
            let usage = store.states[account.id]?.usage
            if account.provider.usesAPIKey {
                return account.displayName + ": " + balanceSummary(usage)
            }
            let values = usage?.menuBarValues(provider: account.provider, claudeWindows: store.settings.claudeMenuBarWindowsShown, at: store.now) ?? []
            return account.displayName + ": " + (values.isEmpty ? "—" : values.map(spokenMenuBarValue).joined(separator: ", "))
        }.joined(separator: "; ")
    }
}
struct GaugeRow: View {
    let window: UsageWindow
    let now: Date
    var body: some View {
        let percent = window.remainingPercent(at: now)
        let reset = window.unconfirmedReset(at: now)
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(window.displayLabel()).font(.caption).lineLimit(2).frame(width: 100, alignment: .leading)
                GeometryReader { geometry in
                    Capsule().fill(.quaternary)
                        .overlay(alignment: .leading) { Capsule().fill(quotaColor(percent, blocked: window.severity == .blocked)).frame(width: geometry.size.width * percent / 100) }
                }.frame(height: 7)
                Text("\(Int(percent.rounded())) %").font(.caption.monospacedDigit()).frame(width: 37, alignment: .trailing)
                if window.isActive && [.warning, .critical, .blocked].contains(window.severity) && !reset {
                    Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 9)).foregroundStyle(.orange)
                }
            }
            if reset { Text(L("Réinitialisation non confirmée")).font(.system(size: 10)).foregroundStyle(.secondary) }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(window.displayLabel() + (reset ? " — " + L("Réinitialisation non confirmée") : ""))
        .accessibilityValue(String(format: L("%d pour cent restants"), Int(percent.rounded())))
        .help(window.resetsAt.map { L("Réinitialisation") + " : " + $0.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened).locale(appLocale())) } ?? L("Réinitialisation inconnue"))
    }
}
struct AccountSection: View {
    var store: UsageStore
    let account: Account
    var showsActions = true
    var body: some View {
        let state = store.states[account.id]
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Image(systemName: account.provider.symbol)
                Text(account.displayName).font(.caption.weight(.semibold)).lineLimit(1)
                Spacer(minLength: 4)
                Text(plan(state?.usage?.identity)).font(.caption).foregroundStyle(.secondary)
                if store.active[account.id] != nil || state?.isRenewing == true { ProgressView().controlSize(.mini) }
            }
            if let email = state?.usage?.identity?.email { Text(email).font(.caption2).foregroundStyle(.secondary).textSelection(.enabled) }
            if let date = store.identityChanged[account.id], store.now.timeIntervalSince(date) < 86400 { Text(L("Identité changée")).font(.caption2).foregroundStyle(.orange) }
            if let usage = state?.usage {
                if let balances = usage.balances {
                    ForEach(Array(balances.enumerated()), id: \.offset) { _, balance in
                        HStack(spacing: 4) {
                            Text(L("Solde")).font(.caption)
                            Spacer(minLength: 2)
                            Text(formatBalance(balance)).font(.caption.monospacedDigit())
                                .foregroundStyle(usage.balanceAvailable == false ? Color.red : Color.primary)
                        }
                    }
                    if usage.balanceAvailable == false {
                        Text(L("Solde insuffisant pour appeler l’API")).font(.caption).foregroundStyle(.red)
                    }
                } else {
                    if usage.identity?.plan == "apiKey" { Text(L("Compte API, pas de quota d’abonnement")).font(.caption).foregroundStyle(.secondary) }
                    else if usage.windows.isEmpty { Text(L("Aucune fenêtre de quota disponible")).font(.caption).foregroundStyle(.secondary) }
                    ForEach(Array(usage.windows.enumerated()), id: \.element.id) { index, window in
                        if let group = window.group, index == 0 || usage.windows[index - 1].group != group {
                            Text(group).font(.caption2.weight(.medium)).foregroundStyle(.secondary).padding(.top, 2)
                        }
                        GaugeRow(window: window, now: store.now).opacity(state?.isOK == true ? 1 : 0.6)
                    }
                }
                HStack(spacing: 4) {
                    if let reset = usage.representative?.resetsAt { Text(resetLabel(reset, now: store.now)) }
                    Spacer(minLength: 2)
                    Text(String(format: L("maj il y a %d min"), locale: appLocale(), max(0, Int(store.now.timeIntervalSince(usage.fetchedAt) / 60))))
                        .foregroundStyle(store.now.timeIntervalSince(usage.fetchedAt) > 3 * max(account.provider.minimumInterval, store.settings.interval) ? Color.red : .secondary)
                }.font(.system(size: 10)).foregroundStyle(.secondary)
            }
            if let message = state?.message { Text(message).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
            if store.connecting.contains(account.id) { Text(L("Terminez la connexion dans le Terminal, puis cliquez sur Vérifier.")).font(.caption).foregroundStyle(.secondary) }
            if showsActions, let state, state.offersReconnect || store.connecting.contains(account.id) {
                HStack {
                    if account.provider.usesAPIKey {
                        Button(L("Vérifier")) { Task { await store.refresh(.account, only: account.id) } }
                    } else if case .cliMissing(let provider) = state {
                        Link(L("Installer…"), destination: provider.installURL)
                    } else {
                        Button(L("Reconnecter…")) { Task { await store.login(account) } }
                        Button(L("Vérifier")) { Task { await store.refresh(.account, only: account.id) } }
                    }
                }.controlSize(.small)
            }
        }
    }
    private func plan(_ identity: AccountIdentity?) -> String {
        if identity?.tier?.contains("20x") == true { return "Max 20x" }
        if identity?.tier?.contains("5x") == true { return "Max 5x" }
        return identity?.plan == "apiKey" ? "API" : identity?.plan?.capitalized ?? ""
    }
}
func resetLabel(_ date: Date, now: Date) -> String {
    let seconds = date.timeIntervalSince(now)
    if seconds <= 0 { return L("Réinitialisation à confirmer") }
    if seconds < 86400 { return L("réinit. dans") + " \(Int(seconds / 3600)) h \(Int(seconds / 60) % 60)" }
    return L("réinit.") + " " + date.formatted(.dateTime.weekday(.abbreviated).hour().minute().locale(appLocale()))
}
struct PopoverView: View {
    @Bindable var store: UsageStore
    @Environment(\.openSettings) private var openSettings
    var only: UUID?
    private var accounts: [Account] { store.enabledAccounts.filter { only == nil || $0.id == only } }
    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 14) {
                if accounts.contains(where: { !$0.provider.usesAPIKey }) {
                    Text(L("Quota restant")).font(.caption).foregroundStyle(.secondary)
                }
                if store.enabledAccounts.isEmpty {
                    Image(systemName: "gauge.with.dots.needle.33percent").font(.largeTitle).foregroundStyle(.secondary)
                    Text(L("Vos quotas, en un coup d’œil")).font(.headline)
                    Text(L("Ajoutez un compte dans les réglages.")).foregroundStyle(.secondary).font(.callout)
                    Button(L("Ajouter un compte"), action: showSettings)
                }
                ForEach(accounts) { account in
                    AccountSection(store: store, account: account)
                    if account.id != accounts.last?.id { Divider() }
                }
                if !store.online { Label(L("Hors ligne — dernières valeurs connues"), systemImage: "wifi.slash").font(.caption).foregroundStyle(.secondary) }
                if let error = store.storageError { Text(error).font(.caption).foregroundStyle(.red) }
            }.padding(16)
            Divider()
            VStack(spacing: 8) {
                HStack {
                    Button { Task { await store.refresh(.manual, only: only) } } label: { Label(L("Actualiser"), systemImage: "arrow.clockwise") }
                        .keyboardShortcut("r").disabled(store.isRefreshing)
                    if let until = accounts.compactMap({ store.manualDeferred[$0.id] }).max() {
                        DeferredRefreshLabel(until: until).font(.caption2)
                    }
                    Spacer()
                    if !store.enabledAccounts.isEmpty {
                        Button { HistoryWindow.show(store: store, account: only) } label: {
                            Label(L("Historique…"), systemImage: "chart.xyaxis.line")
                        }
                    }
                }
                HStack {
                    Button(L("Réglages…"), action: showSettings).keyboardShortcut(",")
                    Spacer()
                    Button(L("Quitter")) { NSApp.terminate(nil) }.keyboardShortcut("q")
                }
            }.buttonStyle(.plain).padding(14)
        }.frame(width: 320).fixedSize(horizontal: false, vertical: true).background(.regularMaterial).focusEffectDisabled()
        .onAppear { if store.lastRefresh.map({ Date().timeIntervalSince($0) > 60 }) ?? true { Task { await store.refresh(.popover, only: only) } } }
    }
    private func showSettings() {
        NSApp.activate(ignoringOtherApps: true)
        openSettings()
        if let window = NSApp.windows.first(where: { $0.identifier == SettingsWindowActivation.identifier }) {
            SettingsWindowActivation.bringToFront(window)
        }
    }

}
