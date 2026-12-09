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

/// Pre-computed inputs used by the demo screenshots: nothing is loaded or remembered.
struct HistoryPreset {
    var samples: [HistorySample]
    var range: HistoryRange
    var mode: HistoryMode
    var now: Date
}

@MainActor enum HistoryWindow {
    private static var window: NSWindow?
    private static let defaultSize = NSSize(width: 760, height: 540)

    static func show(store: UsageStore, account: UUID?) {
        let target = account ?? store.enabledAccounts.first?.id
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
        let controller = NSHostingController(rootView: HistoryView(store: store, account: target))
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
        var account: UUID?
        var revision: Int
    }

    private struct ComputeKey: Equatable, Sendable {
        var samplesVersion: Int
        var range: HistoryRange
        var mode: HistoryMode
        var now: Date
    }

    private struct Derived: Sendable {
        var mode = HistoryMode.remaining
        var keys: [String] = []
        var points: [String: [HistoryPoint]] = [:]
        var buckets: [String: [HistoryBucket]] = [:]
        var summaries: [String: HistorySummary] = [:]

        nonisolated init() {}

        nonisolated init(samples: [HistorySample], range: HistoryRange, mode: HistoryMode, now: Date) {
            self.mode = mode
            keys = HistoryMath.keys(in: samples, range: range, now: now)
            for key in keys {
                // A superseded request stops between two series.
                if Task.isCancelled { break }
                summaries[key] = HistoryMath.summary(samples, key: key, range: range, now: now)
                switch mode {
                case .remaining:
                    points[key] = HistoryMath.remaining(samples, key: key, range: range, now: now)
                case .pace:
                    buckets[key] = HistoryMath.pace(samples, key: key, range: range, now: now)
                case .cumulative:
                    points[key] = HistoryMath.cumulative(samples, key: key, range: range, now: now)
                }
            }
        }
    }

    private var palette: [Color] { [.blue, .orange, .green, .purple, .pink, .teal, .indigo, .brown] }

    let store: UsageStore
    private let preset: HistoryPreset?

    @AppStorage("AIUsageHistoryRange") private var storedRange = HistoryRange.h24.rawValue
    @AppStorage("AIUsageHistoryMode") private var storedMode = HistoryMode.remaining.rawValue

    @State private var selection: UUID?
    @State private var samples: [HistorySample] = []
    // Compared instead of the samples themselves: the key is rebuilt on every hover.
    @State private var samplesVersion = 0
    @State private var activeKeys: Set<String> = []
    @State private var derived = Derived()
    @State private var selectedDate: Date?

    init(store: UsageStore, account: UUID?, preset: HistoryPreset? = nil) {
        self.store = store
        self.preset = preset
        _selection = State(initialValue: account ?? store.enabledAccounts.first?.id)
        _samples = State(initialValue: preset?.samples ?? [])
    }

    private var range: HistoryRange {
        preset?.range ?? HistoryRange(rawValue: storedRange) ?? .h24
    }

    private var mode: HistoryMode {
        preset?.mode ?? HistoryMode(rawValue: storedMode) ?? .remaining
    }

    private var effectiveNow: Date { preset?.now ?? store.now }
    private var chartStart: Date { effectiveNow.addingTimeInterval(-range.duration) }
    private var account: Account? { store.enabledAccounts.first { $0.id == selection } }
    private var activeSeries: [String] { derived.keys.filter { activeKeys.contains($0) } }
    private var isBalanceView: Bool { !activeSeries.isEmpty && activeSeries.allSatisfy { $0.hasPrefix("balance:") } }

    private var rangeBinding: Binding<HistoryRange> {
        if preset != nil { return .constant(range) }
        return Binding(get: { range }, set: { storedRange = $0.rawValue })
    }

    private var modeBinding: Binding<HistoryMode> {
        if preset != nil { return .constant(mode) }
        return Binding(get: { mode }, set: { storedMode = $0.rawValue })
    }

    private var loadKey: LoadKey {
        LoadKey(account: selection, revision: preset == nil ? store.historyRevision : 0)
    }

    private var computeKey: ComputeKey {
        ComputeKey(samplesVersion: samplesVersion, range: range, mode: mode, now: effectiveNow)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            topBar
            HStack {
                modeControl
                Spacer(minLength: 0)
            }
            if !derived.keys.isEmpty { seriesChips }
            chartArea.frame(maxWidth: .infinity, maxHeight: .infinity)
            if !derived.keys.isEmpty { summaryCards }
        }
        .padding(16)
        .frame(minWidth: 620, minHeight: 440)
        .task(id: loadKey) { await load() }
        .task(id: computeKey) { await compute() }
        .onAppear { reconcileSelection() }
        .onChange(of: store.enabledAccounts.map(\.id)) { _, _ in reconcileSelection() }
        .onChange(of: selection) { _, _ in
            guard preset == nil else { return }
            samples = []
            samplesVersion += 1
            derived = Derived()
            activeKeys = []
            selectedDate = nil
        }
        .onChange(of: range) { _, _ in selectedDate = nil }
        .onChange(of: mode) { _, _ in selectedDate = nil }
    }

    private func load() async {
        guard preset == nil else { return }
        guard let selection else {
            samples = []
            samplesVersion += 1
            derived = Derived()
            return
        }
        let loaded = await store.history(for: selection)
        guard !Task.isCancelled else { return }
        samples = loaded
        samplesVersion += 1
    }

    private func compute() async {
        let key = computeKey, snapshot = samples
        // A month of samples takes a few tenths of a second: not on the main thread.
        // Not a detached task: this one is cancelled with the request it serves.
        let result = await Self.derive(snapshot, range: key.range, mode: key.mode, now: key.now)
        guard !Task.isCancelled else { return }
        derived = result
        updateActiveKeys(with: result.keys)
    }

    private nonisolated static func derive(_ samples: [HistorySample], range: HistoryRange, mode: HistoryMode,
                                           now: Date) async -> Derived {
        Derived(samples: samples, range: range, mode: mode, now: now)
    }

    private func reconcileSelection() {
        guard preset == nil else { return }
        let ids = store.enabledAccounts.map(\.id)
        if let selection, ids.contains(selection) { return }
        selection = ids.first
    }

    private func updateActiveKeys(with keys: [String]) {
        guard !keys.isEmpty else {
            activeKeys = []
            return
        }
        let present = activeKeys.intersection(keys)
        if keys.contains(where: { $0.hasPrefix("balance:") }) {
            activeKeys = present.count == 1 ? present : [keys[0]]
        } else if present.isEmpty {
            activeKeys = Set(keys)
        } else {
            activeKeys = present
        }
    }

    private func toggle(_ key: String) {
        if key.hasPrefix("balance:") {
            activeKeys = [key]
            return
        }
        if activeKeys.contains(key) {
            if activeKeys.count > 1 { activeKeys.remove(key) }
        } else {
            activeKeys.insert(key)
        }
    }

    private func color(for key: String) -> Color {
        guard let index = derived.keys.firstIndex(of: key) else { return .gray }
        return palette[index % palette.count]
    }

    private func label(for key: String) -> String {
        if key.hasPrefix("balance:") {
            let currency = String(key.dropFirst("balance:".count))
            let count = derived.keys.filter { $0.hasPrefix("balance:") }.count
            return count > 1 ? L("Solde") + " · " + currency : L("Solde")
        }
        if let id = account?.id,
           let window = store.states[id]?.usage?.windows.first(where: { $0.id == key }) {
            let name = window.displayLabel()
            return window.group.map { $0 + " · " + name } ?? name
        }
        // Without live data a Codex window has no duration to name it: show what the key says.
        if key.hasPrefix("codex:") { return key.split(separator: ":").dropFirst().joined(separator: " · ") }
        return UsageWindow(id: key, label: key, percent: 0).displayLabel()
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
            Picker("", selection: $selection) {
                ForEach(store.enabledAccounts) { account in
                    Label(account.displayName, systemImage: account.provider.symbol).tag(Optional(account.id))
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

    private func rangeTitle(_ range: HistoryRange) -> String {
        switch range {
        case .h1, .h4, .h8, .h12, .h24:
            return String(format: L("%d h"), range.rawValue)
        case .d3, .d7, .d30:
            return String(format: L("%d j"), range.rawValue / 24)
        }
    }

    private var seriesChips: some View {
        FlowLayout(spacing: 8) {
            ForEach(derived.keys, id: \.self) { key in
                let active = activeKeys.contains(key)
                Button { toggle(key) } label: {
                    HStack(spacing: 5) {
                        Circle().fill(color(for: key)).frame(width: 8, height: 8)
                        Text(label(for: key)).font(.caption)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Capsule().fill(color(for: key).opacity(active ? 0.18 : 0.06)))
                    .foregroundStyle(active ? Color.primary : Color.secondary)
                    .overlay(Capsule().stroke(color(for: key).opacity(active ? 0.5 : 0.15), lineWidth: 1))
                }
                .buttonStyle(.plain)
            }
        }
    }

    @ViewBuilder private var chartArea: some View {
        if derived.keys.isEmpty {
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
            case .remaining: remainingChart
            case .pace: paceCharts
            case .cumulative: cumulativeChart
            }
        }
    }

    private var summaryCards: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(alignment: .top, spacing: 10) {
                ForEach(activeSeries, id: \.self) { key in
                    summaryCard(key)
                }
            }
        }
    }
}

// MARK: - Charts

extension HistoryView {
    @ViewBuilder private var remainingChart: some View {
        if isBalanceView {
            remainingChartBase
        } else {
            remainingChartBase.chartYScale(domain: 0.0...100.0)
        }
    }

    private var remainingChartBase: some View {
        Chart {
            if activeSeries.count == 1, let series = activeSeries.first, let points = derived.points[series] {
                ForEach(Array(points.enumerated()), id: \.offset) { _, point in
                    AreaMark(x: .value("Date", point.t),
                             yStart: .value("Base", 0.0),
                             yEnd: .value("Valeur", point.value),
                             series: .value("Série", "\(series)#\(point.segment)"))
                        .interpolationMethod(.monotone)
                        .foregroundStyle(LinearGradient(colors: [color(for: series).opacity(0.25), color(for: series).opacity(0)],
                                                        startPoint: .top, endPoint: .bottom))
                }
            }
            ForEach(activeSeries, id: \.self) { series in
                ForEach(Array((derived.points[series] ?? []).enumerated()), id: \.offset) { _, point in
                    LineMark(x: .value("Date", point.t),
                             y: .value("Valeur", point.value),
                             series: .value("Série", "\(series)#\(point.segment)"))
                        .interpolationMethod(.monotone)
                        .foregroundStyle(color(for: series))
                }
                ForEach(Array(singlePointSegments(derived.points[series] ?? []).enumerated()), id: \.offset) { _, point in
                    PointMark(x: .value("Date", point.t), y: .value("Valeur", point.value))
                        .foregroundStyle(color(for: series))
                }
            }
            hoverMarks(mode: .remaining)
        }
        .chartXScale(domain: chartStart...effectiveNow)
        .chartXAxis { xAxis }
        .chartYAxis { yAxis }
        .chartXSelection(value: $selectedDate)
        .accessibilityLabel(L("Historique") + ", " + HistoryMode.remaining.title)
    }

    private var cumulativeChart: some View {
        let highest = activeSeries.flatMap { derived.points[$0] ?? [] }.map(\.value).max() ?? 0
        let maxValue = highest > 0 ? highest : 1
        return Chart {
            ForEach(activeSeries, id: \.self) { series in
                ForEach(Array((derived.points[series] ?? []).enumerated()), id: \.offset) { _, point in
                    LineMark(x: .value("Date", point.t),
                             y: .value("Valeur", point.value),
                             series: .value("Série", series))
                        .interpolationMethod(.stepEnd)
                        .foregroundStyle(color(for: series))
                }
            }
            hoverMarks(mode: .cumulative)
        }
        .chartXScale(domain: chartStart...effectiveNow)
        .chartXAxis { xAxis }
        .chartYScale(domain: 0...(maxValue * 1.1))
        .chartXSelection(value: $selectedDate)
        .accessibilityLabel(L("Historique") + ", " + HistoryMode.cumulative.title)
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

    private func paceChart(_ series: String) -> some View {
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

    @ChartContentBuilder private func hoverMarks(mode: HistoryMode) -> some ChartContent {
        if let selectedDate {
            RuleMark(x: .value("Sélection", selectedDate))
                .foregroundStyle(.secondary)
                .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))
                .annotation(position: .top,
                            alignment: annotationAlignment(selectedDate),
                            spacing: 4,
                            overflowResolution: .init(x: .fit(to: .chart), y: .fit(to: .chart))) {
                    hoverLabel(at: selectedDate, mode: mode)
                }
        }
    }

    private var xAxis: some AxisContent {
        AxisMarks(values: .automatic) { _ in
            AxisGridLine()
            AxisTick()
            AxisValueLabel(format: axisDateFormat)
        }
    }

    @AxisContentBuilder private var yAxis: some AxisContent {
        if isBalanceView {
            AxisMarks { value in
                AxisGridLine()
                AxisTick()
                AxisValueLabel {
                    if let number = value.as(Double.self) {
                        Text(number.formatted(.number.precision(.fractionLength(0...2)).locale(appLocale())))
                    }
                }
            }
        } else {
            AxisMarks(values: [0.0, 25.0, 50.0, 75.0, 100.0]) { value in
                AxisGridLine()
                AxisTick()
                AxisValueLabel {
                    if let number = value.as(Double.self) { Text("\(Int(number)) %") }
                }
            }
        }
    }

    private var axisDateFormat: Date.FormatStyle {
        range.duration <= 86400
            ? .dateTime.hour().minute().locale(appLocale())
            : .dateTime.month(.abbreviated).day().hour().locale(appLocale())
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

    @ViewBuilder private func hoverLabel(at date: Date, mode: HistoryMode) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(timeText(date)).font(.caption2).foregroundStyle(.secondary)
            ForEach(activeSeries, id: \.self) { series in
                HStack(spacing: 4) {
                    Circle().fill(color(for: series)).frame(width: 6, height: 6)
                    Text(label(for: series)).font(.caption2)
                    Text(hoverValue(series: series, at: date, mode: mode) ?? "—")
                        .font(.caption2.monospacedDigit())
                        .padding(.leading, 8)
                }
            }
        }
        .padding(6)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
    }

    @ViewBuilder private func paceLabel(_ bucket: HistoryBucket, series: String) -> some View {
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

    private func hoverValue(series: String, at date: Date, mode: HistoryMode) -> String? {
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

    private func seriesValueText(series: String, value: Double, cumulative: Bool) -> String {
        if series.hasPrefix("balance:") {
            let text = formatBalance(Balance(currency: String(series.dropFirst("balance:".count)),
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
    @ViewBuilder private func summaryCard(_ series: String) -> some View {
        if let summary = derived.summaries[series] {
            let isBalance = series.hasPrefix("balance:")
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
