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

    // JSONSerialization also bridges booleans to NSNumber. Keep genuine numeric 0 and 1.
    private static func jsonNumber(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.isFinite else { return nil }
        return number.doubleValue
    }

    public init?(line: String) {
        guard let data = line.data(using: .utf8),
              let parsed = try? JSONSerialization.jsonObject(with: data),
              let object = parsed as? [String: Any],
              let rawT = Self.jsonNumber(object["t"]),
              Self.wholeSecond(Date(timeIntervalSince1970: rawT)) != nil else { return nil }
        var windows: [String: Window] = [:]
        if let rawWindows = object["w"] as? [String: Any] {
            for (key, value) in rawWindows {
                guard let array = value as? [Any], let percent = Self.jsonNumber(array.first) else { continue }
                var resetsAt: Date?
                if array.count > 1, let second = Self.jsonNumber(array[1]) {
                    resetsAt = Date(timeIntervalSince1970: second)
                }
                windows[key] = Window(percent: percent, resetsAt: resetsAt)
            }
        }
        var balances: [String: Double] = [:]
        if let rawBalances = object["b"] as? [String: Any] {
            for (key, value) in rawBalances {
                balances[key] = Self.jsonNumber(value)
            }
        }
        self.init(t: Date(timeIntervalSince1970: rawT), windows: windows, balances: balances)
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

/// Appends history samples to `history/<UUID>.jsonl`, keeps the hashed owner identity and
/// archives the samples of a previous owner under `history/archive/`.
/// Synchronous by design: the app calls it from the main thread in decision order.
public final class HistoryStore: @unchecked Sendable {
    private struct AccountState {
        var loaded = false
        var last: HistorySample?
    }

    private enum Owner {
        case none, known(ProviderIdentity), unreadable
    }

    /// The tail read at first use only needs to contain the last sample: this holds many refreshes.
    private static let tailByteCount = 64 * 1024
    private static let stagedExtension = "staged"

    private let paths: AppPaths
    private let retention: TimeInterval
    private let heartbeat: TimeInterval
    private let lock = NSLock()
    private var states: [UUID: AccountState] = [:]

    public init(paths: AppPaths, retention: TimeInterval = 730 * 86400, heartbeat: TimeInterval = 900) {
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

            // Retention is only applied by `maintain`, never here: at first use only the end of
            // the file is read, and a file with expired or unreadable lines is never rewritten.
            try loadIfNeeded(id)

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

    /// Archives the history when the persisted owner differs from an identity that is already
    /// hashed, even if the refresh that revealed it returned no quota. Returns `true` when the
    /// displayed history changed (the samples were archived).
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

    /// Moves the samples and the owner file of an account aside under `history/archive/`.
    /// Nothing is archived when there are no samples: the owner file is simply removed.
    public func archive(_ account: UUID) throws {
        lock.lock(); defer { lock.unlock() }
        try ensureDirectory()
        try archiveFiles(account)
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
        // Only the read holds the lock: decoding a range of samples must not block a record.
        lock.lock()
        let read = try? Data(contentsOf: sampleURL(account), options: .mappedIfSafe)
        lock.unlock()
        guard let data = read, !data.isEmpty else { return [] }
        // The file is chronological: binary-search the first line to decode instead of reading
        // all of it. `distantPast` asks for everything.
        let begin = since == .distantPast ? data.startIndex : Self.offset(ofFirstSampleSince: since, in: data)
        guard begin < data.endIndex else { return [] }
        var result: [HistorySample] = []
        var start = begin
        while start < data.endIndex {
            let end = Self.lineEnd(at: start, in: data)
            if let sample = HistorySample(line: String(decoding: data[start..<end], as: UTF8.self)),
               sample.t >= since {
                result.append(sample)
            }
            start = end + 1
        }
        return result.sorted { $0.t < $1.t }
    }

    public func remove(_ account: UUID) throws {
        lock.lock(); defer { lock.unlock() }
        try removeFiles(account)
        try removeArchives(account)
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
        let cutoff = now.addingTimeInterval(-retention)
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
                let data = try Data(contentsOf: url, options: .mappedIfSafe)
                let offset = Self.offset(ofFirstSampleSince: cutoff, in: data)
                if offset > 0 {
                    // Drop the expired prefix atomically; every remaining byte is kept as is.
                    try writeAtomically(Data(data[offset...]), to: url)
                }
                // The last sample is unchanged by dropping a prefix, unless nothing is left.
                if offset >= data.count { states[id] = nil }
            } catch {
                Log.history("history maintenance failed")
            }
        }
        maintainArchives(keeping: accounts, now: now)
    }

    // MARK: - Reading a range

    /// Byte offset of the first decodable line whose `t` is at or after `date`, or `data.count`
    /// when there is none. Relies on the file being chronological; unreadable lines are skipped.
    static func offset(ofFirstSampleSince date: Date, in data: Data) -> Int {
        var low = data.startIndex
        var high = data.endIndex
        var answer = data.endIndex
        while low < high {
            let mid = low + (high - low) / 2
            guard let found = firstDecodableLine(atOrAfter: mid, in: data) else {
                high = mid
                continue
            }
            if found.sample.t >= date {
                answer = found.start
                high = mid
            } else {
                low = found.end + 1
            }
        }
        return answer
    }

    private static func firstDecodableLine(atOrAfter position: Int, in data: Data)
        -> (start: Int, end: Int, sample: HistorySample)? {
        var start = lineStart(atOrAfter: position, in: data)
        while start < data.endIndex {
            let end = lineEnd(at: start, in: data)
            if let sample = HistorySample(line: String(decoding: data[start..<end], as: UTF8.self)) {
                return (start, end, sample)
            }
            start = end + 1
        }
        return nil
    }

    /// The start of the line containing `position`, or of the next line when `position` is in
    /// the middle of one (as the binary search asks).
    private static func lineStart(atOrAfter position: Int, in data: Data) -> Int {
        guard position > data.startIndex else { return data.startIndex }
        guard position < data.endIndex else { return data.endIndex }
        if data[position - 1] == 0x0A { return position }
        var index = position
        while index < data.endIndex, data[index] != 0x0A { index += 1 }
        return index < data.endIndex ? index + 1 : data.endIndex
    }

    private static func lineEnd(at start: Int, in data: Data) -> Int {
        var index = start
        while index < data.endIndex, data[index] != 0x0A { index += 1 }
        return index
    }

    private static func lastDecodableSample(in data: Data) -> HistorySample? {
        var last: HistorySample?
        var start = data.startIndex
        while start < data.endIndex {
            let end = lineEnd(at: start, in: data)
            if let sample = HistorySample(line: String(decoding: data[start..<end], as: UTF8.self)) {
                last = sample
            }
            start = end + 1
        }
        return last
    }

    // MARK: - Files

    private var directory: URL {
        paths.root.appendingPathComponent("history", isDirectory: true)
    }

    private var archiveDirectory: URL {
        directory.appendingPathComponent("archive", isDirectory: true)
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

    private func ensureArchiveDirectory() throws {
        try ensureDirectory()
        let fileManager = FileManager.default
        var isDirectory: ObjCBool = false
        if fileManager.fileExists(atPath: archiveDirectory.path, isDirectory: &isDirectory) {
            guard isDirectory.boolValue else { throw CocoaError(.fileWriteInvalidFileName) }
            _ = try? fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: archiveDirectory.path)
            return
        }
        try fileManager.createDirectory(at: archiveDirectory, withIntermediateDirectories: true,
                                        attributes: [.posixPermissions: 0o700])
        try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: archiveDirectory.path)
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

    /// Returns `true` when the history was archived: it belonged to someone else, or its owner
    /// file can no longer be read and the samples cannot be attributed to anyone.
    private func reconcileOwner(_ id: UUID, incoming: ProviderIdentity) throws -> Bool {
        var archived = false
        var stored: ProviderIdentity?
        switch try readOwner(id) {
        case .none: break
        case .unreadable:
            try archiveFiles(id)
            archived = true
        case .known(let owner):
            if owner.compare(to: incoming) == .different {
                try archiveFiles(id)
                archived = true
            } else {
                stored = owner
            }
        }
        guard incoming != ProviderIdentity() else { return archived }
        // After an archive only the incoming identity is kept: never an identifier of the previous owner.
        let next = stored.map { $0.compare(to: incoming) == .same ? $0.merging(incoming) : $0 } ?? incoming
        if next != stored { try writeOwner(next, for: id) }
        return archived
    }

    /// Moves the two files of an account under `history/archive/`, in one directory entry pair.
    /// Nothing is archived without samples: the owner file alone is simply removed.
    private func archiveFiles(_ id: UUID) throws {
        states[id] = nil
        let fileManager = FileManager.default
        let sample = sampleURL(id)
        let owner = ownerURL(id)
        guard fileManager.fileExists(atPath: sample.path) else {
            if fileManager.fileExists(atPath: owner.path) { try fileManager.removeItem(at: owner) }
            return
        }
        let attributes = try fileManager.attributesOfItem(atPath: sample.path)
        let size = (attributes[.size] as? NSNumber)?.intValue ?? 0
        guard size > 0 else {
            if fileManager.fileExists(atPath: owner.path) { try fileManager.removeItem(at: owner) }
            return
        }
        try ensureArchiveDirectory()
        // Two archives in the same second must not overwrite each other: bump the timestamp.
        var seconds = Int64(Date().timeIntervalSince1970)
        func destination(_ suffix: String) -> URL {
            archiveDirectory.appendingPathComponent("\(id.uuidString)-\(seconds)\(suffix)")
        }
        while fileManager.fileExists(atPath: destination(".jsonl").path)
            || fileManager.fileExists(atPath: destination(".owner.json").path) {
            seconds += 1
        }
        let sampleDestination = destination(".jsonl")
        let ownerDestination = destination(".owner.json")
        try fileManager.moveItem(at: sample, to: sampleDestination)
        if fileManager.fileExists(atPath: owner.path) {
            try fileManager.moveItem(at: owner, to: ownerDestination)
        }
    }

    /// The account UUID at the start of an archive file name (`<UUID>-<seconds>.jsonl`).
    private static func archiveAccount(of url: URL) -> UUID? {
        let name = url.lastPathComponent
        guard name.count > 37, let id = UUID(uuidString: String(name.prefix(36))) else { return nil }
        let separator = name.index(name.startIndex, offsetBy: 36)
        guard name[separator] == "-" else { return nil }
        let rest = name[name.index(after: separator)...]
        let stem: Substring
        if rest.hasSuffix(".owner.json") { stem = rest.dropLast(".owner.json".count) }
        else if rest.hasSuffix(".jsonl") { stem = rest.dropLast(".jsonl".count) }
        else { return nil }
        guard !stem.isEmpty, stem.allSatisfy({ $0.isNumber }) else { return nil }
        return id
    }

    /// At first use only the tail is read to find the last sample; the file is never decoded whole.
    private func loadIfNeeded(_ id: UUID) throws {
        var state = states[id] ?? AccountState()
        guard !state.loaded else { return }
        state.loaded = true
        state.last = try readLastSample(id)
        states[id] = state
    }

    private func readLastSample(_ id: UUID) throws -> HistorySample? {
        let url = sampleURL(id)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let size = try handle.seekToEnd()
        let length = min(size, UInt64(Self.tailByteCount))
        try handle.seek(toOffset: size - length)
        guard let data = try handle.readToEnd(), !data.isEmpty else { return nil }
        return Self.lastDecodableSample(in: data)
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
        let live = [sampleURL(id), ownerURL(id)]
        let staged = live.map { $0.appendingPathExtension(Self.stagedExtension) }
        for url in live + staged where fileManager.fileExists(atPath: url.path) {
            do { try fileManager.removeItem(at: url) }
            catch let error as CocoaError where error.code == .fileNoSuchFile {}
        }
    }

    private func removeArchives(_ id: UUID) throws {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: archiveDirectory.path) else { return }
        for url in try fileManager.contentsOfDirectory(at: archiveDirectory, includingPropertiesForKeys: nil)
        where Self.archiveAccount(of: url) == id {
            do { try fileManager.removeItem(at: url) }
            catch let error as CocoaError where error.code == .fileNoSuchFile {}
        }
    }

    /// Archive files follow the same rules as live samples: an absent account loses its archive
    /// once nothing changed for an hour, and any file older than the retention is removed.
    private func maintainArchives(keeping accounts: Set<UUID>, now: Date) {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: archiveDirectory.path) else { return }
        let urls: [URL]
        lock.lock()
        do {
            urls = try fileManager.contentsOfDirectory(at: archiveDirectory, includingPropertiesForKeys: nil)
        } catch {
            lock.unlock()
            Log.history("history maintenance failed")
            return
        }
        lock.unlock()
        let files = urls.compactMap { url -> (url: URL, account: UUID, modified: Date?)? in
            guard let account = Self.archiveAccount(of: url) else { return nil }
            let modified = (try? fileManager.attributesOfItem(atPath: url.path)[.modificationDate]) as? Date
            return (url, account, modified)
        }
        // An account missing from the caller's list may have just been added: as for orphans,
        // leave its archive alone while one of its files changed less than an hour ago.
        var recent: Set<UUID> = []
        for file in files {
            if let modified = file.modified, now.timeIntervalSince(modified) <= 3600 { recent.insert(file.account) }
        }
        for file in files {
            lock.lock(); defer { lock.unlock() }
            guard fileManager.fileExists(atPath: file.url.path) else { continue }
            if let modified = file.modified, now.timeIntervalSince(modified) > retention {
                try? fileManager.removeItem(at: file.url)
            } else if !accounts.contains(file.account), !recent.contains(file.account) {
                try? fileManager.removeItem(at: file.url)
            }
        }
    }
}
