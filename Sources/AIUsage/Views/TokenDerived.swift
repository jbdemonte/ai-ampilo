import Foundation
import AIUsageCore

struct TokenSeries: Hashable, Sendable {
    var account: UUID
    var model: String?
    var scope: ServerScope
    var direction: TokenDirection

    var sortKey: (String, String, String) { (account.uuidString, model ?? "\u{0}global", scope.rawValue + direction.sortKey) }
}

/// Total observed tokens of one series over the range, with the flags that qualify it.
struct TokenTotal: Sendable {
    var tokens: UInt64 = 0
    var rupture = false
    var partialCoverage = false
    var catchUp = false
    var overlappingStart = false

    var flagNotes: [String] {
        var notes: [String] = []
        if overlappingStart { notes.append(L("Inclut la période précédente")) }
        if catchUp { notes.append(L("Période sans relevés")) }
        if rupture { notes.append(L("Réinitialisation")) }
        if partialCoverage { notes.append(L("Données partielles")) }
        return notes
    }
}

/// One bounded accumulator for both the panel and the chart.
struct TokenDerived: Sendable {
    var series: [TokenSeries] = []
    var buckets: [TokenSeries: [HistoryBucket]] = [:]
    var points: [TokenSeries: [HistoryPoint]] = [:]
    var totals: [TokenSeries: TokenTotal] = [:]
    var waitingAccounts: Set<UUID> = []
    var hasCounters = false
    var rupture = false

    mutating func collect(account: UUID, start: Date, end: Date, width: TimeInterval,
                          stream: (_ visit: (HistorySample) -> Void) -> Void) {
        let count = max(1, Int(ceil(end.timeIntervalSince(start) / width)))
        var previous: HistorySample?
        var values: [TokenSeries: [Int: UInt64]] = [:]
        var compared = false
        var gaps = false
        var reset = false
        stream { sample in
            guard let counters = sample.counters, sample.t <= end else { return }
            hasCounters = true
            defer { previous = sample }
            guard sample.t >= start, let last = previous, last.t < sample.t,
                  let change = ServerTokenMath.observation(previous: last.counters, previousAt: last.t,
                                                           next: counters, nextAt: sample.t) else { return }
            compared = true
            reset = reset || change.rupture
            gaps = gaps || change.partialCoverage
            let index = min(count - 1, Int(sample.t.timeIntervalSince(start) / width))
            for delta in change.deltas {
                let key = TokenSeries(account: account, model: delta.model, scope: counters.scope, direction: delta.direction)
                let old = values[key]?[index] ?? 0
                values[key, default: [:]][index] = ServerTokenObservation.sum([old, delta.tokens])
                var total = totals[key] ?? TokenTotal()
                total.tokens = ServerTokenObservation.sum([total.tokens, delta.tokens])
                total.catchUp = total.catchUp || change.catchUp
                total.overlappingStart = total.overlappingStart || last.t < start
                totals[key] = total
            }
        }
        rupture = rupture || reset
        if let previous, previous.t >= start && !compared { waitingAccounts.insert(account) }
        for (key, intervals) in values {
            totals[key]?.rupture = reset
            totals[key]?.partialCoverage = gaps
            var running: UInt64 = 0
            var segment = 0
            var lastIndex = -1
            for index in intervals.keys.sorted() {
                let amount = intervals[index] ?? 0
                let from = start.addingTimeInterval(Double(index) * width)
                let to = min(end, from.addingTimeInterval(width))
                if index > lastIndex + 1 { segment += 1 }
                lastIndex = index
                buckets[key, default: []].append(.init(start: from, end: to, value: Double(amount)))
                running = ServerTokenObservation.sum([running, amount])
                points[key, default: []].append(.init(t: to, value: Double(running), segment: segment))
            }
        }
        series = totals.keys.sorted { $0.sortKey < $1.sortKey }
    }
}
