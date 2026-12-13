import Foundation

/// The last reading of one source of a server account. A failed or offline reading keeps the
/// previous dated values and marks them stale; it never records new ones.
public struct ServerSourceSnapshot: Codable, Hashable, Sendable {
    public var kind: ServerSourceKind
    public var state: ServerSourceState
    /// Date of the last successful reading; kept (and displayed as such) while the source is stale.
    public var date: Date?
    /// Raw `ErrorKind` value of the last failure, localized at display. Never a received value.
    public var errorCode: String?
    /// Models of the last successful reading: discovered for a models source, observed for a
    /// counter source. Empty until the first success.
    public var models: [String]
    /// How many names the discovery limit dropped ("+ N others").
    public var extraModels: Int
    /// Cumulative counters of the last successful reading, when the source reports them.
    public var counters: ServerCounters?
    public var scope: ServerScope?

    public init(kind: ServerSourceKind, state: ServerSourceState, date: Date? = nil, errorCode: String? = nil,
                models: [String] = [], extraModels: Int = 0, counters: ServerCounters? = nil, scope: ServerScope? = nil) {
        self.kind = kind; self.state = state; self.date = date; self.errorCode = errorCode
        self.models = models; self.extraModels = extraModels; self.counters = counters; self.scope = scope
    }

    /// The localized description of the last failure, or nil.
    public var errorMessage: String? { errorCode.flatMap { ErrorKind(rawValue: $0)?.serverMessage } }
}

/// The complete per-source picture of one refresh of a server account.
public struct ServerSnapshot: Codable, Hashable, Sendable {
    /// One entry per effective source of the configuration, in the configuration's order.
    public var sources: [ServerSourceSnapshot]
    public var updatedAt: Date

    public init(sources: [ServerSourceSnapshot], updatedAt: Date = Date()) {
        self.sources = sources; self.updatedAt = updatedAt
    }

    /// Models discovered by a models source (the model list itself).
    public var discoveredModels: [String] {
        sources.first(where: { $0.kind == .models })?.models ?? []
    }
    /// Models observed through counters (Prometheus or JSON sources).
    public var observedModels: [String] {
        var names: [String] = []
        var seen = Set<String>()
        for source in sources where source.kind != .models {
            for reading in source.counters?.readings ?? [] {
                guard let model = reading.model, seen.insert(model).inserted else { continue }
                names.append(model)
            }
        }
        return names
    }
    /// All model names shown by the panel, without duplicates: observed first, then discovered.
    public var models: [String] {
        var names = observedModels
        var seen = Set(names)
        for name in discoveredModels where seen.insert(name).inserted { names.append(name) }
        return names
    }
    /// The counters of the most recent successful counter source; a server account reads exactly
    /// one counter source, so this is unambiguous.
    public var counters: ServerCounters? {
        sources.filter { $0.state == .success }.compactMap(\.counters).last
    }
    public var scope: ServerScope? { counters?.scope ?? sources.last?.scope }
    /// True when at least one source succeeded in the last refresh.
    public var hasSuccess: Bool { sources.contains { $0.state == .success } }
}

extension ServerSnapshot {
    public func retaining(_ previous: ServerSnapshot?) -> ServerSnapshot {
        var merged = self
        for i in sources.indices where sources[i].state != .success {
            guard var old = previous?.sources.first(where: { $0.kind == sources[i].kind }), old.date != nil else { continue }
            old.state = .stale
            old.errorCode = sources[i].errorCode
            merged.sources[i] = old
        }
        if !hasSuccess, let previous { merged.updatedAt = previous.updatedAt }
        return merged
    }
}


extension ErrorKind {
    public var serverMessage: String {
        switch self {
        case .invalidConfig: L("Configuration invalide")
        case .permissionRequired: L("Accès au réseau local refusé")
        case .process: L("Impossible de lire ou écrire les réglages")
        default: message
        }
    }
}
