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
        // An unrepresentable instant becomes 1970: retention then discards the sample.
        self.t = Self.wholeSecond(t) ?? Date(timeIntervalSince1970: 0)
        self.windows = windows.compactMapValues { window in
            guard window.percent.isFinite else { return nil }
            return Window(percent: window.percent, resetsAt: window.resetsAt.flatMap(Self.wholeSecond))
        }
        self.balances = balances.filter { $0.value.isFinite }
    }

    public init(_ usage: AccountUsage) {
        var windows: [String: Window] = [:]
        for window in usage.windows where window.percent.isFinite {
            // A repeated key keeps the last value.
            windows[window.id] = Window(percent: window.percent, resetsAt: window.resetsAt.flatMap(Self.wholeSecond))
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
              let rawT = object["t"] as? NSNumber,
              Self.wholeSecond(Date(timeIntervalSince1970: rawT.doubleValue)) != nil else { return nil }
        var windows: [String: Window] = [:]
        if let rawWindows = object["w"] as? [String: Any] {
            for (key, value) in rawWindows {
                guard let array = value as? [Any], let first = array.first as? NSNumber else { continue }
                let percent = first.doubleValue
                guard percent.isFinite else { continue }
                var resetsAt: Date?
                if array.count > 1, let second = array[1] as? NSNumber {
                    resetsAt = Date(timeIntervalSince1970: second.doubleValue)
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

    /// `nil` when the date cannot be written as whole seconds (the integer conversion would trap).
    private static func wholeSecond(_ date: Date) -> Date? {
        let seconds = date.timeIntervalSince1970.rounded(.down)
        guard seconds.isFinite, abs(seconds) < 1e11 else { return nil }
        return Date(timeIntervalSince1970: seconds)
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
        var last: HistorySample?
    }

    private enum Owner {
        case none, known(ProviderIdentity), unreadable
    }

    private let paths: AppPaths
    private let retention: TimeInterval
    private let heartbeat: TimeInterval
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
            let changed = try reconcileOwner(id, incoming: usage.providerIdentity.hashed)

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

    /// Purges the history when the persisted owner differs from an identity that is already hashed,
    /// even if the refresh that revealed it returned no quota. Returns `true` when something was removed.
    @discardableResult public func checkOwner(_ account: UUID, hashedIdentity: ProviderIdentity) -> Bool {
        lock.lock(); defer { lock.unlock() }
        do {
            try ensureDirectory()
            return try reconcileOwner(account, incoming: hashedIdentity)
        } catch {
            Log.history("history owner check failed")
            return false
        }
    }

    /// Sets the history aside while a credential is being replaced: it is neither read nor extended.
    public func stage(_ account: UUID) throws {
        lock.lock(); defer { lock.unlock() }
        let fileManager = FileManager.default
        states[account] = nil
        var moved: [(live: URL, staged: URL)] = []
        do {
            for url in [sampleURL(account), ownerURL(account)] {
                let staged = url.appendingPathExtension(Self.stagedExtension)
                if fileManager.fileExists(atPath: staged.path) { try fileManager.removeItem(at: staged) }
                guard fileManager.fileExists(atPath: url.path) else { continue }
                try fileManager.moveItem(at: url, to: staged)
                moved.append((url, staged))
                // A rename keeps the date of the last sample: maintenance measures the age of the stage.
                try fileManager.setAttributes([.modificationDate: Date()], ofItemAtPath: staged.path)
            }
        } catch {
            // The credential stays as it was: so does its history.
            for pair in moved { try? fileManager.moveItem(at: pair.staged, to: pair.live) }
            throw error
        }
    }

    /// Puts a staged history back after the credential change was rolled back.
    public func restoreStaged(_ account: UUID) {
        lock.lock(); defer { lock.unlock() }
        let fileManager = FileManager.default
        do {
            for url in [sampleURL(account), ownerURL(account)] {
                let staged = url.appendingPathExtension(Self.stagedExtension)
                guard fileManager.fileExists(atPath: staged.path) else { continue }
                if fileManager.fileExists(atPath: url.path) { try fileManager.removeItem(at: url) }
                try fileManager.moveItem(at: staged, to: url)
            }
            states[account] = nil
        } catch {
            Log.history("history restore failed")
        }
    }

    /// Deletes a staged history once the credential change is committed.
    public func discardStaged(_ account: UUID) {
        lock.lock(); defer { lock.unlock() }
        for url in [sampleURL(account), ownerURL(account)] {
            try? FileManager.default.removeItem(at: url.appendingPathExtension(Self.stagedExtension))
        }
    }

    public func samples(for account: UUID, since: Date) -> [HistorySample] {
        // Only the read holds the lock: decoding a month of samples must not block a record.
        lock.lock()
        let read = try? Data(contentsOf: sampleURL(account))
        lock.unlock()
        guard let data = read else { return [] }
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
        let fileManager = FileManager.default
        let urls: [URL]
        lock.lock()
        do {
            try ensureDirectory()
            urls = try fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        } catch {
            lock.unlock()
            Log.history("history maintenance failed")
            return
        }
        lock.unlock()
        // Every file found for an account, whatever the spelling of the UUID in its name.
        var found: [UUID: [URL]] = [:]
        for url in urls {
            let name = url.lastPathComponent
            guard name.count > 36, let id = UUID(uuidString: String(name.prefix(36))),
                  [".jsonl", ".owner.json"].contains(String(name.dropFirst(36))) else { continue }
            found[id, default: []].append(url)
        }
        // One file per lock hold: a record on the main thread waits for one file at most.
        for url in urls {
            lock.lock(); defer { lock.unlock() }
            do {
                let name = url.lastPathComponent
                guard name.count > 36, let id = UUID(uuidString: String(name.prefix(36))) else { continue }
                let suffix = String(name.dropFirst(36))
                if suffix.hasSuffix("." + Self.stagedExtension) {
                    // Left behind by a crash during a credential change; a running change is recent.
                    let modified = (try? fileManager.attributesOfItem(atPath: url.path)[.modificationDate]) as? Date
                    if now.timeIntervalSince(modified ?? .distantPast) > 3600 { try? fileManager.removeItem(at: url) }
                    continue
                }
                guard suffix == ".jsonl" || suffix == ".owner.json" else { continue }
                if !accounts.contains(id) {
                    // An account added after the caller listed its accounts has a recent file: leave it
                    // to the next run rather than delete a history that just started.
                    // Decided per account and at the moment of deletion, under the lock: samples never
                    // outlive the owner file that says whose they are, and a record that just ran counts.
                    let files = (found[id] ?? []) + [sampleURL(id), ownerURL(id)]
                    let recent = files.contains { file in
                        let modified = (try? fileManager.attributesOfItem(atPath: file.path)[.modificationDate]) as? Date
                        return modified.map { now.timeIntervalSince($0) <= 3600 } ?? false
                    }
                    guard !recent else { continue }
                    // Samples first: if a deletion fails or the app quits in between, no sample is left
                    // without the owner file that says whose it is.
                    let ordered = files.filter { $0.pathExtension == "jsonl" } + files.filter { $0.pathExtension != "jsonl" }
                    for file in ordered where fileManager.fileExists(atPath: file.path) { try fileManager.removeItem(at: file) }
                    states[id] = nil
                    continue
                }
                guard suffix == ".jsonl", fileManager.fileExists(atPath: url.path) else { continue }
                var state = states[id] ?? AccountState()
                try load(id, state: &state, now: now)
                states[id] = state
            } catch {
                Log.history("history maintenance failed")
            }
        }
    }

    private static let stagedExtension = "staged"

    private var directory: URL {
        paths.root.appendingPathComponent("history", isDirectory: true)
    }

    private func sampleURL(_ id: UUID) -> URL {
        directory.appendingPathComponent("\(id.uuidString).jsonl")
    }

    private func ownerURL(_ id: UUID) -> URL {
        directory.appendingPathComponent("\(id.uuidString).owner.json")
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

    private func readOwner(_ id: UUID) throws -> Owner {
        let url = ownerURL(id)
        guard FileManager.default.fileExists(atPath: url.path) else { return .none }
        // A file that cannot be opened is not a corrupt one: on a locked Mac a protected file
        // refuses to open, and its history must survive until it opens again.
        let data = try Data(contentsOf: url)
        guard let owner = try? JSONDecoder().decode(ProviderIdentity.self, from: data) else { return .unreadable }
        let protection = (try? FileManager.default.attributesOfItem(atPath: url.path)[.protectionKey]) as? FileProtectionType
        // Written by an earlier version with a class that locks with the screen: rewrite it.
        if protection == .completeUnlessOpen || protection == .complete { try? writeOwner(owner, for: id) }
        return .known(owner)
    }

    /// Readable while the Mac is locked, like the samples: refreshes go on behind a locked screen.
    private func writeOwner(_ owner: ProviderIdentity, for id: UUID) throws {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let url = ownerURL(id)
        try encoder.encode(owner).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    /// Returns `true` when the history was purged: it belonged to someone else, or its owner
    /// file can no longer be read and the samples cannot be attributed to anyone.
    private func reconcileOwner(_ id: UUID, incoming: ProviderIdentity) throws -> Bool {
        var purged = false
        var stored: ProviderIdentity?
        switch try readOwner(id) {
        case .none: break
        case .unreadable: purged = true
        case .known(let owner):
            if owner.compare(to: incoming) == .different { purged = true } else { stored = owner }
        }
        if purged {
            try removeFiles(id)
            states[id] = AccountState()
        }
        guard incoming != ProviderIdentity() else { return purged }
        // After a purge only the incoming identity is kept: never an identifier of the previous owner.
        let next = stored.map { $0.compare(to: incoming) == .same ? $0.merging(incoming) : $0 } ?? incoming
        if next != stored { try writeOwner(next, for: id) }
        return purged
    }

    /// Retention is re-applied daily by `maintain`; here the file is only read on first access.
    private func loadIfNeeded(_ id: UUID, now: Date) throws {
        var state = states[id] ?? AccountState()
        guard !state.loaded else { return }
        try load(id, state: &state, now: now)
        states[id] = state
    }

    /// Reads the file, drops unreadable and expired lines and rewrites it atomically when needed.
    private func load(_ id: UUID, state: inout AccountState, now: Date) throws {
        state.loaded = true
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
