import Foundation

public enum HistoryRange: Int, CaseIterable, Sendable {
    case h1 = 1, h4 = 4, h8 = 8, h12 = 12, h24 = 24, d3 = 72, d7 = 168, d30 = 720, d90 = 2160, d365 = 8760

    public var duration: TimeInterval { TimeInterval(rawValue) * 3600 }

    public var bucket: TimeInterval {
        switch self {
        case .h1: 300
        case .h4: 900
        case .h8, .h12: 1800
        case .h24: 3600
        case .d3: 3 * 3600
        case .d7: 6 * 3600
        case .d30: 24 * 3600
        case .d90: 3 * 24 * 3600
        case .d365: 5 * 24 * 3600
        }
    }
}

public struct HistoryPoint: Equatable, Sendable {
    public var t: Date
    public var value: Double
    public var segment: Int
    public init(t: Date, value: Double, segment: Int) {
        self.t = t
        self.value = value
        self.segment = segment
    }
}

public struct HistoryBucket: Equatable, Sendable {
    public var start: Date
    public var end: Date
    public var value: Double
    public init(start: Date, end: Date, value: Double) {
        self.start = start
        self.end = end
        self.value = value
    }
}

public enum HistoryOutlook: Equatable, Sendable {
    case exhausted(Date)
    case holdsUntilReset
}

public struct HistorySummary: Equatable, Sendable {
    public var current: Double?
    public var consumed: Double
    public var ratePerHour: Double?
    public var outlook: HistoryOutlook?
    public init(current: Double?, consumed: Double, ratePerHour: Double?, outlook: HistoryOutlook?) {
        self.current = current
        self.consumed = consumed
        self.ratePerHour = ratePerHour
        self.outlook = outlook
    }
}

/// The JSONL balance dictionary also holds subscription credits. Only the chart key
/// carries the "balance:" prefix, so older currency keys keep their original meaning.
public enum HistoryBalance: Hashable, Sendable {
    case prepaid(String)
    case creditMoney(String)
    case creditCount

    static let seriesPrefix = "balance:"
    private static let creditPrefix = "credits:"
    private static let countKey = creditPrefix + "count"

    var sampleKey: String {
        switch self {
        case .prepaid(let currency): currency
        case .creditMoney(let currency): Self.creditPrefix + currency
        case .creditCount: Self.countKey
        }
    }

    public init?(seriesKey: String) {
        guard seriesKey.hasPrefix(Self.seriesPrefix) else { return nil }
        let key = seriesKey.dropFirst(Self.seriesPrefix.count)
        if key == Self.countKey { self = .creditCount }
        else if key.hasPrefix(Self.creditPrefix) { self = .creditMoney(String(key.dropFirst(Self.creditPrefix.count))) }
        else { self = .prepaid(String(key)) }
    }

    public var isSubscription: Bool {
        if case .prepaid = self { return false }
        return true
    }

    public var unit: String {
        switch self {
        case .prepaid(let currency), .creditMoney(let currency): currency
        case .creditCount: "cr"
        }
    }

    public func formatted(_ value: Double, language: String? = nil) -> String {
        let amount = NSDecimalNumber(value: value).decimalValue
        switch self {
        case .prepaid(let currency), .creditMoney(let currency):
            return formatBalance(Balance(currency: currency, amount: amount), language: language)
        case .creditCount:
            return SubscriptionCredits.count(amount).formatted(compact: true, language: language)
        }
    }
}

public enum HistoryMath {
    /// Two consecutive samples further apart mean the app was not running.
    public static let gap: TimeInterval = 2700

    private struct Consumption {
        var t: Date
        var amount: Double
        var duration: TimeInterval
    }

    private static func isBalance(_ key: String) -> Bool {
        key.hasPrefix(HistoryBalance.seriesPrefix)
    }

    private static func balanceKey(_ key: String) -> String {
        String(key.dropFirst(HistoryBalance.seriesPrefix.count))
    }

    /// Raw series value: consumed percentage for a window, amount for a balance.
    private static func rawValue(_ sample: HistorySample, key: String) -> Double? {
        if isBalance(key) { return sample.balances[balanceKey(key)] }
        return sample.windows[key]?.percent
    }

    /// Displayed series value: remaining percentage for a window, amount for a balance.
    private static func displayValue(_ sample: HistorySample, key: String) -> Double? {
        if isBalance(key) { return sample.balances[balanceKey(key)] }
        return sample.windows[key].map { 100 - min(100, max(0, $0.percent)) }
    }

    public static func keys(in samples: [HistorySample], range: HistoryRange, now: Date) -> [String] {
        let start = now.addingTimeInterval(-range.duration)
        var windowKeys: Set<String> = []
        var balanceKeys: Set<String> = []
        for sample in samples where sample.t >= start && sample.t <= now {
            windowKeys.formUnion(sample.windows.keys)
            balanceKeys.formUnion(sample.balances.keys)
        }
        return windowKeys.sorted() + balanceKeys.sorted().map { HistoryBalance.seriesPrefix + $0 }
    }

    /// Rescales points so that their highest value reaches `top`. Used to draw a balance on a percentage axis.
    public static func scaled(_ points: [HistoryPoint], to top: Double) -> [HistoryPoint] {
        guard let maximum = points.map(\.value).max() else { return [] }
        guard maximum > 0, top > 0 else {
            return points.map { HistoryPoint(t: $0.t, value: 0, segment: $0.segment) }
        }
        return points.map { HistoryPoint(t: $0.t, value: max(0, $0.value) * top / maximum, segment: $0.segment) }
    }

    public static func remaining(_ samples: [HistorySample], key: String, range: HistoryRange, now: Date,
                                 maxPoints: Int = 600) -> [HistoryPoint] {
        precondition(maxPoints >= 2)
        let start = now.addingTimeInterval(-range.duration)
        var points: [HistoryPoint] = []
        var segment = 0
        var previousT: Date?
        for sample in samples {
            guard sample.t >= start, sample.t <= now, let value = displayValue(sample, key: key) else { continue }
            if let previousT, sample.t.timeIntervalSince(previousT) > gap { segment += 1 }
            points.append(HistoryPoint(t: sample.t, value: value, segment: segment))
            previousT = sample.t
        }
        return reduced(points, range: range, now: now, maxPoints: maxPoints)
    }

    public static func pace(_ samples: [HistorySample], key: String, range: HistoryRange, now: Date) -> [HistoryBucket] {
        let start = now.addingTimeInterval(-range.duration)
        let count = Int((range.duration / range.bucket).rounded())
        var values = [Double](repeating: 0, count: count)
        for consumption in consumptions(samples, key: key) where consumption.t >= start && consumption.t <= now {
            let index = min(count - 1, Int(floor(consumption.t.timeIntervalSince(start) / range.bucket)))
            values[max(0, index)] += consumption.amount
        }
        return (0..<count).map { index in
            let bucketStart = start.addingTimeInterval(Double(index) * range.bucket)
            let bucketEnd = index == count - 1 ? now : bucketStart.addingTimeInterval(range.bucket)
            return HistoryBucket(start: bucketStart, end: bucketEnd, value: values[index])
        }
    }

    public static func cumulative(_ samples: [HistorySample], key: String, range: HistoryRange, now: Date,
                                  maxPoints: Int = 600) -> [HistoryPoint] {
        precondition(maxPoints >= 2)
        let start = now.addingTimeInterval(-range.duration)
        let hasInRange = samples.contains { $0.t >= start && $0.t <= now && rawValue($0, key: key) != nil }
        guard hasInRange else { return [] }
        // A newly tracked credit balance has no readings before its first sample.
        // Preserve the cumulative total across outages without drawing across the gap.
        let isCredit = HistoryBalance(seriesKey: key)?.isSubscription == true
        var points = isCredit ? [] : [HistoryPoint(t: start, value: 0, segment: 0)]
        var total = 0.0
        var segment = 0
        for consumption in consumptions(samples, key: key, includeStarts: isCredit) where consumption.t >= start && consumption.t <= now {
            if isCredit, let last = points.last, consumption.t.timeIntervalSince(last.t) > gap { segment += 1 }
            total += consumption.amount
            points.append(HistoryPoint(t: consumption.t, value: total, segment: segment))
        }
        return reduced(points, range: range, now: now, maxPoints: maxPoints)
    }

    public static func summary(_ samples: [HistorySample], key: String, range: HistoryRange, now: Date) -> HistorySummary {
        let start = now.addingTimeInterval(-range.duration)
        let inRange = samples.filter { $0.t >= start && $0.t <= now && rawValue($0, key: key) != nil }
        let current = inRange.last.flatMap { displayValue($0, key: key) }
        let periodConsumptions = consumptions(samples, key: key).filter { $0.t >= start && $0.t <= now }
        let consumed = periodConsumptions.reduce(0) { $0 + $1.amount }
        let observed = periodConsumptions.reduce(0) { $0 + $1.duration }
        var ratePerHour: Double?
        if observed >= 600, consumed > 0 { ratePerHour = consumed / (observed / 3600) }

        var outlook: HistoryOutlook?
        if let ratePerHour, let current, current > 0, let last = inRange.last,
           now.timeIntervalSince(last.t) <= gap {
            let exhaustion = last.t.addingTimeInterval(current / ratePerHour * 3600)
            let lastReset = last.windows[key]?.resetsAt
            if !isBalance(key), let reset = lastReset, reset > last.t, reset <= exhaustion {
                outlook = .holdsUntilReset
            } else if exhaustion > now.addingTimeInterval(30 * 86400) {
                outlook = nil
            } else {
                outlook = .exhausted(exhaustion)
            }
        }
        return HistorySummary(current: current, consumed: consumed, ratePerHour: ratePerHour, outlook: outlook)
    }

    /// Consumption of every consecutive pair of the whole series, in chronological order.
    private static func consumptions(_ samples: [HistorySample], key: String, includeStarts: Bool = false) -> [Consumption] {
        var series: [(sample: HistorySample, value: Double)] = []
        for sample in samples {
            if let value = rawValue(sample, key: key) { series.append((sample, value)) }
        }
        guard let first = series.first else { return [] }
        var result: [Consumption] = []
        if includeStarts { result.append(Consumption(t: first.sample.t, amount: 0, duration: 0)) }
        var high = first.value
        var previous = first
        for item in series.dropFirst() {
            let delta = item.sample.t.timeIntervalSince(previous.sample.t)
            if delta > gap {
                if includeStarts { result.append(Consumption(t: item.sample.t, amount: 0, duration: 0)) }
                high = item.value
                previous = item
                continue
            }
            if isBalance(key) {
                result.append(Consumption(t: item.sample.t, amount: max(0, high - item.value), duration: delta))
                high = item.value
            } else {
                let previousWindow = previous.sample.windows[key]!
                let currentWindow = item.sample.windows[key]!
                var newCycle = false
                if let previousReset = previousWindow.resetsAt, previousReset <= item.sample.t {
                    if let currentReset = currentWindow.resetsAt {
                        newCycle = currentReset > previousReset.addingTimeInterval(60)
                    } else {
                        newCycle = previous.sample.t < previousReset
                    }
                }
                if newCycle {
                    result.append(Consumption(t: item.sample.t, amount: item.value, duration: delta))
                    high = item.value
                } else if item.value >= high {
                    result.append(Consumption(t: item.sample.t, amount: item.value - high, duration: delta))
                    high = item.value
                } else if high - item.value >= 5 {
                    result.append(Consumption(t: item.sample.t, amount: 0, duration: delta))
                    high = item.value
                } else {
                    result.append(Consumption(t: item.sample.t, amount: 0, duration: delta))
                }
            }
            previous = item
        }
        return result
    }

    /// Keeps the first point and the last point of each of `maxPoints - 1` equal intervals.
    private static func reduced(_ points: [HistoryPoint], range: HistoryRange, now: Date, maxPoints: Int) -> [HistoryPoint] {
        guard points.count > maxPoints else { return points }
        let start = now.addingTimeInterval(-range.duration)
        let intervals = maxPoints - 1
        let width = range.duration / Double(intervals)
        // Points are chronological: one pass keeps the last point of each interval.
        var result = [points[0]]
        var pending: (interval: Int, point: HistoryPoint)?
        for point in points.dropFirst() {
            let interval = min(intervals - 1, max(0, Int(floor(point.t.timeIntervalSince(start) / width))))
            if let previous = pending, previous.interval != interval { result.append(previous.point) }
            pending = (interval, point)
        }
        if let pending { result.append(pending.point) }
        return result
    }
}
