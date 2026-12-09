import Foundation

/// One point of the per-account history: consumed percentages per quota window and balances.
public struct HistorySample: Equatable, Sendable {
    public struct Window: Equatable, Sendable {
        public var percent: Double
        public var resetsAt: Date?
        public init(percent: Double, resetsAt: Date? = nil) {
            self.percent = percent
            self.resetsAt = resetsAt
        }
    }

    public var t: Date
    public var windows: [String: Window]
    public var balances: [String: Double]

    public init(t: Date, windows: [String: Window] = [:], balances: [String: Double] = [:]) {
        self.t = Self.wholeSecond(t)
        self.windows = windows.compactMapValues { window in
            guard window.percent.isFinite else { return nil }
            return Window(percent: window.percent, resetsAt: window.resetsAt.map(Self.wholeSecond))
        }
        self.balances = balances.filter { $0.value.isFinite }
    }

    public init(_ usage: AccountUsage) {
        var windows: [String: Window] = [:]
        for window in usage.windows where window.percent.isFinite {
            // A repeated key keeps the last value.
            windows[window.id] = Window(percent: window.percent, resetsAt: window.resetsAt.map(Self.wholeSecond))
        }
        var balances: [String: Double] = [:]
        for balance in usage.balances ?? [] {
            let amount = NSDecimalNumber(decimal: balance.amount).doubleValue
            guard amount.isFinite else { continue }
            balances[balance.currency] = amount
        }
        self.init(t: usage.fetchedAt, windows: windows, balances: balances)
    }

    public init?(line: String) {
        guard let data = line.data(using: .utf8),
              let parsed = try? JSONSerialization.jsonObject(with: data),
              let object = parsed as? [String: Any],
              let rawT = object["t"] as? NSNumber else { return nil }
        var windows: [String: Window] = [:]
        if let rawWindows = object["w"] as? [String: Any] {
            for (key, value) in rawWindows {
                guard let array = value as? [Any], let first = array.first as? NSNumber else { continue }
                let percent = first.doubleValue
                guard percent.isFinite else { continue }
                var resetsAt: Date?
                if array.count > 1, let second = array[1] as? NSNumber {
                    resetsAt = Self.wholeSecond(Date(timeIntervalSince1970: second.doubleValue))
                }
                windows[key] = Window(percent: percent, resetsAt: resetsAt)
            }
        }
        var balances: [String: Double] = [:]
        if let rawBalances = object["b"] as? [String: Any] {
            for (key, value) in rawBalances {
                guard let number = value as? NSNumber else { continue }
                let amount = number.doubleValue
                guard amount.isFinite else { continue }
                balances[key] = amount
            }
        }
        self.init(t: Date(timeIntervalSince1970: rawT.doubleValue), windows: windows, balances: balances)
    }

    /// Compact JSON with only the keys `t`, `w` and `b`, without the trailing newline.
    public var line: String {
        var parts = ["\"t\":\(Int64(t.timeIntervalSince1970))"]
        if !windows.isEmpty {
            let entries = windows.keys.sorted().map { key -> String in
                let window = windows[key]!
                let reset = window.resetsAt.map { String(Int64($0.timeIntervalSince1970)) } ?? "null"
                return "\(Self.jsonString(key)):[\(Self.number(window.percent)),\(reset)]"
            }
            parts.append("\"w\":{\(entries.joined(separator: ","))}")
        }
        if !balances.isEmpty {
            let entries = balances.keys.sorted().map { key in
                "\(Self.jsonString(key)):\(Self.number(balances[key]!))"
            }
            parts.append("\"b\":{\(entries.joined(separator: ","))}")
        }
        return "{" + parts.joined(separator: ",") + "}"
    }

    private static func wholeSecond(_ date: Date) -> Date {
        Date(timeIntervalSince1970: date.timeIntervalSince1970.rounded(.down))
    }

    private static func number(_ value: Double) -> String {
        String(value)
    }

    private static func jsonString(_ value: String) -> String {
        let data = (try? JSONEncoder().encode(value)) ?? Data("\"\"".utf8)
        return String(decoding: data, as: UTF8.self)
    }
}

/// Appends history samples to `history/<UUID>.jsonl` and keeps the hashed owner identity.
/// Synchronous by design: the app calls it from the main thread in decision order.
public final class HistoryStore: @unchecked Sendable {
    private struct AccountState {
        var loaded = false
        var lastLoadedAt: Date?
        var last: HistorySample?
    }

    private let paths: AppPaths
    private let retention: TimeInterval
    private let heartbeat: TimeInterval
    private let maintenanceInterval: TimeInterval = 86400
    private let lock = NSLock()
    private var states: [UUID: AccountState] = [:]

    public init(paths: AppPaths, retention: TimeInterval = 30 * 86400, heartbeat: TimeInterval = 900) {
        self.paths = paths
        self.retention = retention
        self.heartbeat = heartbeat
    }

    @discardableResult public func record(_ usage: AccountUsage, now: Date = Date()) -> Bool {
        lock.lock(); defer { lock.unlock() }
        do {
            try ensureDirectory()
            let id = usage.accountId
            var changed = false
            let incoming = usage.providerIdentity.hashed
            let stored = readOwner(id)
            if let stored, stored.compare(to: incoming) == .different {
                try removeFiles(id)
                states[id] = AccountState()
                changed = true
                if incoming != ProviderIdentity() {
                    try paths.write(incoming, to: ownerName(id))
                }
            } else if let stored {
                if stored.compare(to: incoming) == .same {
                    let merged = stored.merging(incoming)
                    if merged != stored { try paths.write(merged, to: ownerName(id)) }
                }
            } else if incoming != ProviderIdentity() {
                try paths.write(incoming, to: ownerName(id))
            }

            try loadIfNeeded(id, now: now)

            let sample = HistorySample(usage)
            guard !sample.windows.isEmpty || !sample.balances.isEmpty else { return changed }
            if let last = states[id]?.last, sample.t <= last.t { return changed }
            if let last = states[id]?.last, sample.windows == last.windows, sample.balances == last.balances,
               sample.t.timeIntervalSince(last.t) < heartbeat {
                return changed
            }
            try append(sample, to: id)
            states[id]?.last = sample
            return true
        } catch {
            Log.history("history record failed")
            return false
        }
    }

    public func samples(for account: UUID, since: Date) -> [HistorySample] {
        lock.lock(); defer { lock.unlock() }
        guard let data = try? Data(contentsOf: sampleURL(account)) else { return [] }
        var result: [HistorySample] = []
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
            guard let sample = HistorySample(line: String(line)), sample.t >= since else { continue }
            result.append(sample)
        }
        return result.sorted { $0.t < $1.t }
    }

    public func remove(_ account: UUID) throws {
        lock.lock(); defer { lock.unlock() }
        try removeFiles(account)
        states[account] = nil
    }

    public func removeAll() throws {
        lock.lock(); defer { lock.unlock() }
        states.removeAll()
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: directory.path) else { return }
        for url in try fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
            do { try fileManager.removeItem(at: url) }
            catch let error as CocoaError where error.code == .fileNoSuchFile {}
        }
    }

    public func maintain(keeping accounts: Set<UUID>, now: Date = Date()) {
        lock.lock(); defer { lock.unlock() }
        do {
            try ensureDirectory()
            let fileManager = FileManager.default
            for url in try fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
                let name = url.lastPathComponent
                guard name.count > 36, let id = UUID(uuidString: String(name.prefix(36))) else { continue }
                let suffix = String(name.dropFirst(36))
                guard suffix == ".jsonl" || suffix == ".owner.json" else { continue }
                if !accounts.contains(id) {
                    do { try fileManager.removeItem(at: url) }
                    catch let error as CocoaError where error.code == .fileNoSuchFile {}
                    states[id] = nil
                    continue
                }
                guard suffix == ".jsonl" else { continue }
                do {
                    var state = states[id] ?? AccountState()
                    try load(id, state: &state, now: now)
                    states[id] = state
                } catch {
                    Log.history("history maintenance failed")
                }
            }
        } catch {
            Log.history("history maintenance failed")
        }
    }

    private var directory: URL {
        paths.root.appendingPathComponent("history", isDirectory: true)
    }

    private func sampleURL(_ id: UUID) -> URL {
        directory.appendingPathComponent("\(id.uuidString).jsonl")
    }

    private func ownerURL(_ id: UUID) -> URL {
        directory.appendingPathComponent("\(id.uuidString).owner.json")
    }

    private func ownerName(_ id: UUID) -> String {
        "history/\(id.uuidString).owner.json"
    }

    private func ensureDirectory() throws {
        let fileManager = FileManager.default
        var isDirectory: ObjCBool = false
        if fileManager.fileExists(atPath: directory.path, isDirectory: &isDirectory) {
            guard isDirectory.boolValue else { throw CocoaError(.fileWriteInvalidFileName) }
            _ = try? fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            return
        }
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true,
                                        attributes: [.posixPermissions: 0o700])
        try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
    }

    private func readOwner(_ id: UUID) -> ProviderIdentity? {
        try? paths.read(ProviderIdentity.self, from: ownerName(id))
    }

    private func loadIfNeeded(_ id: UUID, now: Date) throws {
        var state = states[id] ?? AccountState()
        if state.loaded, let at = state.lastLoadedAt, now.timeIntervalSince(at) < maintenanceInterval {
            states[id] = state
            return
        }
        try load(id, state: &state, now: now)
        states[id] = state
    }

    /// Reads the file, drops unreadable and expired lines and rewrites it atomically when needed.
    private func load(_ id: UUID, state: inout AccountState, now: Date) throws {
        state.loaded = true
        state.lastLoadedAt = now
        let url = sampleURL(id)
        guard FileManager.default.fileExists(atPath: url.path) else {
            state.last = nil
            return
        }
        let data = try Data(contentsOf: url)
        let cutoff = now.addingTimeInterval(-retention)
        var kept: [HistorySample] = []
        var dropped = false
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
            guard let sample = HistorySample(line: String(line)) else { dropped = true; continue }
            guard sample.t >= cutoff else { dropped = true; continue }
            kept.append(sample)
        }
        state.last = kept.last
        if dropped {
            let content = kept.map(\.line).joined(separator: "\n") + (kept.isEmpty ? "" : "\n")
            try writeAtomically(Data(content.utf8), to: url)
        }
    }

    private func append(_ sample: HistorySample, to id: UUID) throws {
        try ensureDirectory()
        let url = sampleURL(id)
        let line = Data((sample.line + "\n").utf8)
        if FileManager.default.fileExists(atPath: url.path) {
            // Updating, not writing: the last byte is read back to repair a truncated line.
            let handle = try FileHandle(forUpdating: url)
            defer { try? handle.close() }
            let size = try handle.seekToEnd()
            if size > 0 {
                try handle.seek(toOffset: size - 1)
                if try handle.read(upToCount: 1) != Data([0x0A]) {
                    try handle.seekToEnd()
                    try handle.write(contentsOf: Data([0x0A]))
                }
            }
            try handle.seekToEnd()
            try handle.write(contentsOf: line)
        } else {
            try line.write(to: url, options: [.atomic])
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private func writeAtomically(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: [.atomic])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private func removeFiles(_ id: UUID) throws {
        let fileManager = FileManager.default
        for url in [sampleURL(id), ownerURL(id)] where fileManager.fileExists(atPath: url.path) {
            do { try fileManager.removeItem(at: url) }
            catch let error as CocoaError where error.code == .fileNoSuchFile {}
        }
    }
}
