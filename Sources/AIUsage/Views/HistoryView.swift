import SwiftUI
import Charts
import AppKit
import AIUsageCore

enum HistoryMode: String, CaseIterable {
    case remaining, pace, cumulative

    var title: String {
        switch self {
        case .remaining: L("Restant")
        case .pace: L("Rythme")
        case .cumulative: L("Cumul")
        }
    }
}

/// What the history window measures. Tokens only exists for server accounts; the other
/// measures are untouched.
enum HistoryMeasure: String, CaseIterable {
    case quotas, tokens

    var title: String {
        switch self {
        case .quotas: L("Quota") + " / " + L("Solde")
        case .tokens: L("Tokens")
        }
    }
}

/// The two token presentations: per interval (default) or cumulative.
enum TokenMode: String, CaseIterable {
    case interval, cumulative

    var title: String {
        switch self {
        case .interval: L("Intervalle")
        case .cumulative: L("Cumul")
        }
    }
}

enum HistoryScope: Hashable {
    case account(UUID)
    case all
}

enum HistoryLayout: String, CaseIterable {
    case stacked, overlaid

    var title: String {
        switch self {
        case .stacked: L("Empilés")
        case .overlaid: L("Superposés")
        }
    }
}

struct HistorySeries: Hashable, Sendable {
    var account: UUID
    var key: String
}

/// Pre-computed inputs used by the demo screenshots: nothing is loaded or remembered.
struct HistoryPreset {
    var samples: [UUID: [HistorySample]]
    var range: HistoryRange
    var mode: HistoryMode
    var now: Date
    var scope: HistoryScope? = nil
    var layout: HistoryLayout = .stacked
    /// Token presets carry the baselines and loaded samples instead; `baselines` feeds them.
    var measure: HistoryMeasure = .quotas
    var baselines: [UUID: HistorySample] = [:]
    var tokenMode: TokenMode = .interval
}

@MainActor enum HistoryWindow {
    private static var window: NSWindow?
    private static let defaultSize = NSSize(width: 760, height: 540)

    static func show(store: UsageStore, account: UUID?) {
        let window: NSWindow
        let isNew = self.window == nil
        if let existing = self.window {
            window = existing
        } else {
            window = NSWindow(contentRect: NSRect(origin: .zero, size: defaultSize),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentMinSize = NSSize(width: 620, height: 440)
            self.window = window
        }
        window.title = L("Historique")
        // Replacing the content picks up the current language and account.
        let controller = NSHostingController(rootView: HistoryView(store: store, account: account))
        // Otherwise the window shrinks to the smallest size the view accepts.
        controller.sizingOptions = []
        let frame = window.frame
        window.contentViewController = controller
        if isNew {
            window.setContentSize(defaultSize)
            window.center()
        } else {
            window.setFrame(frame, display: true)
        }
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }
}

@MainActor struct HistoryView: View {
    private struct LoadKey: Equatable {
        var measure: HistoryMeasure
        var scope: HistoryScope?
        var accounts: [UUID]
        var range: HistoryRange
        var revision: Int
    }

    private struct ComputeKey: Equatable, Sendable {
        var samplesVersion: Int
        var accounts: [UUID]
        var range: HistoryRange
        var mode: HistoryMode
        var now: Date
    }

    private struct Derived: Sendable {
        var mode = HistoryMode.remaining
        var series: [HistorySeries] = []
        var points: [HistorySeries: [HistoryPoint]] = [:]
        var buckets: [HistorySeries: [HistoryBucket]] = [:]
        var summaries: [HistorySeries: HistorySummary] = [:]

        nonisolated init() {}

        nonisolated init(samples: [UUID: [HistorySample]], accounts: [UUID],
                         range: HistoryRange, mode: HistoryMode, now: Date) {
            self.mode = mode
            var list: [HistorySeries] = []
            for account in accounts {
                guard let accountSamples = samples[account] else { continue }
                let keys = HistoryMath.keys(in: accountSamples, range: range, now: now)
                for key in keys {
                    // A superseded request stops between two series.
                    if Task.isCancelled { break }
                    let item = HistorySeries(account: account, key: key)
                    list.append(item)
                    summaries[item] = HistoryMath.summary(accountSamples, key: key, range: range, now: now)
                    switch mode {
                    case .remaining:
                        points[item] = HistoryMath.remaining(accountSamples, key: key, range: range, now: now)
                    case .pace:
                        buckets[item] = HistoryMath.pace(accountSamples, key: key, range: range, now: now)
                    case .cumulative:
                        points[item] = HistoryMath.cumulative(accountSamples, key: key, range: range, now: now)
                    }
                }
            }
            series = list
        }
    }

    private struct SeriesGroup: Identifiable {
        var account: Account
        var items: [HistorySeries]
        var id: UUID { account.id }
    }

    private var palette: [Color] {
        [.blue, .orange, .green, .purple, .pink, .teal, .indigo, .brown, .red, .mint, .cyan, .yellow]
    }

    let store: UsageStore
    private let preset: HistoryPreset?

    @AppStorage("AIUsageHistoryRange") private var storedRange = HistoryRange.h24.rawValue
    @AppStorage("AIUsageHistoryMode") private var storedMode = HistoryMode.remaining.rawValue
    @AppStorage("AIUsageHistoryLayout") private var storedLayout = HistoryLayout.stacked.rawValue
    @AppStorage("AIUsageHistoryTokenMode") private var storedTokenMode = TokenMode.interval.rawValue

    @State private var scope: HistoryScope?
    @State private var samplesByAccount: [UUID: [HistorySample]] = [:]
    // Compared instead of the samples themselves: the key is rebuilt on every hover.
    @State private var samplesVersion = 0
    // The range the loaded samples belong to: calculate only once it matches the displayed one.
    @State private var loadedRange: HistoryRange?
    @State private var active: Set<HistorySeries> = []
    @State private var derived = Derived()
    @State private var selectedDate: Date?
    @State private var busyCount = 0
    @State private var slowBusy = false
    @State private var measureSelection: HistoryMeasure = .quotas
    // Tokens: the last valid reading before each range start, and the frozen "now" of the load.
    @State private var loadedNow: Date?
    @State private var tokenDerived = TokenDerived()
    @State private var activeTokens: Set<TokenSeries> = []
    @State private var tokenSelectionInitialized = false

    init(store: UsageStore, account: UUID?, preset: HistoryPreset? = nil) {
        self.store = store
        self.preset = preset
        let initialScope: HistoryScope?
        if let preset, let presetScope = preset.scope {
            initialScope = presetScope
        } else if let account {
            initialScope = HistoryScope.account(account)
        } else {
            initialScope = Self.defaultScope(for: store.enabledAccounts.map(\.id))
        }
        _scope = State(initialValue: initialScope)
        _samplesByAccount = State(initialValue: preset?.samples ?? [:])
        _loadedRange = State(initialValue: preset?.range)
        // Tokens by default when the covered scope holds server accounts only.
        let coveredIDs: [UUID]
        if case .account(let id)? = initialScope { coveredIDs = [id] } else { coveredIDs = store.enabledAccounts.map(\.id) }
        let serversOnly = !coveredIDs.isEmpty && coveredIDs.allSatisfy { id in
            store.enabledAccounts.contains(where: { $0.id == id && $0.provider.isServer })
        }
        _measureSelection = State(initialValue: preset?.measure ?? (serversOnly ? .tokens : .quotas))
    }

    private var range: HistoryRange {
        preset?.range ?? HistoryRange(rawValue: storedRange) ?? .h24
    }

    private var mode: HistoryMode {
        preset?.mode ?? HistoryMode(rawValue: storedMode) ?? .remaining
    }

    private var layout: HistoryLayout {
        preset?.layout ?? HistoryLayout(rawValue: storedLayout) ?? .stacked
    }

    private var measure: HistoryMeasure { preset?.measure ?? measureSelection }

    private var tokenMode: TokenMode {
        preset?.tokenMode ?? TokenMode(rawValue: storedTokenMode) ?? .interval
    }

    private var effectiveNow: Date { preset?.now ?? store.now }
    /// Tokens freeze their "now" at load time: the tick of `store.now` never recomputes them.
    private var displayNow: Date { measure == .tokens ? (loadedNow ?? effectiveNow) : effectiveNow }
    private var chartStart: Date { displayNow.addingTimeInterval(-range.duration) }

    private var isAllScope: Bool {
        guard let scope else { return false }
        switch scope {
        case .all: return true
        case .account: return false
        }
    }

    private var selectedAccountID: UUID? {
        guard let scope else { return nil }
        switch scope {
        case .account(let id): return id
        case .all: return nil
        }
    }

    private var account: Account? {
        guard let id = selectedAccountID else { return nil }
        return store.enabledAccounts.first { $0.id == id }
    }

    private var activeSeries: [HistorySeries] {
        derived.series.filter { active.contains($0) }
    }

    private var hasActiveBalance: Bool {
        activeSeries.contains { $0.key.hasPrefix("balance:") }
    }

    private var showsLayoutControl: Bool {
        isAllScope && (mode == .remaining || mode == .cumulative)
    }

    private var rangeBinding: Binding<HistoryRange> {
        if preset != nil { return .constant(range) }
        return Binding(get: { range }, set: { storedRange = $0.rawValue })
    }

    private var modeBinding: Binding<HistoryMode> {
        if preset != nil { return .constant(mode) }
        return Binding(get: { mode }, set: { storedMode = $0.rawValue })
    }

    private var layoutBinding: Binding<HistoryLayout> {
        if preset != nil { return .constant(layout) }
        return Binding(get: { layout }, set: { storedLayout = $0.rawValue })
    }

    private var scopeBinding: Binding<HistoryScope> {
        if preset != nil { return .constant(scope ?? .all) }
        return Binding(get: { scope ?? .all }, set: { scope = $0 })
    }

    private var loadKey: LoadKey {
        LoadKey(measure: measure, scope: scope,
                accounts: store.enabledAccounts.map(\.id),
                range: range,
                revision: preset == nil ? store.historyRevision : 0)
    }

    private var computeAccounts: [UUID] {
        let scoped: [UUID]
        if let id = selectedAccountID { scoped = [id] }
        else if isAllScope { scoped = store.enabledAccounts.map(\.id) }
        else { return [] }
        // Tokens only measure server accounts: the selection is filtered accordingly.
        if measure == .tokens {
            return scoped.filter { id in store.enabledAccounts.contains { $0.id == id && $0.provider.isServer } }
        }
        return scoped.filter { id in store.enabledAccounts.contains { $0.id == id && !$0.provider.isServer } }
    }

    private var computeKey: ComputeKey {
        ComputeKey(samplesVersion: samplesVersion, accounts: computeAccounts,
                   range: range, mode: mode, now: displayNow)
    }

    private var activeTokenSeries: [TokenSeries] {
        tokenDerived.series.filter { activeTokens.contains($0) }
    }

    private var showsMeasureControl: Bool {
        store.enabledAccounts.contains { $0.provider.isServer }
    }

    /// Tokens are only meaningful when the covered scope holds at least one server account.
    private var tokenScopeEmpty: Bool {
        measure == .tokens && computeAccounts.isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            topBar
            HStack {
                if measure == .tokens { tokenModeControl } else { modeControl }
                if showsMeasureControl { measureControl }
                Spacer(minLength: 0)
                if slowBusy && busyCount > 0 { ProgressView().controlSize(.small) }
                if measure != .tokens, showsLayoutControl { layoutControl }
            }
            if measure == .tokens {
                if !tokenDerived.series.isEmpty { ScrollView { tokenChips }.frame(maxHeight: 70) }
                tokenChartArea.frame(maxWidth: .infinity, maxHeight: .infinity)
                if !activeTokenSeries.isEmpty { tokenSummaryCards }
            } else {
                if !derived.series.isEmpty { seriesChips }
                chartArea.frame(maxWidth: .infinity, maxHeight: .infinity)
                if !derived.series.isEmpty { summaryCards }
            }
        }
        .padding(16)
        .frame(minWidth: 620, minHeight: 440)
        .task(id: loadKey) { await load() }
        .task(id: computeKey) { await compute() }
        .task(id: busyCount > 0) { await trackBusy() }
        .onAppear { reconcileScope() }
        .onChange(of: store.enabledAccounts.map(\.id)) { _, _ in
            reconcileScope()
            if !showsMeasureControl { measureSelection = .quotas }
        }
        .onChange(of: scope) { _, next in
            clearDisplayedData()
            if case .account(let id) = next {
                measureSelection = store.enabledAccounts.first { $0.id == id }?.provider.isServer == true ? .tokens : .quotas
            }
        }
        .onChange(of: range) { _, _ in selectedDate = nil }
        .onChange(of: mode) { _, _ in selectedDate = nil }
        .onChange(of: measure) { _, _ in clearDisplayedData() }
    }

    private func load() async {
        guard preset == nil || measure == .tokens else { return }
        busyCount += 1
        defer { busyCount -= 1 }
        guard scope != nil else {
            samplesByAccount = [:]
            loadedNow = nil
            samplesVersion += 1
            loadedRange = nil
            derived = Derived()
            tokenDerived = TokenDerived()
            active = []
            activeTokens = []
            return
        }
        let requestedRange = range
        let accounts = computeAccounts
        if measure == .tokens {
            let now = effectiveNow
            let start = now.addingTimeInterval(-requestedRange.duration)
            let result = await store.tokens(accounts: accounts, start: start, end: now, width: requestedRange.bucket, preset: preset)
            guard !Task.isCancelled else { return }
            updateActiveTokens(with: result)
            tokenDerived = result
            loadedNow = now
            return
        }
        // The extra 35 days give the consumptions at the start of the range their reference sample.
        let since = store.now.addingTimeInterval(-requestedRange.duration - 35 * 86400)
        var loaded: [UUID: [HistorySample]] = [:]
        for id in accounts {
            let samples = await store.history(for: id, since: since)
            guard !Task.isCancelled else { return }
            loaded[id] = samples
        }
        samplesByAccount = loaded
        loadedRange = requestedRange
        samplesVersion += 1
    }

    private func compute() async {
        // Changing the range reloads before calculating: the previous display stays in place
        // meanwhile, and a calculation never runs on samples loaded for another range.
        guard loadedRange == range, measure != .tokens else { return }
        busyCount += 1
        defer { busyCount -= 1 }
        let key = computeKey, snapshot = samplesByAccount
        // Two years of samples take a moment: not on the main thread.
        // Not a detached task: this one is cancelled with the request it serves.
        let result = await Self.derive(snapshot, accounts: key.accounts, range: key.range, mode: key.mode, now: key.now)
        guard !Task.isCancelled else { return }
        updateActiveSeries(with: result.series)
        derived = result
    }

    private func updateActiveTokens(with derived: TokenDerived) {
        let available = Set(derived.series)
        var next = activeTokens.intersection(available)
        if next.isEmpty, !tokenSelectionInitialized || !activeTokens.isEmpty {
            let ranked = derived.series.sorted { (derived.totals[$0]?.tokens ?? 0) > (derived.totals[$1]?.tokens ?? 0) }
            let picks = ranked.reduce(into: [TokenSeries]()) { list, item in
                if list.count < 5 && !list.contains(where: { $0.account == item.account && $0.model == item.model && $0.scope == item.scope }) {
                    list.append(item)
                }
            }
            next = Set(ranked.filter { item in picks.contains { $0.account == item.account && $0.model == item.model && $0.scope == item.scope } })
        }
        if !next.isEmpty { tokenSelectionInitialized = true }
        activeTokens = next
    }

    private func toggleToken(_ series: TokenSeries) {
        if activeTokens.contains(series) { activeTokens.remove(series) } else { activeTokens.insert(series) }
    }

    /// Shows the small spinner once a load or a calculation has lasted more than 300 ms.
    private func trackBusy() async {
        guard busyCount > 0 else { slowBusy = false; return }
        slowBusy = false
        do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
        guard busyCount > 0 else { return }
        slowBusy = true
    }

    private nonisolated static func derive(_ samples: [UUID: [HistorySample]], accounts: [UUID],
                                           range: HistoryRange, mode: HistoryMode, now: Date) async -> Derived {
        Derived(samples: samples, accounts: accounts, range: range, mode: mode, now: now)
    }

    /// All accounts from two enabled accounts, the single account otherwise, nil from none.
    private static func defaultScope(for ids: [UUID]) -> HistoryScope? {
        guard let first = ids.first else { return nil }
        return ids.count > 1 ? .all : .account(first)
    }

    private func reconcileScope() {
        guard preset == nil else { return }
        let ids = store.enabledAccounts.map(\.id)
        guard let scope else {
            self.scope = Self.defaultScope(for: ids)
            return
        }
        switch scope {
        case .all where ids.count > 1:
            return
        case .account(let id) where ids.contains(id):
            return
        default:
            self.scope = Self.defaultScope(for: ids)
        }
    }

    private func clearDisplayedData() {
        guard preset == nil else { return }
        samplesByAccount = [:]
        loadedNow = nil
        samplesVersion += 1
        loadedRange = nil
        derived = Derived()
        tokenDerived = TokenDerived()
        active = []
        activeTokens = []
        tokenSelectionInitialized = false
        selectedDate = nil
    }

    private func updateActiveSeries(with series: [HistorySeries]) {
        guard !series.isEmpty else {
            active = []
            return
        }
        if isAllScope {
            updateAllActiveSeries(with: series)
        } else {
            updateSingleAccountActiveSeries(with: series)
        }
    }

    /// The rules of a one-account window, kept exactly as they were.
    private func updateSingleAccountActiveSeries(with series: [HistorySeries]) {
        let keys = series.map(\.key)
        let present = active.intersection(Set(series))
        if keys.contains(where: { $0.hasPrefix("balance:") }) {
            active = present.count == 1 ? present : Set(series.prefix(1))
        } else if present.isEmpty {
            active = Set(series)
        } else {
            active = present
        }
    }

    private func updateAllActiveSeries(with series: [HistorySeries]) {
        let previousAccounts = Set(derived.series.map(\.account))
        let accounts = Set(series.map(\.account))
        var next = active.intersection(Set(series))
        // An account that had no series in the previous list starts with its opening rule.
        for account in accounts where !previousAccounts.contains(account) {
            next.formUnion(openingSeries(for: account, in: series))
        }
        // Nothing left to show: every account starts again with its opening rule.
        if next.isEmpty {
            for account in accounts {
                next.formUnion(openingSeries(for: account, in: series))
            }
        }
        active = next
    }

    private func openingSeries(for account: UUID, in series: [HistorySeries]) -> Set<HistorySeries> {
        let items = series.filter { $0.account == account }
        guard let first = items.first else { return [] }
        if items.contains(where: { $0.key.hasPrefix("balance:") }) { return [first] }
        return Set(items)
    }

    private func toggle(_ series: HistorySeries) {
        if isAllScope {
            toggleInAllScope(series)
            return
        }
        if series.key.hasPrefix("balance:") {
            active = [series]
            return
        }
        if active.contains(series) {
            if active.count > 1 { active.remove(series) }
        } else {
            active.insert(series)
        }
    }

    private func toggleInAllScope(_ series: HistorySeries) {
        let isActive = active.contains(series)
        if series.key.hasPrefix("balance:") {
            if isActive {
                if active.count > 1 { active.remove(series) }
            } else {
                // A balance replaces every series of its account, windows included.
                var next = Set<HistorySeries>()
                for item in active where item.account != series.account { next.insert(item) }
                next.insert(series)
                active = next
            }
            return
        }
        if isActive {
            if active.count > 1 { active.remove(series) }
        } else {
            // A window deactivates the balance series of its account: never mix units.
            var next = active
            for item in active where item.account == series.account && item.key.hasPrefix("balance:") {
                next.remove(item)
            }
            next.insert(series)
            active = next
        }
    }

    private func color(for series: HistorySeries) -> Color {
        guard let index = derived.series.firstIndex(of: series) else { return .gray }
        return palette[index % palette.count]
    }

    private func shortLabel(for series: HistorySeries) -> String {
        let key = series.key
        if key.hasPrefix("balance:") {
            let currency = String(key.dropFirst("balance:".count))
            let count = derived.series.filter { $0.account == series.account && $0.key.hasPrefix("balance:") }.count
            return count > 1 ? L("Solde") + " · " + currency : L("Solde")
        }
        if let window = store.states[series.account]?.usage?.windows.first(where: { $0.id == key }) {
            let name = window.displayLabel()
            return window.group.map { $0 + " · " + name } ?? name
        }
        // Without live data a Codex window has no duration to name it: show what the key says.
        if key.hasPrefix("codex:") { return key.split(separator: ":").dropFirst().joined(separator: " · ") }
        return UsageWindow(id: key, label: key, percent: 0).displayLabel()
    }

    private func label(for series: HistorySeries) -> String {
        let short = shortLabel(for: series)
        guard isAllScope,
              let account = store.enabledAccounts.first(where: { $0.id == series.account }) else { return short }
        return account.displayName + " · " + short
    }

    private var topBar: some View {
        // A long account name next to eight ranges is wider than a narrow window: wrap instead of overflowing.
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                accountControl
                Spacer(minLength: 8)
                rangeControl
            }
            VStack(alignment: .leading, spacing: 8) {
                accountControl
                rangeControl
            }
        }
    }

    private var rangeControl: some View {
        Picker("", selection: rangeBinding) {
            ForEach(HistoryRange.allCases, id: \.self) { range in
                Text(rangeTitle(range)).tag(range)
            }
        }
        .labelsHidden()
        .pickerStyle(.segmented)
        .fixedSize()
    }

    @ViewBuilder private var accountControl: some View {
        if store.enabledAccounts.count > 1 {
            Picker("", selection: scopeBinding) {
                Label(L("Tous les comptes"), systemImage: "square.stack.3d.up").tag(HistoryScope.all)
                Divider()
                ForEach(store.enabledAccounts) { account in
                    Label(account.displayName, systemImage: account.provider.symbol)
                        .tag(HistoryScope.account(account.id))
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .fixedSize()
        } else if let account {
            Text(account.displayName).font(.headline)
        }
    }

    private var modeControl: some View {
        Picker("", selection: modeBinding) {
            ForEach(HistoryMode.allCases, id: \.self) { mode in
                Text(mode.title).tag(mode)
            }
        }
        .labelsHidden()
        .pickerStyle(.segmented)
        .fixedSize()
    }

    private var layoutControl: some View {
        Picker("", selection: layoutBinding) {
            ForEach(HistoryLayout.allCases, id: \.self) { layout in
                Text(layout.title).tag(layout)
            }
        }
        .labelsHidden()
        .pickerStyle(.segmented)
        .fixedSize()
    }

    private var measureBinding: Binding<HistoryMeasure> {
        if preset != nil { return .constant(measure) }
        return Binding(get: { measure }, set: { measureSelection = $0 })
    }

    private var tokenModeBinding: Binding<TokenMode> {
        if preset != nil { return .constant(tokenMode) }
        return Binding(get: { tokenMode }, set: { storedTokenMode = $0.rawValue })
    }

    /// "Quotas and balances / Tokens": available whenever a server account exists, including
    /// mixed selections; the other measures stay untouched.
    private var measureControl: some View {
        Picker("", selection: measureBinding) {
            ForEach(HistoryMeasure.allCases, id: \.self) { item in
                Text(item.title).tag(item)
            }
        }
        .labelsHidden()
        .pickerStyle(.segmented)
        .fixedSize()
        .accessibilityLabel(L("Historique"))
    }

    private var tokenModeControl: some View {
        Picker("", selection: tokenModeBinding) {
            ForEach(TokenMode.allCases, id: \.self) { item in
                Text(item.title).tag(item)
            }
        }
        .labelsHidden()
        .pickerStyle(.segmented)
        .fixedSize()
    }

    private func rangeTitle(_ range: HistoryRange) -> String {
        switch range {
        case .h1, .h4, .h8, .h12, .h24:
            return String(format: L("%d h"), range.rawValue)
        case .d3, .d7, .d30:
            return String(format: L("%d j"), range.rawValue / 24)
        case .d90:
            return String(format: L("%d j"), 90)
        case .d365:
            return L("1 an")
        }
    }

    private var seriesChips: some View {
        FlowLayout(spacing: 8) {
            ForEach(derived.series, id: \.self) { series in
                seriesChip(series)
            }
        }
    }

    private func seriesChip(_ series: HistorySeries) -> some View {
        let isActive = active.contains(series)
        return Button { toggle(series) } label: {
            HStack(spacing: 5) {
                Circle().fill(color(for: series)).frame(width: 8, height: 8)
                Text(label(for: series)).font(.caption)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Capsule().fill(color(for: series).opacity(isActive ? 0.18 : 0.06)))
            .foregroundStyle(isActive ? Color.primary : Color.secondary)
            .overlay(Capsule().stroke(color(for: series).opacity(isActive ? 0.5 : 0.15), lineWidth: 1))
        }
        .buttonStyle(.plain)
    }

    private var tokenChips: some View {
        FlowLayout(spacing: 8) {
            ForEach(tokenDerived.series, id: \.self) { series in
                tokenSeriesChip(series)
            }
        }
    }

    /// Input and output are told apart by the marker shape and by the shade, with a legend.
    private func tokenSeriesChip(_ series: TokenSeries) -> some View {
        let isActive = activeTokens.contains(series)
        let tint = tokenColor(series)
        return Button { toggleToken(series) } label: {
            HStack(spacing: 5) {
                if series.direction == .input {
                    Circle().fill(tint).frame(width: 8, height: 8)
                } else {
                    Circle().stroke(tint, lineWidth: 1.5).frame(width: 8, height: 8)
                }
                Text(tokenLabel(series)).font(.caption)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Capsule().fill(tint.opacity(isActive ? 0.18 : 0.06)))
            .foregroundStyle(isActive ? Color.primary : Color.secondary)
            .overlay(Capsule().stroke(tint.opacity(isActive ? 0.5 : 0.15), lineWidth: 1))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(tokenLabel(series))
        .accessibilityAddTraits(isActive ? .isSelected : [])
    }

    private func tokenColor(_ series: TokenSeries) -> Color {
        guard let index = tokenDerived.series.firstIndex(of: series) else { return .gray }
        return palette[index % palette.count]
    }

    private func tokenLabel(_ series: TokenSeries) -> String {
        let prefix = isAllScope
            let name = store.enabledAccounts.first(where: { $0.id == series.account })?.displayName
        let accountPart = prefix && name != nil ? name! + " · " : ""
        return accountPart + (series.scope == .personal ? L("Perso") + " · " : "") + (series.model ?? L("Serveur entier")) + " · " + (series.direction == .input ? L("entrée") : L("sortie"))
    }

    @ViewBuilder private var tokenChartArea: some View {
        if tokenScopeEmpty {
            emptyState(icon: "server.rack",
                       title: L("Serveur IA"),
                       message: L("Aucune donnée sur cette période"))
        } else if tokenDerived.series.isEmpty {
            if tokenDerived.rupture {
                emptyState(icon: "arrow.counterclockwise", title: L("Réinitialisation"), message: L("Aucune donnée sur cette période"))
            } else if !tokenDerived.waitingAccounts.isEmpty {
                emptyState(icon: "clock",
                           title: L("En attente d’un deuxième relevé"),
                           message: L("L’historique se remplit à chaque actualisation."))
            } else if !tokenDerived.hasCounters {
                emptyState(icon: "chart.xyaxis.line",
                           title: L("Aucune donnée sur cette période"),
                           message: L("Indisponible"))
            } else {
                emptyState(icon: "chart.xyaxis.line",
                           title: L("Aucune donnée sur cette période"),
                           message: L("L’historique se remplit à chaque actualisation."))
            }
        } else if activeTokenSeries.isEmpty {
            emptyState(icon: "chart.xyaxis.line",
                       title: L("Modèles"),
                       message: L("Sélectionnez un modèle"))
        } else {
            tokenChartBody
        }
    }

    @ViewBuilder private var tokenChartBody: some View {
        VStack(alignment: .leading, spacing: 6) {
            if tokenMode == .interval {
                tokenIntervalChart(activeTokenSeries)
            } else {
                tokenCumulativeChart(activeTokenSeries)
            }
            tokenLegend
        }
    }

    /// Legend: input and output are told apart by the marker style, same as the chips.
    private var tokenLegend: some View {
        HStack(spacing: 14) {
            HStack(spacing: 4) {
                Circle().fill(Color.secondary).frame(width: 7, height: 7)
                Text(L("entrée")).font(.caption2).foregroundStyle(.secondary)
            }
            HStack(spacing: 4) {
                Circle().stroke(Color.secondary, lineWidth: 1.5).frame(width: 7, height: 7)
                Text(L("sortie")).font(.caption2).foregroundStyle(.secondary)
            }
        }
    }

    /// The flags of the displayed series, explained on hover and in accessibility.
    private func emptyState(icon: String, title: String, message: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: icon).font(.largeTitle).foregroundStyle(.secondary)
            Text(title).font(.headline)
            Text(message).font(.callout).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var tokenSummaryCards: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(alignment: .top, spacing: 10) {
                ForEach(activeTokenSeries, id: \.self) { series in
                    tokenSummaryCard(series)
                }
            }
        }
    }

    /// One card per series: totals stay distinct per account, scope, model (or global) and
    /// direction — no total ever combines these groups.
    private func tokenSummaryCard(_ series: TokenSeries) -> some View {
        let total = tokenDerived.totals[series] ?? TokenTotal()
        let scope: ServerScope? = series.scope
        let flags = total.flagNotes
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 5) {
                Circle().fill(tokenFill(series)).frame(width: 8, height: 8)
                Text(tokenLabel(series)).font(.caption).lineLimit(1)
            }
            Text(total.tokens.formatted()).font(.title2.monospacedDigit())
            Text(L("Consommé sur la période")).font(.caption2).foregroundStyle(.secondary)
            if let scope {
                Text(scope == .personal ? L("Perso") : L("Portée du serveur"))
                    .font(.caption2).foregroundStyle(.secondary)
            }
            if !flags.isEmpty {
                Text(flags.joined(separator: " · "))
                    .font(.caption2).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .help(flags.joined(separator: "\n"))
            }
        }
        .padding(10)
        .frame(minWidth: 150, alignment: .leading)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(tokenLabel(series))
        .accessibilityValue(([total.tokens.formatted() + " " + L("Tokens")]
                             + (scope.map { [$0 == .personal ? L("Perso") : L("Portée du serveur")] } ?? [])
                             + flags).joined(separator: ", "))
    }

    private func tokenFill(_ series: TokenSeries) -> Color {
        tokenColor(series).opacity(series.direction == .input ? 1 : 0.45)
    }

    @ViewBuilder private var chartArea: some View {
        if derived.series.isEmpty {
            VStack(spacing: 8) {
                Image(systemName: "chart.xyaxis.line").font(.largeTitle).foregroundStyle(.secondary)
                Text(L("Aucune donnée sur cette période")).font(.headline)
                Text(L("L’historique se remplit à chaque actualisation."))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            // The mode of the computed data, not the one just selected: its points arrive a moment later.
            switch derived.mode {
            case .remaining: remainingArea
            case .pace: paceCharts
            case .cumulative: cumulativeArea
            }
        }
    }

    @ViewBuilder private var remainingArea: some View {
        if isAllScope {
            if layout == .stacked {
                stackedCharts(mode: .remaining)
            } else {
                overlaidRemainingChart
            }
        } else {
            remainingChart(series: activeSeries, gradient: activeSeries.count == 1,
                           accessibility: L("Historique") + ", " + HistoryMode.remaining.title)
        }
    }

    @ViewBuilder private var cumulativeArea: some View {
        if isAllScope {
            if layout == .stacked {
                stackedCharts(mode: .cumulative)
            } else {
                overlaidCumulativeChart
            }
        } else {
            cumulativeChart(series: activeSeries,
                            accessibility: L("Historique") + ", " + HistoryMode.cumulative.title)
        }
    }

    private var summaryCards: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(alignment: .top, spacing: 10) {
                ForEach(activeSeries, id: \.self) { series in
                    summaryCard(series)
                }
            }
        }
    }
}

// MARK: - Charts

extension HistoryView {
    private func plottedPoints(_ series: HistorySeries, scaleTop: Double?) -> [HistoryPoint] {
        let points = derived.points[series] ?? []
        guard let scaleTop, series.key.hasPrefix("balance:") else { return points }
        return HistoryMath.scaled(points, to: scaleTop)
    }

    private func seriesID(_ series: HistorySeries, _ segment: Int) -> String {
        series.account.uuidString + "#" + series.key + "#" + String(segment)
    }

    @ChartContentBuilder private func areaMarks(for series: HistorySeries, scaleTop: Double?) -> some ChartContent {
        ForEach(Array(plottedPoints(series, scaleTop: scaleTop).enumerated()), id: \.offset) { _, point in
            AreaMark(x: .value("Date", point.t),
                     yStart: .value("Base", 0.0),
                     yEnd: .value("Valeur", point.value),
                     series: .value("Série", seriesID(series, point.segment)))
                .interpolationMethod(.monotone)
                .foregroundStyle(LinearGradient(colors: [color(for: series).opacity(0.25),
                                                         color(for: series).opacity(0)],
                                                startPoint: .top, endPoint: .bottom))
        }
    }

    @ChartContentBuilder private func lineMarks(for series: HistorySeries, scaleTop: Double?,
                                               stepped: Bool, showsPoints: Bool) -> some ChartContent {
        ForEach(Array(plottedPoints(series, scaleTop: scaleTop).enumerated()), id: \.offset) { _, point in
            LineMark(x: .value("Date", point.t),
                     y: .value("Valeur", point.value),
                     series: .value("Série", seriesID(series, point.segment)))
                .interpolationMethod(stepped ? .stepEnd : .monotone)
                .foregroundStyle(color(for: series))
        }
        if showsPoints {
            ForEach(Array(singlePointSegments(plottedPoints(series, scaleTop: scaleTop)).enumerated()), id: \.offset) { _, point in
                PointMark(x: .value("Date", point.t), y: .value("Valeur", point.value))
                    .foregroundStyle(color(for: series))
            }
        }
    }

    /// One account: windows on 0–100, a balance on its own automatic scale.
    @ViewBuilder private func remainingChart(series: [HistorySeries], gradient: Bool,
                                             accessibility: String) -> some View {
        let balanceOnly = !series.isEmpty && series.allSatisfy { $0.key.hasPrefix("balance:") }
        if balanceOnly {
            remainingChartBody(series: series, gradient: gradient, balanceOnly: true, accessibility: accessibility)
        } else {
            remainingChartBody(series: series, gradient: gradient, balanceOnly: false, accessibility: accessibility)
                .chartYScale(domain: 0.0...100.0)
        }
    }

    private func remainingChartBody(series: [HistorySeries], gradient: Bool, balanceOnly: Bool,
                                    accessibility: String) -> some View {
        Chart {
            if gradient, let first = series.first {
                areaMarks(for: first, scaleTop: nil)
            }
            ForEach(series, id: \.self) { item in
                lineMarks(for: item, scaleTop: nil, stepped: false, showsPoints: true)
            }
            hoverMarks(series: series, mode: .remaining, fullLabels: false)
        }
        .chartXScale(domain: chartStart...effectiveNow)
        .chartXAxis { xAxis }
        .chartYAxis { yAxis(percent: !balanceOnly) }
        .chartXSelection(value: $selectedDate)
        .accessibilityLabel(accessibility)
    }

    /// All accounts on one percentage axis: balances are rescaled to reach 100 %.
    private var overlaidRemainingChart: some View {
        VStack(alignment: .leading, spacing: 4) {
            Chart {
                if activeSeries.count == 1, let first = activeSeries.first {
                    areaMarks(for: first, scaleTop: 100)
                }
                ForEach(activeSeries, id: \.self) { series in
                    lineMarks(for: series, scaleTop: 100, stepped: false, showsPoints: true)
                }
                hoverMarks(series: activeSeries, mode: .remaining, fullLabels: true)
            }
            .chartXScale(domain: chartStart...effectiveNow)
            .chartXAxis { xAxis }
            .chartYAxis { yAxis(percent: true) }
            .chartYScale(domain: 0.0...100.0)
            .chartXSelection(value: $selectedDate)
            .accessibilityLabel(L("Historique") + ", " + HistoryMode.remaining.title)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            if hasActiveBalance {
                Text(L("Soldes à leur propre échelle"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// One account: automatic scale from 0.
    private func cumulativeChart(series: [HistorySeries], accessibility: String) -> some View {
        let highest = series.flatMap { derived.points[$0] ?? [] }.map(\.value).max() ?? 0
        let maxValue = highest > 0 ? highest : 1
        return Chart {
            ForEach(series, id: \.self) { item in
                lineMarks(for: item, scaleTop: nil, stepped: true, showsPoints: false)
            }
            hoverMarks(series: series, mode: .cumulative, fullLabels: false)
        }
        .chartXScale(domain: chartStart...effectiveNow)
        .chartXAxis { xAxis }
        .chartYScale(domain: 0...(maxValue * 1.1))
        .chartXSelection(value: $selectedDate)
        .accessibilityLabel(accessibility)
    }

    /// All accounts on one axis: balances are rescaled to a ceiling computed from the windows.
    private var overlaidCumulativeChart: some View {
        let ceiling = balanceCeiling
        return VStack(alignment: .leading, spacing: 4) {
            Chart {
                ForEach(activeSeries, id: \.self) { series in
                    lineMarks(for: series, scaleTop: ceiling, stepped: true, showsPoints: false)
                }
                hoverMarks(series: activeSeries, mode: .cumulative, fullLabels: true)
            }
            .chartXScale(domain: chartStart...effectiveNow)
            .chartXAxis { xAxis }
            .chartYScale(domain: 0...(ceiling * 1.1))
            .chartXSelection(value: $selectedDate)
            .accessibilityLabel(L("Historique") + ", " + HistoryMode.cumulative.title)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            if hasActiveBalance {
                Text(L("Soldes à leur propre échelle"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var balanceCeiling: Double {
        let highest = activeSeries
            .filter { !$0.key.hasPrefix("balance:") }
            .compactMap { derived.points[$0]?.last?.value }
            .max() ?? 0
        return highest > 0 ? highest : 100
    }

    /// One chart per account with an active series, sharing the same time domain and hover.
    private func stackedCharts(mode: HistoryMode) -> some View {
        let groups = stackedGroups
        return GeometryReader { geometry in
            let count = max(1, groups.count)
            let labelHeight: CGFloat = 24
            let spacing: CGFloat = 8
            let available = geometry.size.height - CGFloat(count) * labelHeight - CGFloat(max(0, count - 1)) * spacing
            let height = max(120, available / CGFloat(count))
            ScrollView {
                VStack(alignment: .leading, spacing: spacing) {
                    ForEach(groups) { group in
                        VStack(alignment: .leading, spacing: 4) {
                            Label(group.account.displayName, systemImage: group.account.provider.symbol)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            stackedChart(group, mode: mode)
                                .frame(height: height)
                        }
                    }
                }
            }
        }
    }

    private var stackedGroups: [SeriesGroup] {
        store.enabledAccounts.compactMap { account -> SeriesGroup? in
            let items = activeSeries.filter { $0.account == account.id }
            return items.isEmpty ? nil : SeriesGroup(account: account, items: items)
        }
    }

    @ViewBuilder private func stackedChart(_ group: SeriesGroup, mode: HistoryMode) -> some View {
        let accessibility = L("Historique") + ", " + mode.title + ", " + group.account.displayName
        switch mode {
        case .remaining:
            remainingChart(series: group.items, gradient: group.items.count == 1, accessibility: accessibility)
        case .cumulative:
            cumulativeChart(series: group.items, accessibility: accessibility)
        case .pace:
            EmptyView()
        }
    }

    private var paceCharts: some View {
        GeometryReader { geometry in
            let count = max(1, activeSeries.count)
            let labelHeight: CGFloat = 22
            let available = geometry.size.height - CGFloat(count) * labelHeight - CGFloat(max(0, count - 1)) * 8
            let height = max(110, available / CGFloat(count))
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(activeSeries, id: \.self) { series in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(label(for: series)).font(.caption).foregroundStyle(.secondary)
                            paceChart(series).frame(height: height)
                        }
                    }
                }
            }
        }
    }

    private func paceChart(_ series: HistorySeries) -> some View {
        let buckets = derived.buckets[series] ?? []
        let highest = buckets.map(\.value).max() ?? 0
        // Spending a cent per bucket must still fill the plot.
        let maxValue = highest > 0 ? highest : 1
        return Chart {
            ForEach(Array(buckets.enumerated()), id: \.offset) { index, bucket in
                let isLast = index == buckets.count - 1
                let selected = selectedDate.map { $0 >= bucket.start && (isLast ? $0 <= bucket.end : $0 < bucket.end) } ?? false
                let inset = min(20, bucket.end.timeIntervalSince(bucket.start) * 0.04)
                RectangleMark(xStart: .value("Début", bucket.start.addingTimeInterval(inset)),
                              xEnd: .value("Fin", bucket.end.addingTimeInterval(-inset)),
                              yStart: .value("Base", 0.0),
                              yEnd: .value("Valeur", bucket.value))
                    .foregroundStyle(color(for: series).opacity(selected ? 1 : 0.7))
                    .cornerRadius(2)
                    .annotation(position: .top,
                                alignment: annotationAlignment(bucket.start.addingTimeInterval(bucket.end.timeIntervalSince(bucket.start) / 2)),
                                spacing: 4,
                                overflowResolution: .init(x: .fit(to: .chart), y: .fit(to: .chart))) {
                        if selected { paceLabel(bucket, series: series) }
                    }
            }
        }
        .chartXScale(domain: chartStart...effectiveNow)
        .chartXAxis { xAxis }
        .chartYScale(domain: 0...(maxValue * 1.1))
        .chartXSelection(value: $selectedDate)
        .accessibilityLabel(L("Historique") + ", " + HistoryMode.pace.title + ", " + label(for: series))
    }

    @ChartContentBuilder private func hoverMarks(series: [HistorySeries], mode: HistoryMode,
                                                 fullLabels: Bool) -> some ChartContent {
        if let selectedDate {
            RuleMark(x: .value("Sélection", selectedDate))
                .foregroundStyle(.secondary)
                .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))
                .annotation(position: .top,
                            alignment: annotationAlignment(selectedDate),
                            spacing: 4,
                            overflowResolution: .init(x: .fit(to: .chart), y: .fit(to: .chart))) {
                    hoverLabel(at: selectedDate, series: series, mode: mode, fullLabels: fullLabels)
                }
        }
    }

    // MARK: - Token charts

    /// Interval mode: one slot per series inside each data bucket. Buckets without comparison
    /// are absent — no interpolation, no invented bars.
    private func tokenIntervalChart(_ series: [TokenSeries]) -> some View {
        let highest = series.flatMap { tokenDerived.buckets[$0] ?? [] }.map(\.value).max() ?? 0
        // A single token per bucket must still fill the plot.
        let maxValue = highest > 0 ? highest : 1
        let count = max(1, series.count)
        return Chart {
            ForEach(Array(series.enumerated()), id: \.offset) { slot, item in
                ForEach(Array((tokenDerived.buckets[item] ?? []).enumerated()), id: \.offset) { _, bucket in
                    let width = bucket.end.timeIntervalSince(bucket.start)
                    let slotWidth = width / Double(count)
                    let inset = slotWidth * 0.12
                    let barStart = bucket.start.addingTimeInterval(slotWidth * Double(slot) + inset)
                    let barEnd = bucket.start.addingTimeInterval(slotWidth * Double(slot + 1) - inset)
                    let isSelected = selectedDate.map { $0 >= bucket.start && $0 < bucket.end } ?? false
                    if bucket.value == 0 {
                        PointMark(x: .value("Date", barStart.addingTimeInterval(slotWidth * 0.38)),
                                  y: .value("Tokens", 0.0))
                            .symbolSize(16).foregroundStyle(tokenFill(item))
                    }
                    RectangleMark(xStart: .value("Début", barStart),
                                  xEnd: .value("Fin", barEnd),
                                  yStart: .value("Base", 0.0),
                                  yEnd: .value("Tokens", bucket.value))
                        .foregroundStyle(tokenFill(item).opacity(isSelected ? 1 : 0.75))
                        .cornerRadius(2)
                }
            }
            tokenHoverMarks(series: series)
        }
        .chartXScale(domain: chartStart...displayNow)
        .chartXAxis { xAxis }
        .chartYAxis { yAxis(percent: false) }
        .chartYScale(domain: 0...(maxValue * 1.1))
        .chartXSelection(value: $selectedDate)
        .accessibilityLabel(L("Historique") + ", " + L("Tokens") + ", " + L("Intervalle"))
    }

    /// Cumulative mode: the running total per series, only over buckets that carry data.
    private func tokenCumulativeChart(_ series: [TokenSeries]) -> some View {
        let highest = series.flatMap { tokenDerived.points[$0] ?? [] }.map(\.value).max() ?? 0
        let maxValue = highest > 0 ? highest : 1
        return Chart {
            ForEach(series, id: \.self) { item in
                ForEach(Array((tokenDerived.points[item] ?? []).enumerated()), id: \.offset) { _, point in
                    LineMark(x: .value("Date", point.t),
                             y: .value("Tokens", point.value),
                             series: .value("Série", String(tokenDerived.series.firstIndex(of: item) ?? 0) + "-" + String(point.segment)))
                        .interpolationMethod(.stepEnd)
                        .symbol(.circle).symbolSize(9)
                        .foregroundStyle(tokenFill(item))
                }
            }
            tokenHoverMarks(series: series)
        }
        .chartXScale(domain: chartStart...displayNow)
        .chartXAxis { xAxis }
        .chartYAxis { yAxis(percent: false) }
        .chartYScale(domain: 0...(maxValue * 1.1))
        .chartXSelection(value: $selectedDate)
        .accessibilityLabel(L("Historique") + ", " + L("Tokens") + ", " + L("Cumul"))
    }

    @ChartContentBuilder private func tokenHoverMarks(series: [TokenSeries]) -> some ChartContent {
        if let selectedDate {
            RuleMark(x: .value("Sélection", selectedDate))
                .foregroundStyle(.secondary)
                .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))
                .annotation(position: .top,
                            alignment: annotationAlignment(selectedDate),
                            spacing: 4,
                            overflowResolution: .init(x: .fit(to: .chart), y: .fit(to: .chart))) {
                    tokenHoverLabel(at: selectedDate, series: series)
                }
        }
    }

    @ViewBuilder private func tokenHoverLabel(at date: Date, series: [TokenSeries]) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(timeText(date)).font(.caption2).foregroundStyle(.secondary)
            ForEach(series, id: \.self) { item in
                HStack(spacing: 4) {
                    if item.direction == .input {
                        Circle().fill(tokenFill(item)).frame(width: 6, height: 6)
                    } else {
                        Circle().stroke(tokenFill(item), lineWidth: 1.5).frame(width: 6, height: 6)
                    }
                    Text(tokenLabel(item)).font(.caption2)
                    Text(tokenHoverValue(series: item, at: date) ?? "—")
                        .font(.caption2.monospacedDigit())
                        .padding(.leading, 8)
                }
            }
        }
        .padding(6)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
    }

    /// Interval mode reports the bucket the cursor falls into; absent buckets report nothing.
    private func tokenHoverValue(series: TokenSeries, at date: Date) -> String? {
        if tokenMode == .interval {
            let buckets = tokenDerived.buckets[series] ?? []
            return buckets.first(where: { date >= $0.start && date < $0.end })
                .map { $0.value.formatted(.number.precision(.fractionLength(0)).locale(appLocale())) }
        }
        let points = tokenDerived.points[series] ?? []
        return points.first(where: { $0.t >= date && $0.t.timeIntervalSince(date) < range.bucket })
            .map { $0.value.formatted(.number.precision(.fractionLength(0)).locale(appLocale())) }
    }

    private var xAxis: some AxisContent {
        AxisMarks(values: .automatic) { _ in
            AxisGridLine()
            AxisTick()
            AxisValueLabel(format: axisDateFormat, centered: false, anchor: .top, collisionResolution: .greedy)
        }
    }

    @AxisContentBuilder private func yAxis(percent: Bool) -> some AxisContent {
        if percent {
            AxisMarks(values: [0.0, 25.0, 50.0, 75.0, 100.0]) { value in
                AxisGridLine()
                AxisTick()
                AxisValueLabel {
                    if let number = value.as(Double.self) { Text("\(Int(number)) %") }
                }
            }
        } else {
            AxisMarks { value in
                AxisGridLine()
                AxisTick()
                AxisValueLabel {
                    if let number = value.as(Double.self) {
                        Text(number.formatted(.number.precision(.fractionLength(0...2)).locale(appLocale())))
                    }
                }
            }
        }
    }

    private var axisDateFormat: Date.FormatStyle {
        if range.duration <= 86400 {
            return .dateTime.hour().minute().locale(appLocale())
        }
        if range.duration <= 7 * 86400 {
            return .dateTime.month(.abbreviated).day().hour().locale(appLocale())
        }
        return .dateTime.month(.abbreviated).day().locale(appLocale())
    }

    private func annotationAlignment(_ date: Date) -> Alignment {
        date < chartStart.addingTimeInterval(range.duration / 2) ? .leading : .trailing
    }

    private func singlePointSegments(_ points: [HistoryPoint]) -> [HistoryPoint] {
        var counts: [Int: Int] = [:]
        for point in points { counts[point.segment, default: 0] += 1 }
        return points.filter { counts[$0.segment] == 1 }
    }

    private func timeText(_ date: Date) -> String {
        date.formatted(.dateTime.hour().minute().locale(appLocale()))
    }

    private func shortDateText(_ date: Date) -> String {
        Calendar.current.isDateInToday(date)
            ? date.formatted(.dateTime.hour().minute().locale(appLocale()))
            : date.formatted(.dateTime.month(.abbreviated).day().hour().locale(appLocale()))
    }

    private func bucketIntervalText(_ bucket: HistoryBucket) -> String {
        bucket.start.formatted(axisDateFormat) + " – " + bucket.end.formatted(axisDateFormat)
    }

    @ViewBuilder private func hoverLabel(at date: Date, series: [HistorySeries], mode: HistoryMode,
                                         fullLabels: Bool) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(timeText(date)).font(.caption2).foregroundStyle(.secondary)
            ForEach(series, id: \.self) { item in
                HStack(spacing: 4) {
                    Circle().fill(color(for: item)).frame(width: 6, height: 6)
                    Text(fullLabels ? label(for: item) : shortLabel(for: item)).font(.caption2)
                    Text(hoverValue(series: item, at: date, mode: mode) ?? "—")
                        .font(.caption2.monospacedDigit())
                        .padding(.leading, 8)
                }
            }
        }
        .padding(6)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
    }

    @ViewBuilder private func paceLabel(_ bucket: HistoryBucket, series: HistorySeries) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(bucketIntervalText(bucket)).font(.caption2).foregroundStyle(.secondary)
            HStack(spacing: 4) {
                Circle().fill(color(for: series)).frame(width: 6, height: 6)
                Text(seriesValueText(series: series, value: bucket.value, cumulative: true))
                    .font(.caption2.monospacedDigit())
            }
        }
        .padding(6)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
    }

    private func hoverValue(series: HistorySeries, at date: Date, mode: HistoryMode) -> String? {
        let points = derived.points[series] ?? []
        let point: HistoryPoint?
        switch mode {
        case .remaining:
            point = points.min { abs($0.t.timeIntervalSince(date)) < abs($1.t.timeIntervalSince(date)) }
        case .cumulative:
            point = points.last(where: { $0.t <= date }) ?? points.first
        case .pace:
            point = nil
        }
        guard let point else { return nil }
        return seriesValueText(series: series, value: point.value, cumulative: mode == .cumulative)
    }

    private func seriesValueText(series: HistorySeries, value: Double, cumulative: Bool) -> String {
        if series.key.hasPrefix("balance:") {
            let text = formatBalance(Balance(currency: String(series.key.dropFirst("balance:".count)),
                                             amount: NSDecimalNumber(value: value).decimalValue))
            return cumulative ? "+" + text : text
        }
        return cumulative
            ? "+" + percentNumber(value, fractionDigits: value < 10 ? 1 : 0) + " %"
            : percentNumber(value, fractionDigits: 0) + " %"
    }

    private func percentNumber(_ value: Double, fractionDigits: Int) -> String {
        value.formatted(.number.precision(.fractionLength(fractionDigits)).locale(appLocale()))
    }
}

// MARK: - Summary cards

extension HistoryView {
    @ViewBuilder private func summaryCard(_ series: HistorySeries) -> some View {
        if let summary = derived.summaries[series] {
            let isBalance = series.key.hasPrefix("balance:")
            let currentText = summary.current.map { value in
                isBalance ? seriesValueText(series: series, value: value, cumulative: false)
                          : percentNumber(value, fractionDigits: 0) + " %"
            } ?? "—"
            let consumedText = seriesValueText(series: series, value: summary.consumed, cumulative: true)
            let rateText = summary.ratePerHour.map { rate in
                isBalance ? seriesValueText(series: series, value: rate, cumulative: false) + "/h"
                          : percentNumber(rate, fractionDigits: 1) + " %/h"
            }
            let outlookText = summary.outlook.map { outlook -> String in
                switch outlook {
                case .exhausted(let date): String(format: L("Épuisé vers %@"), shortDateText(date))
                case .holdsUntilReset: L("Tient jusqu’à la réinitialisation")
                }
            }
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 5) {
                    Circle().fill(color(for: series)).frame(width: 8, height: 8)
                    Text(label(for: series)).font(.caption).lineLimit(1)
                }
                Text(currentText).font(.title2.monospacedDigit())
                Text(L("Consommé sur la période")).font(.caption2).foregroundStyle(.secondary)
                Text(consumedText).font(.caption.monospacedDigit())
                if let rateText {
                    Text(rateText).font(.caption2).foregroundStyle(.secondary)
                }
                if let outlookText {
                    Text(outlookText)
                        .font(.caption2)
                        .foregroundStyle(summary.outlook == .holdsUntilReset ? Color.secondary : Color.orange)
                }
            }
            .padding(10)
            .frame(minWidth: 150, alignment: .leading)
            .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 8))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(label(for: series))
            .accessibilityValue(([currentText, L("Consommé sur la période") + " " + consumedText]
                                 + (rateText.map { [$0] } ?? [])
                                 + (outlookText.map { [$0] } ?? [])).joined(separator: ", "))
        }
    }
}

// MARK: - Wrapping layout

private struct FlowLayout: Layout {
    var spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var maxX: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0, x + size.width > width {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
            maxX = max(maxX, x - spacing)
        }
        return CGSize(width: proposal.width ?? maxX, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > bounds.minX, x + size.width > bounds.maxX {
                x = bounds.minX
                y += rowHeight + spacing
                rowHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: .unspecified)
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}
