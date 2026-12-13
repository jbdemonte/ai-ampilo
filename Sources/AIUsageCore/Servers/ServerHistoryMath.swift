import Foundation

/// One observed counter variation between two consecutive recorded readings of the same server.
/// Dedicated math: no `HistoryMath.consumptions` filtering, no interpolation, no invented consumption.
public struct ServerSeriesDelta: Hashable, Sendable {
    public var model: String?
    public var direction: TokenDirection
    public var fingerprint: String?
    public var tokens: UInt64
    public init(model: String?, direction: TokenDirection, fingerprint: String?, tokens: UInt64) {
        self.model = model; self.direction = direction; self.fingerprint = fingerprint; self.tokens = tokens
    }
    /// Structured identity for charts and totals: never a lossy string concatenation.
    public var identity: ServerCounterReading {
        ServerCounterReading(model: model, direction: direction, fingerprint: fingerprint, value: tokens)
    }
}

/// The variation observed between two consecutive readings. Attributed to the second reading's time.
public struct ServerTokenObservation: Sendable {
    public var at: Date
    public var previousAt: Date
    public var deltas: [ServerSeriesDelta]
    /// A counter dropped, a series disappeared/reappeared, or the process generation changed.
    public var rupture: Bool
    /// Only some series could be compared: the total below covers a partial set.
    public var partialCoverage: Bool
    /// The two readings are more than `HistoryMath.gap` apart: the variation covers a catch-up period.
    public var catchUp: Bool
    /// The variation's start lies before the requested range start (the range only contains its end).
    public var overlappingStart: Bool

    public var totalInput: UInt64 { Self.sum(deltas.filter { $0.direction == .input }.map(\.tokens)) }
    public var totalOutput: UInt64 { Self.sum(deltas.filter { $0.direction == .output }.map(\.tokens)) }
    public var hasData: Bool { !deltas.isEmpty }

    public static func sum(_ values: [UInt64]) -> UInt64 {
        var total: UInt64 = 0
        for value in values {
            let (summed, overflow) = total.addingReportingOverflow(value)
            total = overflow ? .max : summed
        }
        return total
    }
}

public enum ServerTokenMath {
    /// Compare two consecutive readings of one server. Only series present in both are compared;
    /// a first reading, a new series, a reappearance or a drop sets a new reference without inventing consumption.
    /// Example: 100 → 130 → 4 → 12 gives 38 observed tokens (30, then a new reference at 4, then 8).
    /// Returns nil when either reading carries no counters: no comparison is possible.
    public static func observation(previous: ServerCounters?, previousAt: Date,
                                   next: ServerCounters?, nextAt: Date) -> ServerTokenObservation? {
        guard let previous, let next else { return nil }
        var observation = ServerTokenObservation(at: nextAt, previousAt: previousAt, deltas: [],
                                                 rupture: false, partialCoverage: false, catchUp: false,
                                                 overlappingStart: false)
        if nextAt.timeIntervalSince(previousAt) > HistoryMath.gap { observation.catchUp = true }
        if previous.scope != next.scope {
            // A scope change is a distinct series space: nothing may be compared.
            observation.partialCoverage = true
            return observation
        }
        if previous.generation != next.generation {
            // Any generation transition — absent↔present or different values — is a rupture:
            // counters restarted, deltas would be meaningless. Only "both absent" or "exactly
            // equal" compares.
            observation.rupture = true
            observation.partialCoverage = true
            return observation
        }
        let previousByKey = Dictionary(uniqueKeysWithValues: previous.readings.map { ($0.identity, $0) })
        let nextByKey = Dictionary(uniqueKeysWithValues: next.readings.map { ($0.identity, $0) })
        observation.partialCoverage = previousByKey.keys != nextByKey.keys
        for (key, nextReading) in nextByKey {
            guard let before = previousByKey[key] else { continue } // new or reappeared series: new reference
            if nextReading.value < before.value {
                observation.partialCoverage = true
                observation.rupture = true // counter dropped: new reference, no consumption
                continue
            }
            // An unchanged value is a measured zero: the delta is kept, never skipped silently.
            observation.deltas.append(ServerSeriesDelta(model: nextReading.model, direction: nextReading.direction,
                                                        fingerprint: nextReading.fingerprint,
                                                        tokens: nextReading.value - before.value))
        }
        return observation
    }
}
