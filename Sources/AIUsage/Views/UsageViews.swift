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

/// Shared by the SwiftUI menu bar and the AppKit item for an individual subscription.
struct SubscriptionMenu {
    let quotas: [MenuBarValue]
    let credits: SubscriptionCredits?

    init(usage: AccountUsage?, provider: Provider, settings: AIUsageCore.Settings, now: Date) {
        quotas = usage?.menuBarValues(provider: provider, claudeWindows: settings.claudeMenuBarWindowsShown, at: now) ?? []
        credits = settings.visibleCredits(usage)
    }

    /// A nil tone marks a separator. Both views keep their own native colors.
    var parts: [(text: String, tone: MenuBarTone?)] {
        var result: [(String, MenuBarTone?)] = []
        for quota in quotas {
            if !result.isEmpty { result.append((" - ", nil)) }
            result.append((quota.text, quota.tone))
        }
        if let credits {
            if !result.isEmpty { result.append((" · ", nil)) }
            result.append((credits.formatted(compact: true), .normal))
        }
        return result.isEmpty ? [("—", .normal)] : result
    }

    private var resetNote: String {
        quotas.contains { $0.unconfirmed } ? " — " + L("Réinitialisation non confirmée") : ""
    }
    private var creditSummary: String? {
        credits.map { L("Solde de crédits") + " " + $0.formatted() }
    }
    var summary: String {
        var phrases = quotas.map(spokenMenuBarValue)
        if let creditSummary { phrases.append(creditSummary) }
        return phrases.isEmpty ? "—" : phrases.joined(separator: ", ")
    }
    var individualValue: String {
        if credits == nil, let first = quotas.first, first.label == nil { return first.text + resetNote }
        return summary
    }
    var individualHelp: String {
        if quotas.isEmpty, let creditSummary { return creditSummary }
        return L("Quota restant") + resetNote + (creditSummary.map { " — " + $0 } ?? "")
    }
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
            if account.provider.isServer {
                // No fictitious percentage for a server: the symbol, plus a stale or error marker.
                if let snapshot = usage?.server {
                    if store.states[account.id]?.isOK != true || !snapshot.hasSuccess { result = result + Text(" !").foregroundColor(.red) }
                    else if snapshot.sources.contains(where: { $0.state == .stale || $0.state == .error }) { result = result + Text(" …").foregroundColor(.orange) }
                } else {
                    result = result + Text("—").foregroundColor(.secondary)
                }
                continue
            }
            if let balances = usage?.balances {
                if let first = balances.first {
                    result = result + Text(formatBalance(first))
                        .foregroundColor(usage?.balanceAvailable == false ? .red : .primary)
                } else {
                    result = result + Text("—").foregroundColor(.red)
                }
            } else {
                let menu = SubscriptionMenu(usage: usage, provider: account.provider, settings: store.settings, now: store.now)
                for part in menu.parts {
                    let color: Color = switch part.tone {
                    case .critical: .red
                    case .warning: .orange
                    case .normal: .primary
                    case nil: .secondary
                    }
                    result = result + Text(part.text).foregroundColor(color)
                }
            }
        }
        return result
    }
    private var accessibilityTitle: String {
        let accounts = store.enabledAccounts
        guard !accounts.isEmpty else { return L("Quota restant") }
        if accounts.allSatisfy({ $0.provider.usesAPIKey }) { return L("Solde") }
        if accounts.contains(where: { $0.provider.isServer }) { return L("Comptes") }
        return accounts.contains(where: { $0.provider.usesAPIKey }) ? L("Comptes") : L("Quota restant")
    }
    private var accessibilitySummary: String {
        store.enabledAccounts.map { account in
            let usage = store.states[account.id]?.usage
            if account.provider.usesAPIKey {
                return account.displayName + ": " + balanceSummary(usage)
            }
            if account.provider.isServer {
                return account.displayName + ": " + serverSpokenSummary(usage, stale: store.states[account.id]?.isOK != true)
            }
            let menu = SubscriptionMenu(usage: usage, provider: account.provider, settings: store.settings, now: store.now)
            return account.displayName + ": " + menu.summary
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
                if account.provider.isServer {
                    ServerPanel(store: store, account: account, usage: usage, opacity: state?.isOK == true ? 1 : 0.6)
                } else if let balances = usage.balances {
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
                    let credits = store.settings.visibleCredits(usage)
                    if usage.identity?.plan == "apiKey" { Text(L("Compte API, pas de quota d’abonnement")).font(.caption).foregroundStyle(.secondary) }
                    else if usage.windows.isEmpty && credits == nil { Text(L("Aucune fenêtre de quota disponible")).font(.caption).foregroundStyle(.secondary) }
                    ForEach(Array(usage.windows.enumerated()), id: \.element.id) { index, window in
                        if let group = window.group, index == 0 || usage.windows[index - 1].group != group {
                            Text(group).font(.caption2.weight(.medium)).foregroundStyle(.secondary).padding(.top, 2)
                        }
                        GaugeRow(window: window, now: store.now).opacity(state?.isOK == true ? 1 : 0.6)
                    }
                    if let credits {
                        HStack(spacing: 4) {
                            Text(L("Solde de crédits"))
                            Spacer(minLength: 2)
                            Text(credits.formatted()).monospacedDigit()
                        }.font(.caption).opacity(state?.isOK == true ? 1 : 0.6)
                            .accessibilityElement(children: .combine)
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
                    if !account.provider.requiresBinary {
                        Button(L("Vérifier")) { Task { await store.refresh(.account, only: account.id) } }
                    } else if case .cliMissing(let provider) = state, let installURL = provider.installURL {
                        Link(L("Installer…"), destination: installURL)
                    } else if case .cliMissing = state {
                        // No known installation page for this provider: nothing to offer.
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
/// Start of the local civil day containing `date`. The current calendar and time zone handle
/// DST transitions, so a day that is 23 or 25 hours long still resolves to its own start.
func localDayStart(_ date: Date, calendar: Calendar = .current) -> Date { calendar.startOfDay(for: date) }

/// Tokens observed since a reference time, grouped by model. `model == nil` is the global
/// "Serveur entier" series: it is never combined with model rows, and no row is ever invented.
func serverSpokenSummary(_ usage: AccountUsage?, stale: Bool) -> String {
    guard let snapshot = usage?.server else { return "—" }
    let count = snapshot.models.count
    let models = L("Modèles") + " " + String(count)
    let time = snapshot.updatedAt.formatted(.dateTime.hour().minute().locale(appLocale()))
    var marker = ""
    if stale { marker = " — " + L("Obsolète") }
    else if !snapshot.hasSuccess { marker = " — " + L("Indisponible") }
    else if snapshot.sources.contains(where: { $0.state == .stale || $0.state == .error }) { marker = " — " + L("Obsolète") }
    return models + " — " + time + marker
}

/// The server panel: source states, models, and tokens observed since local midnight,
/// grouped by model with input and output separated. Recomputed at midnight and at wake
/// (through `historyRevision`), never on the `store.now` tick alone.
struct ServerPanel: View {
    var store: UsageStore
    let account: Account
    let usage: AccountUsage
    var opacity = 1.0
    @State private var summary = TokenDerived()
    @State private var loaded = false

    private struct PanelKey: Hashable { var day: Int; var revision: Int }

    var body: some View {
        let dayStart = localDayStart(store.now)
        VStack(alignment: .leading, spacing: 6) {
            if let snapshot = usage.server {
                ForEach(Array(snapshot.sources.enumerated()), id: \.offset) { _, source in
                    HStack(spacing: 4) {
                        Text(serverSourceLabel(source.kind)).font(.caption)
                        Spacer(minLength: 2)
                        sourceStateText(source).font(.caption)
                    }
                }
                if !snapshot.models.isEmpty {
                    let extra = snapshot.sources.map(\.extraModels).max() ?? 0
                    Text(snapshot.models.prefix(12).joined(separator: ", ") + (extra + snapshot.models.count > 12 ? " +\(extra + snapshot.models.count - 12)" : ""))
                        .font(.caption).foregroundStyle(.secondary).lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                        .accessibilityLabel(L("Modèles") + " — " + snapshot.models.joined(separator: ", "))
                }
            }
            Text(L("Tokens") + " · " + L("Depuis minuit")).font(.caption2.weight(.medium)).foregroundStyle(.secondary).padding(.top, 2)
            if !loaded {
                Text(L("Chargement…"))
            } else if !summary.waitingAccounts.isEmpty {
                Text(L("En attente d’un deuxième relevé"))
            } else if summary.series.isEmpty {
                Text(summary.rupture ? L("Réinitialisation") : L("Indisponible"))
            } else {
                let notes = Set(summary.totals.values.flatMap(\.flagNotes)).sorted().joined(separator: " · ")
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach([ServerScope.server, .personal], id: \.self) { scope in
                            let items = summary.series.filter { $0.scope == scope }
                            if !items.isEmpty {
                                Text(scope == .personal ? L("Perso") : L("Portée du serveur"))
                                    .font(.caption2).foregroundStyle(.secondary)
                                ForEach(items, id: \.self) { series in
                                    if let total = summary.totals[series] {
                                        HStack {
                                            Text(series.model ?? L("Serveur entier")).lineLimit(1)
                                            Spacer(minLength: 4)
                                            Text(series.direction == .input ? L("entrée") : L("sortie"))
                                            Text(total.tokens.formatted()).monospacedDigit()
                                        }
                                        .accessibilityElement(children: .combine)
                                        .help(total.flagNotes.joined(separator: " · "))
                                    }
                                }
                            }
                        }
                    }
                }.frame(height: min(165, CGFloat(summary.series.count) * 20 + 28))
                if !notes.isEmpty { Text(notes).font(.caption2).foregroundStyle(.orange).help(notes) }
            }
        }
        .font(.caption)
        .opacity(opacity)
        .task(id: PanelKey(day: Int(dayStart.timeIntervalSince1970), revision: store.historyRevision)) {
            let result = await store.tokens(accounts: [account.id], start: dayStart, end: store.now, width: 90000)
            guard !Task.isCancelled else { return }
            summary = result
            loaded = true
        }
    }

    private func sourceStateText(_ source: ServerSourceSnapshot) -> Text {
        switch source.state {
        case .success:
            let date = source.date.map { " · " + $0.formatted(date: .omitted, time: .shortened) } ?? ""
            if opacity < 1 { return Text(L("Obsolète") + date).foregroundStyle(.orange) }
            if source.kind == .metrics && source.counters == nil { return Text(L("Indisponible") + date).foregroundStyle(.secondary) }
            return Text(L("Connecté") + date).foregroundStyle(.green)
        case .notExposed:
            return Text(L("Indisponible")).foregroundStyle(.secondary)
        case .stale:
            if let date = source.date {
                return Text(L("Obsolète") + " — " + date.formatted(.dateTime.day().month().hour().minute().locale(appLocale()))).foregroundStyle(.orange)
            }
            return Text(L("Obsolète")).foregroundStyle(.orange)
        case .error:
            return Text(source.errorMessage ?? L("Indisponible")).foregroundStyle(.red)
        }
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
                if accounts.contains(where: { $0.provider.requiresBinary }) {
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
                if !store.online, accounts.contains(where: { $0.server?.isLoopbackBase != true }) { Label(L("Hors ligne — dernières valeurs connues"), systemImage: "wifi.slash").font(.caption).foregroundStyle(.secondary) }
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
