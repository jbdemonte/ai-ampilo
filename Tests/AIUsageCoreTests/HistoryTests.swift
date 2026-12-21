import Foundation
import Testing
@testable import AIUsageCore

private func temporaryPaths() throws -> AppPaths {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("AIUsageHistoryTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return AppPaths(root: url)
}

private func cleanup(_ paths: AppPaths) {
    try? FileManager.default.removeItem(at: paths.root)
}

private func makeUsage(_ account: UUID, at t: Date, percent: Double, resetsAt: Date? = nil,
                       windows: Bool = true, identity: ProviderIdentity = .init(),
                       balances: [Balance]? = nil) -> AccountUsage {
    AccountUsage(accountId: account,
                 windows: windows ? [UsageWindow(id: "q", label: "Q", percent: percent, resetsAt: resetsAt)] : [],
                 fetchedAt: t, source: "test", providerIdentity: identity, balances: balances)
}

private func storedLines(_ paths: AppPaths, account: UUID) -> [String] {
    guard let data = try? Data(contentsOf: paths.file("history/\(account.uuidString).jsonl")) else { return [] }
    return String(decoding: data, as: UTF8.self).split(separator: "\n").map(String.init)
}

private func permissions(_ url: URL) throws -> Int {
    let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
    return (attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0
}

private func writeText(_ text: String, to url: URL) throws {
    try Data(text.utf8).write(to: url)
}

private func historyDirectory(_ paths: AppPaths) -> URL {
    paths.root.appendingPathComponent("history", isDirectory: true)
}

private func archiveDirectory(_ paths: AppPaths) -> URL {
    historyDirectory(paths).appendingPathComponent("archive", isDirectory: true)
}

private func sampleURL(_ paths: AppPaths, account: UUID) -> URL {
    historyDirectory(paths).appendingPathComponent("\(account.uuidString).jsonl")
}

private func ownerURL(_ paths: AppPaths, account: UUID) -> URL {
    historyDirectory(paths).appendingPathComponent("\(account.uuidString).owner.json")
}

/// Archive files are named `<UUID>-<seconds>.jsonl` (and `.owner.json`).
private func archiveFiles(_ paths: AppPaths, account: UUID) -> [URL] {
    let directory = archiveDirectory(paths)
    guard let urls = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return [] }
    let prefix = account.uuidString + "-"
    return urls.filter { $0.lastPathComponent.hasPrefix(prefix) }
        .sorted { $0.lastPathComponent < $1.lastPathComponent }
}

private func createHistoryDirectory(_ paths: AppPaths) throws {
    try FileManager.default.createDirectory(at: historyDirectory(paths), withIntermediateDirectories: true,
                                            attributes: [.posixPermissions: 0o700])
}

private let testTime = Date(timeIntervalSince1970: 1_765_272_000)

@Suite struct CreditHistoryTests {
    let account = UUID()
    let key = "balance:credits:EUR"

    private func reading(_ seconds: TimeInterval, _ credits: SubscriptionCredits?, windows: Bool = true) -> AccountUsage {
        var usage = makeUsage(account, at: testTime.addingTimeInterval(seconds), percent: 42, windows: windows)
        usage.subscriptionCredits = credits
        return usage
    }

    @Test func oldAndNewJSONLKeepSeparateUnits() throws {
        let legacy = try #require(HistorySample(line: #"{"t":1765272000,"w":{"q":[42,null]},"b":{"USD":8.0}}"#))
        let eur = HistorySample(reading(60, .money(.init(currency: "EUR", amount: 0))))
        let usd = HistorySample(reading(120, .money(.init(currency: "USD", amount: 8))))
        let count = HistorySample(reading(180, .count(Decimal(125) / 10), windows: false))
        #expect(eur.windows == legacy.windows)
        #expect(eur.balances == ["credits:EUR": 0])
        #expect(usd.balances == ["credits:USD": 8])
        #expect(count.balances == ["credits:count": 12.5])
        #expect(count.windows.isEmpty)
        let samples = [legacy, eur, usd, count]
        for sample in samples { #expect(HistorySample(line: sample.line) == sample) }
        #expect(HistoryMath.keys(in: samples, range: .h1, now: count.t) ==
                ["q", "balance:USD", key, "balance:credits:USD", "balance:credits:count"])
        #expect(HistoryMath.summary(samples, key: key, range: .h1, now: count.t).consumed == 0)
        for credits: SubscriptionCredits? in [nil, .unlimited, .count(.nan), .money(.init(currency: "EUR", amount: .nan))] {
            #expect(HistorySample(reading(0, credits)).balances.isEmpty)
        }
    }

    @Test func changesAloneAreRecordedAndClearedWithTheAccount() throws {
        let paths = try temporaryPaths(); defer { cleanup(paths) }
        let history = HistoryStore(paths: paths)
        #expect(history.record(reading(0, nil)))
        #expect(history.record(reading(60, .count(250))))
        #expect(!history.record(reading(120, .count(250))))
        #expect(history.record(reading(180, .count(240))))
        #expect(history.record(reading(1080, .count(240))))
        #expect(history.record(reading(1140, .count(0), windows: false)))
        #expect(!history.record(reading(1200, .unlimited, windows: false)))
        let samples = history.samples(for: account, since: .distantPast)
        #expect(samples.count == 5)
        #expect(samples.compactMap { $0.balances["credits:count"] } == [250, 240, 240, 0])
        try history.removeAll()
        #expect(history.samples(for: account, since: .distantPast).isEmpty)
        #expect(history.record(reading(1260, .count(0), windows: false)))
        #expect(history.samples(for: account, since: .distantPast).count == 1)
    }

    @Test func dropsCountButTopUpsAndGapsDoNot() {
        let values: [(TimeInterval, Decimal)] = [(0, 12.5), (300, 10), (600, 15), (3600, 2), (3900, 1)]
        let samples = values.map { HistorySample(reading($0.0, .money(.init(currency: "EUR", amount: $0.1)))) }
        let first = HistoryMath.remaining(samples, key: key, range: .h24, now: testTime)
        #expect(first == [HistoryPoint(t: testTime, value: 12.5, segment: 0)])
        let afterTopUp = HistoryMath.summary(samples, key: key, range: .h24, now: samples[2].t)
        #expect(afterTopUp.current == 15)
        #expect(afterTopUp.consumed == 2.5)
        #expect(afterTopUp.ratePerHour == 15)
        let now = samples[4].t
        let remaining = HistoryMath.remaining(samples, key: key, range: .h24, now: now)
        #expect(remaining.map(\.value) == [12.5, 10, 15, 2, 1])
        #expect(remaining.map(\.segment) == [0, 0, 0, 1, 1])
        #expect(HistoryMath.scaled(remaining, to: 100).map(\.value).max() == 100)
        let pace = HistoryMath.pace(samples, key: key, range: .h24, now: now)
        #expect(pace.map(\.value).reduce(0, +) == 3.5)
        let cumulative = HistoryMath.cumulative(samples, key: key, range: .h24, now: now)
        #expect(cumulative.map(\.t) == samples.map(\.t))
        #expect(cumulative.map(\.value) == [0, 2.5, 2.5, 2.5, 3.5])
        #expect(cumulative.map(\.segment) == [0, 0, 0, 1, 1])
        #expect(HistoryMath.scaled(cumulative, to: 42).last?.value == 42)
        // A drop across the left edge of the range still uses the previous reading.
        let hour = HistoryMath.cumulative(samples, key: key, range: .h1, now: now)
        #expect(hour.first?.value == 2.5)
    }
}

@Suite struct HistorySampleAndStoreTests {
    @Test func booleansAreNotHistoryNumbers() {
        #expect(HistorySample(line: #"{"t":true}"#) == nil)
        let sample = HistorySample(line: #"{"t":1,"w":{"bad":[false],"q":[1,true]},"b":{"USD":true,"EUR":0}}"#)
        #expect(sample?.windows == ["q": .init(percent: 1)])
        #expect(sample?.balances == ["EUR": 0])
    }

    @Test func removingAccountAlsoDeletesAbandonedStage() throws {
        let paths = try temporaryPaths(); defer { cleanup(paths) }
        let account = UUID()
        let store = HistoryStore(paths: paths)
        #expect(store.record(makeUsage(account, at: testTime, percent: 20, identity: .init(accountId: "owner"))))
        try store.stage(account)
        try HistoryStore(paths: paths).remove(account)
        #expect(try FileManager.default.contentsOfDirectory(atPath: historyDirectory(paths).path).isEmpty)
    }

    @Test func sampleRoundTripsWithOnlyExpectedKeys() throws {
        let sample = HistorySample(t: testTime.addingTimeInterval(0.75), windows: [
            "b": .init(percent: 54.5, resetsAt: testTime.addingTimeInterval(18_000.25)),
            "a": .init(percent: 11)
        ], balances: ["USD": -12.34])
        #expect(sample.t == testTime)
        #expect(sample.windows["b"]?.resetsAt == testTime.addingTimeInterval(18_000))
        #expect(HistorySample(line: sample.line) == sample)
        let parsed = try JSONSerialization.jsonObject(with: Data(sample.line.utf8))
        let object = try #require(parsed as? [String: Any])
        #expect(Set(object.keys) == ["t", "w", "b"])
    }

    @Test func emptyAndMissingBalancesHaveNoBalanceKey() {
        let windowsOnly = HistorySample(t: testTime, windows: ["q": .init(percent: 20)])
        #expect(!windowsOnly.line.contains("\"b\""))
        let parsed = HistorySample(line: windowsOnly.line)
        #expect(parsed?.balances.isEmpty == true)
        let usage = makeUsage(UUID(), at: testTime, percent: 20, balances: [])
        #expect(HistorySample(usage).line.contains("\"b\"") == false)
        #expect(HistorySample(usage).balances.isEmpty)
        #expect(HistorySample(line: "not json") == nil)
        #expect(HistorySample(line: #"{"t":1,"w":{"q":[null,null]}}"#)?.windows.isEmpty == true)
        #expect(HistorySample(t: testTime, windows: ["bad": .init(percent: .infinity)]).windows.isEmpty)
    }

    @Test func recordWritesFilesWithExpectedPermissions() throws {
        let paths = try temporaryPaths(); defer { cleanup(paths) }
        let account = UUID()
        let store = HistoryStore(paths: paths)
        let identity = ProviderIdentity(accountId: "owner")
        #expect(store.record(makeUsage(account, at: testTime, percent: 20,
                                       resetsAt: testTime.addingTimeInterval(3600), identity: identity),
                             now: testTime))
        #expect(store.record(makeUsage(account, at: testTime.addingTimeInterval(300), percent: 30, identity: identity),
                             now: testTime.addingTimeInterval(300)))
        #expect(storedLines(paths, account: account).count == 2)
        #expect(try permissions(historyDirectory(paths)) == 0o700)
        #expect(try permissions(sampleURL(paths, account: account)) == 0o600)
        #expect(try permissions(ownerURL(paths, account: account)) == 0o600)
    }

    @Test func heartbeatDeduplicationSurvivesRestart() throws {
        let paths = try temporaryPaths(); defer { cleanup(paths) }
        let account = UUID()
        let store = HistoryStore(paths: paths)
        #expect(store.record(makeUsage(account, at: testTime, percent: 10), now: testTime))
        #expect(!store.record(makeUsage(account, at: testTime.addingTimeInterval(899), percent: 10),
                              now: testTime.addingTimeInterval(899)))
        #expect(store.record(makeUsage(account, at: testTime.addingTimeInterval(900), percent: 10),
                             now: testTime.addingTimeInterval(900)))
        #expect(store.record(makeUsage(account, at: testTime.addingTimeInterval(1200), percent: 20),
                             now: testTime.addingTimeInterval(1200)))
        #expect(storedLines(paths, account: account).count == 3)
        let restarted = HistoryStore(paths: paths)
        #expect(!restarted.record(makeUsage(account, at: testTime.addingTimeInterval(1500), percent: 20),
                                  now: testTime.addingTimeInterval(1500)))
        #expect(storedLines(paths, account: account).count == 3)
    }

    @Test func olderOrEmptySamplesAreIgnored() throws {
        let paths = try temporaryPaths(); defer { cleanup(paths) }
        let account = UUID()
        let store = HistoryStore(paths: paths)
        #expect(store.record(makeUsage(account, at: testTime, percent: 10), now: testTime))
        #expect(!store.record(makeUsage(account, at: testTime, percent: 20), now: testTime))
        #expect(!store.record(makeUsage(account, at: testTime.addingTimeInterval(-300), percent: 30), now: testTime))
        #expect(!store.record(makeUsage(account, at: testTime.addingTimeInterval(300), percent: 0, windows: false),
                              now: testTime.addingTimeInterval(300)))
        #expect(storedLines(paths, account: account).count == 1)
    }

    @Test func unreadableAndTruncatedLinesAreKeptAndSkipped() throws {
        let paths = try temporaryPaths(); defer { cleanup(paths) }
        let account = UUID()
        try createHistoryDirectory(paths)
        let first = HistorySample(t: testTime, windows: ["q": .init(percent: 10)])
        let second = HistorySample(t: testTime.addingTimeInterval(300), windows: ["q": .init(percent: 20)])
        let url = sampleURL(paths, account: account)
        try writeText(first.line + "\nnot json\n" + second.line + "\n", to: url)
        let store = HistoryStore(paths: paths)
        // Recording appends: the unreadable line is ignored on read, not removed from the file.
        #expect(store.record(makeUsage(account, at: testTime.addingTimeInterval(600), percent: 30),
                             now: testTime.addingTimeInterval(600)))
        let lines = storedLines(paths, account: account)
        #expect(lines.count == 4)
        #expect(lines[1] == "not json")
        #expect(lines.compactMap { HistorySample(line: $0) }.count == 3)
        #expect(store.samples(for: account, since: .distantPast).count == 3)

        let truncatedPaths = try temporaryPaths(); defer { cleanup(truncatedPaths) }
        let truncatedAccount = UUID()
        try createHistoryDirectory(truncatedPaths)
        try writeText(first.line + "\n" + #"{"t":123,"w":"#, to: sampleURL(truncatedPaths, account: truncatedAccount))
        let truncatedStore = HistoryStore(paths: truncatedPaths)
        #expect(truncatedStore.record(makeUsage(truncatedAccount, at: testTime.addingTimeInterval(600), percent: 30),
                                      now: testTime.addingTimeInterval(600)))
        let truncatedLines = storedLines(truncatedPaths, account: truncatedAccount)
        #expect(truncatedLines.count == 3)
        #expect(truncatedLines[1] == #"{"t":123,"w":"#)
        #expect(truncatedLines.compactMap { HistorySample(line: $0) }.count == 2)
        #expect(truncatedStore.samples(for: truncatedAccount, since: .distantPast).map { $0.windows["q"]?.percent } == [10, 30])
    }

    @Test func samplesSinceMatchesFilteringTheWholeFile() throws {
        let paths = try temporaryPaths(); defer { cleanup(paths) }
        let account = UUID()
        try createHistoryDirectory(paths)
        let samples = (0..<5).map {
            HistorySample(t: testTime.addingTimeInterval(Double($0) * 300),
                          windows: ["q": .init(percent: Double($0) * 10)])
        }
        var lines = samples.map(\.line)
        lines.insert("not json", at: 2)
        try writeText(lines.joined(separator: "\n") + "\n", to: sampleURL(paths, account: account))
        let store = HistoryStore(paths: paths)
        let all = store.samples(for: account, since: .distantPast)
        #expect(all == samples)

        let dates: [Date] = [
            .distantPast,                              // no search, everything
            testTime.addingTimeInterval(-3600),        // before the first sample
            testTime.addingTimeInterval(450),          // between two samples
            testTime.addingTimeInterval(600),          // equal to a sample
            testTime.addingTimeInterval(3600)          // after the last sample
        ]
        for since in dates {
            let expected = all.filter { $0.t >= since }
            #expect(store.samples(for: account, since: since) == expected)
        }

        // A single-line file, with and without its trailing newline.
        let single = UUID(), unterminated = UUID()
        try writeText(samples[0].line + "\n", to: sampleURL(paths, account: single))
        try writeText(samples[0].line, to: sampleURL(paths, account: unterminated))
        for id in [single, unterminated] {
            #expect(store.samples(for: id, since: .distantPast) == [samples[0]])
            #expect(store.samples(for: id, since: samples[0].t) == [samples[0]])
            #expect(store.samples(for: id, since: samples[0].t.addingTimeInterval(-1)) == [samples[0]])
            #expect(store.samples(for: id, since: samples[0].t.addingTimeInterval(1)).isEmpty)
        }
    }

    @Test func restartFindsTheLastSampleWithoutRewritingTheFile() throws {
        let paths = try temporaryPaths(); defer { cleanup(paths) }
        let account = UUID()
        let identity = ProviderIdentity(accountId: "owner")
        try createHistoryDirectory(paths)
        let expired = HistorySample(t: testTime.addingTimeInterval(-731 * 86400), windows: ["q": .init(percent: 1)])
        let last = HistorySample(t: testTime, windows: ["q": .init(percent: 10)])
        let url = sampleURL(paths, account: account)
        let content = [expired.line, "not json", last.line, ""].joined(separator: "\n")
        try writeText(content, to: url)
        try paths.write(identity.hashed, to: "history/\(account.uuidString).owner.json")

        // The last decodable line is the deduplication reference; the file is not rewritten.
        let before = try Data(contentsOf: url)
        let restarted = HistoryStore(paths: paths)
        #expect(!restarted.record(makeUsage(account, at: testTime.addingTimeInterval(300), percent: 10,
                                            identity: identity),
                                  now: testTime.addingTimeInterval(300)))
        #expect(try Data(contentsOf: url) == before)

        // A truncated last line: the last valid sample is the reference.
        let truncatedPaths = try temporaryPaths(); defer { cleanup(truncatedPaths) }
        let truncatedAccount = UUID()
        try createHistoryDirectory(truncatedPaths)
        let truncatedURL = sampleURL(truncatedPaths, account: truncatedAccount)
        try writeText(last.line + "\n" + #"{"t":1765272100,"w":"#, to: truncatedURL)
        let truncatedBefore = try Data(contentsOf: truncatedURL)
        let truncatedStore = HistoryStore(paths: truncatedPaths)
        #expect(!truncatedStore.record(makeUsage(truncatedAccount, at: testTime.addingTimeInterval(300), percent: 10),
                                       now: testTime.addingTimeInterval(300)))
        #expect(try Data(contentsOf: truncatedURL) == truncatedBefore)
    }

    @Test func retentionIsAppliedByMaintenanceOnly() throws {
        let paths = try temporaryPaths(); defer { cleanup(paths) }
        let account = UUID()
        try createHistoryDirectory(paths)
        let expired = HistorySample(t: testTime.addingTimeInterval(-731 * 86400), windows: ["q": .init(percent: 5)])
        let recent = HistorySample(t: testTime.addingTimeInterval(-60), windows: ["q": .init(percent: 6)])
        let url = sampleURL(paths, account: account)
        try writeText(expired.line + "\n" + recent.line + "\n", to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
        let store = HistoryStore(paths: paths)
        // Recording appends and never rewrites: the expired line is still there.
        #expect(store.record(makeUsage(account, at: testTime, percent: 10), now: testTime))
        #expect(storedLines(paths, account: account).count == 3)
        #expect(try permissions(url) == 0o600)

        // Maintenance alone removes what is older than two years and keeps the rest byte for byte.
        let maintained = try temporaryPaths(); defer { cleanup(maintained) }
        let kept = UUID()
        try createHistoryDirectory(maintained)
        let old = HistorySample(t: testTime.addingTimeInterval(-731 * 86400), windows: ["q": .init(percent: 1)])
        // Exactly two years old: that is not "more than two years".
        let middle = HistorySample(t: testTime.addingTimeInterval(-730 * 86400), windows: ["q": .init(percent: 2)])
        let fresh = HistorySample(t: testTime.addingTimeInterval(-60), windows: ["q": .init(percent: 3)])
        let keptURL = sampleURL(maintained, account: kept)
        try writeText([old.line, middle.line, "not json", fresh.line, ""].joined(separator: "\n"), to: keptURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: keptURL.path)
        let maintenanceStore = HistoryStore(paths: maintained)
        maintenanceStore.maintain(keeping: [kept], now: testTime)
        let expected = Data(([middle.line, "not json", fresh.line, ""].joined(separator: "\n")).utf8)
        #expect(try Data(contentsOf: keptURL) == expected)
        #expect(try permissions(keptURL) == 0o600)
        #expect(maintenanceStore.samples(for: kept, since: .distantPast) == [middle, fresh])
    }

    @Test func maintenanceRemovesOrphanFilesAfterAnHour() throws {
        let paths = try temporaryPaths(); defer { cleanup(paths) }
        let kept = UUID()
        let other = UUID()
        try createHistoryDirectory(paths)
        let expired = HistorySample(t: testTime.addingTimeInterval(-731 * 86400), windows: ["q": .init(percent: 5)])
        try writeText(expired.line + "\n", to: sampleURL(paths, account: kept))
        try writeText(expired.line + "\n", to: sampleURL(paths, account: other))
        try Data("{}".utf8).write(to: ownerURL(paths, account: other))
        // An orphan written a moment ago may belong to an account that was just added.
        // Its older owner file stays with it: samples are never left without their owner.
        for url in [sampleURL(paths, account: other), ownerURL(paths, account: other)] {
            try FileManager.default.setAttributes([.modificationDate: testTime], ofItemAtPath: url.path)
        }
        let store = HistoryStore(paths: paths)
        store.maintain(keeping: [kept], now: testTime)
        #expect(FileManager.default.fileExists(atPath: sampleURL(paths, account: other).path))
        #expect(FileManager.default.fileExists(atPath: ownerURL(paths, account: other).path))
        store.maintain(keeping: [kept], now: testTime.addingTimeInterval(7200))
        #expect(FileManager.default.fileExists(atPath: sampleURL(paths, account: kept).path))
        #expect((try? Data(contentsOf: sampleURL(paths, account: kept)))?.isEmpty == true)
        #expect(try permissions(sampleURL(paths, account: kept)) == 0o600)
        #expect(!FileManager.default.fileExists(atPath: sampleURL(paths, account: other).path))
        #expect(!FileManager.default.fileExists(atPath: ownerURL(paths, account: other).path))
    }

    @Test func ownerChangesArchiveThePreviousHistory() throws {
        let paths = try temporaryPaths(); defer { cleanup(paths) }
        let account = UUID()
        let firstIdentity = ProviderIdentity(accountId: "first")
        let secondIdentity = ProviderIdentity(accountId: "second")
        let store = HistoryStore(paths: paths)
        #expect(store.record(makeUsage(account, at: testTime, percent: 10, identity: firstIdentity), now: testTime))
        let restarted = HistoryStore(paths: paths)
        #expect(restarted.record(makeUsage(account, at: testTime.addingTimeInterval(300), percent: 20,
                                           identity: secondIdentity),
                                  now: testTime.addingTimeInterval(300)))
        // The current history only holds the new owner's samples.
        let samples = restarted.samples(for: account, since: .distantPast)
        #expect(samples.count == 1)
        #expect(samples.first?.windows["q"]?.percent == 20)
        #expect(storedLines(paths, account: account).count == 1)

        // The previous samples and owner file are archived together.
        let archived = archiveFiles(paths, account: account)
        #expect(archived.count == 2)
        let archivedSample = try #require(archived.first { $0.pathExtension == "jsonl" })
        let archivedOwner = try #require(archived.first { $0.lastPathComponent.hasSuffix(".owner.json") })
        let archivedLines = String(decoding: try Data(contentsOf: archivedSample), as: UTF8.self)
            .split(separator: "\n").map(String.init)
        #expect(archivedLines.count == 1)
        #expect(HistorySample(line: archivedLines[0])?.windows["q"]?.percent == 10)
        #expect(try JSONDecoder().decode(ProviderIdentity.self, from: Data(contentsOf: archivedOwner)) == firstIdentity.hashed)
    }

    @Test func archivesInTheSameSecondDoNotOverwriteEachOther() throws {
        let paths = try temporaryPaths(); defer { cleanup(paths) }
        let account = UUID()
        try createHistoryDirectory(paths)
        let store = HistoryStore(paths: paths)
        let first = HistorySample(t: testTime, windows: ["q": .init(percent: 10)])
        let second = HistorySample(t: testTime.addingTimeInterval(300), windows: ["q": .init(percent: 20)])
        try writeText(first.line + "\n", to: sampleURL(paths, account: account))
        try store.archive(account)
        try writeText(second.line + "\n", to: sampleURL(paths, account: account))
        try store.archive(account)
        let archived = archiveFiles(paths, account: account)
        #expect(archived.count == 2)
        let percents = Set(archived.compactMap { url -> Double? in
            guard let data = try? Data(contentsOf: url),
                  let line = String(decoding: data, as: UTF8.self).split(separator: "\n").first else { return nil }
            return HistorySample(line: String(line))?.windows["q"]?.percent
        })
        #expect(percents == Set([10.0, 20.0]))
        #expect(try permissions(archiveDirectory(paths)) == 0o700)
    }

    @Test func ownerIsCheckedWithoutASample() throws {
        let paths = try temporaryPaths(); defer { cleanup(paths) }
        let account = UUID()
        let first = ProviderIdentity(accountId: "first"), second = ProviderIdentity(accountId: "second")
        let store = HistoryStore(paths: paths)
        #expect(store.record(makeUsage(account, at: testTime, percent: 10, identity: first), now: testTime))
        #expect(!store.checkOwner(account, hashedIdentity: first.hashed))
        #expect(store.samples(for: account, since: .distantPast).count == 1)
        // A refresh that fails can still reveal another user: the history is archived.
        #expect(HistoryStore(paths: paths).checkOwner(account, hashedIdentity: second.hashed))
        #expect(store.samples(for: account, since: .distantPast).isEmpty)
        #expect(archiveFiles(paths, account: account).count == 2)
        // The former owner is not recognised again through a leftover identifier.
        let owner = try JSONDecoder().decode(ProviderIdentity.self, from: Data(contentsOf: ownerURL(paths, account: account)))
        #expect(owner == second.hashed)
    }

    @Test func unreadableOwnerArchivesTheHistory() throws {
        let paths = try temporaryPaths(); defer { cleanup(paths) }
        let account = UUID()
        let store = HistoryStore(paths: paths)
        #expect(store.record(makeUsage(account, at: testTime, percent: 10, identity: .init(accountId: "first")), now: testTime))
        try writeText("not json", to: ownerURL(paths, account: account))
        let later = testTime.addingTimeInterval(300)
        #expect(HistoryStore(paths: paths).record(makeUsage(account, at: later, percent: 20, identity: .init(accountId: "second")), now: later))
        let samples = store.samples(for: account, since: .distantPast)
        #expect(samples.map { $0.windows["q"]?.percent } == [20])

        // The unattributable history is archived, owner file included.
        let archived = archiveFiles(paths, account: account)
        #expect(archived.count == 2)
        let archivedOwner = try #require(archived.first { $0.lastPathComponent.hasSuffix(".owner.json") })
        #expect(try String(decoding: Data(contentsOf: archivedOwner), as: UTF8.self) == "not json")
        let archivedSample = try #require(archived.first { $0.pathExtension == "jsonl" })
        let archivedLine = String(decoding: try Data(contentsOf: archivedSample), as: UTF8.self)
            .split(separator: "\n").first.map { String($0) }
        #expect(archivedLine.flatMap { HistorySample(line: $0) }?.windows["q"]?.percent == 10)
    }

    @Test func ownerThatCannotBeOpenedKeepsTheHistory() throws {
        // A locked Mac refuses to open a protected file: that is not a change of owner.
        let paths = try temporaryPaths(); defer { cleanup(paths) }
        let account = UUID()
        let identity = ProviderIdentity(accountId: "owner")
        let store = HistoryStore(paths: paths)
        #expect(store.record(makeUsage(account, at: testTime, percent: 10, identity: identity), now: testTime))
        let owner = ownerURL(paths, account: account)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: owner.path)
        let locked = testTime.addingTimeInterval(300)
        #expect(!store.record(makeUsage(account, at: locked, percent: 20, identity: identity), now: locked))
        #expect(!store.checkOwner(account, hashedIdentity: identity.hashed))
        #expect(!HistoryStore(paths: paths).record(makeUsage(account, at: locked, percent: 20, identity: identity), now: locked))
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: owner.path)
        let unlocked = testTime.addingTimeInterval(600)
        #expect(store.record(makeUsage(account, at: unlocked, percent: 30, identity: identity), now: unlocked))
        #expect(store.samples(for: account, since: .distantPast).map { $0.windows["q"]?.percent } == [10, 30])
    }

    @Test func stagedHistoryIsHiddenThenRestoredOrDiscarded() throws {
        let paths = try temporaryPaths(); defer { cleanup(paths) }
        let account = UUID()
        let store = HistoryStore(paths: paths)
        #expect(store.record(makeUsage(account, at: testTime, percent: 10, identity: .init(accountId: "owner")), now: testTime))
        try store.stage(account)
        #expect(store.samples(for: account, since: .distantPast).isEmpty)
        store.restoreStaged(account)
        #expect(store.samples(for: account, since: .distantPast).count == 1)
        #expect(FileManager.default.fileExists(atPath: ownerURL(paths, account: account).path))
        // An account that has not refreshed for hours: its files are old when the key change starts.
        for url in [sampleURL(paths, account: account), ownerURL(paths, account: account)] {
            try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-7200)], ofItemAtPath: url.path)
        }
        try store.stage(account)
        // A stage in progress is recent whatever the age of its samples; an abandoned one is removed.
        store.maintain(keeping: [account], now: Date().addingTimeInterval(1800))
        store.restoreStaged(account)
        #expect(store.samples(for: account, since: .distantPast).count == 1)
        #expect(FileManager.default.fileExists(atPath: ownerURL(paths, account: account).path))
        try store.stage(account)
        store.maintain(keeping: [account], now: Date().addingTimeInterval(7200))
        store.restoreStaged(account)
        #expect(store.samples(for: account, since: .distantPast).isEmpty)
        #expect(store.record(makeUsage(account, at: testTime.addingTimeInterval(600), percent: 12), now: testTime.addingTimeInterval(600)))
        try store.stage(account)
        store.discardStaged(account)
        store.restoreStaged(account)
        #expect(store.samples(for: account, since: .distantPast).isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: historyDirectory(paths).path).isEmpty)
    }

    @Test func unrepresentableDatesNeverReachTheFile() throws {
        #expect(HistorySample(line: #"{"t":1e300,"w":{"q":[10,null]}}"#) == nil)
        let parsed = try #require(HistorySample(line: #"{"t":1765272000,"w":{"q":[10,1e300]}}"#))
        #expect(parsed.windows["q"]?.resetsAt == nil)
        let sample = HistorySample(t: testTime, windows: ["q": .init(percent: 10, resetsAt: Date(timeIntervalSince1970: .infinity))])
        #expect(sample.line == #"{"t":1765272000,"w":{"q":[10.0,null]}}"#)
        #expect(HistorySample(t: Date(timeIntervalSince1970: 1e300)).line == #"{"t":0}"#)
    }

    @Test func emptyIdentityKeepsTheHistory() throws {
        let paths = try temporaryPaths(); defer { cleanup(paths) }
        let account = UUID()
        let identity = ProviderIdentity(accountId: "stable")
        let store = HistoryStore(paths: paths)
        #expect(store.record(makeUsage(account, at: testTime, percent: 10, identity: identity), now: testTime))
        #expect(store.record(makeUsage(account, at: testTime.addingTimeInterval(300), percent: 20),
                             now: testTime.addingTimeInterval(300)))
        #expect(store.record(makeUsage(account, at: testTime.addingTimeInterval(600), percent: 30, identity: identity),
                             now: testTime.addingTimeInterval(600)))
        #expect(store.samples(for: account, since: .distantPast).count == 3)
        let owner = try paths.read(ProviderIdentity.self, from: "history/\(account.uuidString).owner.json")
        #expect(owner == identity.hashed)
        #expect(archiveFiles(paths, account: account).isEmpty)
    }

    @Test func samplesFilterAndSortAndRemove() throws {
        let paths = try temporaryPaths(); defer { cleanup(paths) }
        let account = UUID()
        let other = UUID()
        try createHistoryDirectory(paths)
        let late = HistorySample(t: testTime.addingTimeInterval(600), windows: ["q": .init(percent: 30)])
        let early = HistorySample(t: testTime, windows: ["q": .init(percent: 10)])
        let middle = HistorySample(t: testTime.addingTimeInterval(300), windows: ["q": .init(percent: 20)])
        // The file is chronological, as every recorded history is.
        try writeText([early.line, middle.line, late.line, ""].joined(separator: "\n"), to: sampleURL(paths, account: account))
        let store = HistoryStore(paths: paths)
        let filtered = store.samples(for: account, since: testTime.addingTimeInterval(300))
        #expect(filtered.map(\.t) == [testTime.addingTimeInterval(300), testTime.addingTimeInterval(600)])
        #expect(filtered.map(\.t) == filtered.map(\.t).sorted())
        #expect(store.samples(for: other, since: .distantPast).isEmpty)

        #expect(store.record(makeUsage(other, at: testTime, percent: 40), now: testTime))
        try store.remove(account)
        #expect(!FileManager.default.fileExists(atPath: sampleURL(paths, account: account).path))
        #expect(FileManager.default.fileExists(atPath: sampleURL(paths, account: other).path))
        try store.remove(account)
        #expect(store.record(makeUsage(account, at: testTime, percent: 10), now: testTime))
        #expect(store.samples(for: account, since: .distantPast).count == 1)
        try store.removeAll()
        let remaining = (try? FileManager.default.contentsOfDirectory(atPath: historyDirectory(paths).path)) ?? []
        #expect(remaining.isEmpty)
    }

    @Test func removeDeletesOnlyTheArchivesOfTheAccount() throws {
        let paths = try temporaryPaths(); defer { cleanup(paths) }
        let account = UUID()
        let other = UUID()
        try createHistoryDirectory(paths)
        let sample = HistorySample(t: testTime, windows: ["q": .init(percent: 10)])
        for id in [account, other] {
            try writeText(sample.line + "\n", to: sampleURL(paths, account: id))
        }
        let store = HistoryStore(paths: paths)
        try store.archive(account)
        try store.archive(other)
        #expect(archiveFiles(paths, account: account).count == 1)
        #expect(archiveFiles(paths, account: other).count == 1)

        try store.remove(account)
        #expect(archiveFiles(paths, account: account).isEmpty)
        #expect(archiveFiles(paths, account: other).count == 1)

        // Everything goes, archives included.
        try store.removeAll()
        let remaining = (try? FileManager.default.contentsOfDirectory(atPath: historyDirectory(paths).path)) ?? []
        #expect(remaining.isEmpty)
    }

    @Test func maintenancePrunesArchives() throws {
        let paths = try temporaryPaths(); defer { cleanup(paths) }
        let kept = UUID()
        let absentRecent = UUID()
        let absentOld = UUID()
        try createHistoryDirectory(paths)
        try FileManager.default.createDirectory(at: archiveDirectory(paths), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        func writeArchive(_ id: UUID, _ seconds: Int64, _ percent: Double, modified: Date) throws -> URL {
            let url = archiveDirectory(paths).appendingPathComponent("\(id.uuidString)-\(seconds).jsonl")
            let sample = HistorySample(t: testTime, windows: ["q": .init(percent: percent)])
            try writeText(sample.line + "\n", to: url)
            try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
            return url
        }
        let now = testTime
        let keptFresh = try writeArchive(kept, 1, 1, modified: now.addingTimeInterval(-60))
        let keptExpired = try writeArchive(kept, 2, 2, modified: now.addingTimeInterval(-731 * 86400))
        let recentOrphan = try writeArchive(absentRecent, 3, 3, modified: now.addingTimeInterval(-60))
        let oldOrphan = try writeArchive(absentOld, 4, 4, modified: now.addingTimeInterval(-7200))
        HistoryStore(paths: paths).maintain(keeping: [kept], now: now)
        #expect(FileManager.default.fileExists(atPath: keptFresh.path))
        #expect(!FileManager.default.fileExists(atPath: keptExpired.path))
        #expect(FileManager.default.fileExists(atPath: recentOrphan.path))
        #expect(!FileManager.default.fileExists(atPath: oldOrphan.path))
        #expect(try permissions(archiveDirectory(paths)) == 0o700)
    }
}

private func windowSample(_ t: Date, _ percent: Double, resetsAt: Date? = nil) -> HistorySample {
    HistorySample(t: t, windows: ["q": .init(percent: percent, resetsAt: resetsAt)])
}

private func balanceSample(_ t: Date, _ amount: Double) -> HistorySample {
    HistorySample(t: t, balances: ["USD": amount])
}

private func consumed(_ samples: [HistorySample], key: String = "q", range: HistoryRange = .h24) -> Double {
    HistoryMath.summary(samples, key: key, range: range, now: samples.last?.t ?? testTime).consumed
}

@Suite struct HistoryMathTests {
    @Test func windowConsumptionRules() {
        let sameReset = testTime.addingTimeInterval(3600)
        #expect(consumed([windowSample(testTime, 20, resetsAt: sameReset),
                          windowSample(testTime.addingTimeInterval(300), 30, resetsAt: sameReset)]) == 10)

        let firstReset = testTime.addingTimeInterval(120)
        #expect(consumed([windowSample(testTime, 20, resetsAt: firstReset),
                          windowSample(testTime.addingTimeInterval(300), 30, resetsAt: firstReset.addingTimeInterval(5 * 3600))]) == 30)
        #expect(consumed([windowSample(testTime, 95, resetsAt: firstReset),
                          windowSample(testTime.addingTimeInterval(300), 3, resetsAt: firstReset.addingTimeInterval(5 * 3600))]) == 3)

        let expired = testTime.addingTimeInterval(-3600)
        #expect(consumed([windowSample(testTime, 80, resetsAt: expired),
                          windowSample(testTime.addingTimeInterval(300), 79, resetsAt: expired)]) == 0)
        #expect(consumed([windowSample(testTime, 80, resetsAt: expired),
                          windowSample(testTime.addingTimeInterval(300), 79)]) == 0)
        #expect(consumed([windowSample(testTime, 80, resetsAt: firstReset),
                          windowSample(testTime.addingTimeInterval(300), 4)]) == 4)

        #expect(consumed([windowSample(testTime, 50), windowSample(testTime.addingTimeInterval(300), 49),
                          windowSample(testTime.addingTimeInterval(600), 50)]) == 0)
        #expect(consumed([windowSample(testTime, 60), windowSample(testTime.addingTimeInterval(300), 20),
                          windowSample(testTime.addingTimeInterval(600), 25)]) == 5)
        #expect(consumed([windowSample(testTime, 40, resetsAt: testTime.addingTimeInterval(3600)),
                          windowSample(testTime.addingTimeInterval(300), 40, resetsAt: testTime.addingTimeInterval(3900)),
                          windowSample(testTime.addingTimeInterval(600), 41, resetsAt: testTime.addingTimeInterval(4200))]) == 1)
        #expect(consumed([windowSample(testTime, 20), windowSample(testTime.addingTimeInterval(7200), 30)]) == 0)
    }

    @Test func balanceConsumptionIgnoresTopUps() {
        let samples = [balanceSample(testTime, 10), balanceSample(testTime.addingTimeInterval(300), 4),
                       balanceSample(testTime.addingTimeInterval(600), 20), balanceSample(testTime.addingTimeInterval(900), -5)]
        #expect(consumed(samples, key: "balance:USD") == 31)
        let points = HistoryMath.cumulative(samples, key: "balance:USD", range: .h24, now: testTime.addingTimeInterval(900))
        #expect(points.last?.value == 31)
    }

    @Test func remainingClampsSegmentsAndReduces() {
        let points = HistoryMath.remaining([windowSample(testTime, -10), windowSample(testTime.addingTimeInterval(300), 120)],
                                           key: "q", range: .h24, now: testTime.addingTimeInterval(300))
        #expect(points.map(\.value) == [100, 0])

        let segmented = HistoryMath.remaining([
            windowSample(testTime, 10), windowSample(testTime.addingTimeInterval(300), 20),
            windowSample(testTime.addingTimeInterval(3600), 30), windowSample(testTime.addingTimeInterval(3900), 40)
        ], key: "q", range: .h24, now: testTime.addingTimeInterval(3900))
        #expect(segmented.map(\.segment) == [0, 0, 1, 1])

        let ranged = HistoryMath.remaining([
            windowSample(testTime.addingTimeInterval(-300), 5), windowSample(testTime, 10),
            windowSample(testTime.addingTimeInterval(3600), 20), windowSample(testTime.addingTimeInterval(7200), 30)
        ], key: "q", range: .h1, now: testTime.addingTimeInterval(3600))
        #expect(ranged.map(\.t) == [testTime, testTime.addingTimeInterval(3600)])

        let many = (0..<10).map { windowSample(testTime.addingTimeInterval(Double($0) * 400), Double($0) * 5) }
        let reduced = HistoryMath.remaining(many, key: "q", range: .h1, now: testTime.addingTimeInterval(3600), maxPoints: 3)
        #expect(reduced.count <= 3)
        #expect(reduced.first?.t == many.first?.t)
        #expect(reduced.last?.t == many.last?.t)
    }

    @Test func smallDipCountsOnEveryRange() {
        // The 50 precedes the one-hour range: the return to 50 only counts nothing if the
        // high-water mark comes from the whole history, with no interruption in between.
        let samples = [windowSample(testTime, 50), windowSample(testTime.addingTimeInterval(2100), 49),
                       windowSample(testTime.addingTimeInterval(3900), 49), windowSample(testTime.addingTimeInterval(4500), 50)]
        #expect(consumed(samples, range: .h1) == 0)
        #expect(consumed(samples, range: .h24) == 0)
    }

    @Test func paceBuckets() {
        let now = testTime
        let start = now.addingTimeInterval(-3600)
        let samples = [windowSample(start.addingTimeInterval(-1800), 10),
                       windowSample(start.addingTimeInterval(-400), 20),
                       windowSample(start.addingTimeInterval(1800), 30),
                       windowSample(now, 40)]
        let buckets = HistoryMath.pace(samples, key: "q", range: .h1, now: now)
        #expect(buckets.count == 12)
        #expect(buckets.first?.start == start)
        #expect(buckets.last?.end == now)
        for index in 0..<(buckets.count - 1) {
            #expect(buckets[index].end == buckets[index + 1].start)
        }
        #expect(buckets[11].value == 10)
        let total = buckets.reduce(0) { $0 + $1.value }
        #expect(total == HistoryMath.summary(samples, key: "q", range: .h1, now: now).consumed)
        #expect(total == 20)

        let monthly = HistoryMath.pace(samples, key: "q", range: .d30, now: now)
        #expect(monthly.count == 30)
        #expect(monthly.first?.start == now.addingTimeInterval(-30 * 86400))
        #expect(monthly.last?.end == now)
    }

    @Test func paceHasThirtyAndSeventyThreeBuckets() {
        let now = testTime
        let quarterly = HistoryMath.pace([], key: "q", range: .d90, now: now)
        #expect(quarterly.count == 30)
        #expect(quarterly.first?.start == now.addingTimeInterval(-90 * 86400))
        #expect(quarterly.last?.end == now)
        #expect(abs((quarterly.first?.end.timeIntervalSince(quarterly[0].start) ?? 0) - 3 * 86400) < 0.001)
        for index in 0..<(quarterly.count - 1) {
            #expect(quarterly[index].end == quarterly[index + 1].start)
        }

        let yearly = HistoryMath.pace([], key: "q", range: .d365, now: now)
        #expect(yearly.count == 73)
        #expect(yearly.first?.start == now.addingTimeInterval(-365 * 86400))
        #expect(yearly.last?.end == now)
        #expect(abs((yearly.first?.end.timeIntervalSince(yearly[0].start) ?? 0) - 5 * 86400) < 0.001)
        for index in 0..<(yearly.count - 1) {
            #expect(yearly[index].end == yearly[index + 1].start)
        }
    }

    @Test func cumulativeStartsAtZeroAndMatchesConsumed() {
        let now = testTime
        let samples = [windowSample(now.addingTimeInterval(-1800), 10),
                       windowSample(now.addingTimeInterval(-400), 20),
                       windowSample(now, 30)]
        let points = HistoryMath.cumulative(samples, key: "q", range: .h1, now: now)
        #expect(points.first?.t == now.addingTimeInterval(-3600))
        #expect(points.first?.value == 0)
        #expect(points.map(\.value) == points.map(\.value).sorted())
        #expect(points.last?.value == HistoryMath.summary(samples, key: "q", range: .h1, now: now).consumed)
        #expect(points.last?.value == 20)
        let reduced = HistoryMath.cumulative(samples, key: "q", range: .h1, now: now, maxPoints: 3)
        #expect(reduced.count <= 3)
        #expect(reduced.last?.value == 20)
        let empty = HistoryMath.cumulative([windowSample(now.addingTimeInterval(-7200), 10),
                                            windowSample(now.addingTimeInterval(-5000), 20)],
                                           key: "q", range: .h1, now: now)
        #expect(empty.isEmpty)
    }

    @Test func summaryOutlookRules() {
        let short = [windowSample(testTime, 0), windowSample(testTime.addingTimeInterval(300), 10)]
        #expect(HistoryMath.summary(short, key: "q", range: .h24, now: testTime.addingTimeInterval(300)).ratePerHour == nil)
        let flat = [windowSample(testTime, 10), windowSample(testTime.addingTimeInterval(1200), 10)]
        #expect(HistoryMath.summary(flat, key: "q", range: .h24, now: testTime.addingTimeInterval(1200)).ratePerHour == nil)

        let reset = testTime.addingTimeInterval(600 + 3600)
        let rising = [windowSample(testTime, 0, resetsAt: reset),
                      windowSample(testTime.addingTimeInterval(600), 10, resetsAt: reset)]
        let holds = HistoryMath.summary(rising, key: "q", range: .h24, now: testTime.addingTimeInterval(600))
        #expect(abs((holds.ratePerHour ?? 0) - 60) < 0.001)
        #expect(holds.current == 90)
        #expect(holds.outlook == .holdsUntilReset)

        let laterReset = testTime.addingTimeInterval(600 + 7200)
        let late = [windowSample(testTime, 0, resetsAt: laterReset),
                    windowSample(testTime.addingTimeInterval(600), 10, resetsAt: laterReset)]
        let exhausted = HistoryMath.summary(late, key: "q", range: .h24, now: testTime.addingTimeInterval(600))
        if case .exhausted(let date) = exhausted.outlook {
            #expect(abs(date.timeIntervalSince(testTime.addingTimeInterval(600 + 5400))) < 1)
        } else {
            Issue.record("expected exhausted, got \(String(describing: exhausted.outlook))")
        }

        let slow = [windowSample(testTime, 0), windowSample(testTime.addingTimeInterval(600), 0.02)]
        #expect(HistoryMath.summary(slow, key: "q", range: .h24, now: testTime.addingTimeInterval(600)).outlook == nil)

        let old = HistoryMath.summary(rising, key: "q", range: .h24, now: testTime.addingTimeInterval(600 + 3600))
        #expect(old.outlook == nil)

        let empty = [windowSample(testTime, 0), windowSample(testTime.addingTimeInterval(600), 100)]
        #expect(HistoryMath.summary(empty, key: "q", range: .h24, now: testTime.addingTimeInterval(600)).outlook == nil)

        let balance = [balanceSample(testTime, 10), balanceSample(testTime.addingTimeInterval(600), 4)]
        let balanceSummary = HistoryMath.summary(balance, key: "balance:USD", range: .h24, now: testTime.addingTimeInterval(600))
        #expect(balanceSummary.current == 4)
        if case .exhausted(let date) = balanceSummary.outlook {
            #expect(abs(date.timeIntervalSince(testTime.addingTimeInterval(1000))) < 1)
        } else {
            Issue.record("expected exhausted balance outlook")
        }
    }

    @Test func keysOrderWindowsThenBalances() {
        let inside = HistorySample(t: testTime, windows: ["b": .init(percent: 1), "a": .init(percent: 2)],
                                   balances: ["USD": 1, "EUR": 2])
        let outside = HistorySample(t: testTime.addingTimeInterval(-7200), windows: ["z": .init(percent: 3)])
        // The passed history is sorted; put the outside sample first while keeping order.
        let keys = HistoryMath.keys(in: [outside, inside], range: .h1, now: testTime.addingTimeInterval(60))
        #expect(keys == ["a", "b", "balance:EUR", "balance:USD"])
    }

    @Test func scaledReachesTopAndKeepsProportions() {
        #expect(HistoryMath.scaled([], to: 100).isEmpty)

        let points = [HistoryPoint(t: testTime, value: 2, segment: 0),
                      HistoryPoint(t: testTime.addingTimeInterval(300), value: 8, segment: 2),
                      HistoryPoint(t: testTime.addingTimeInterval(600), value: -4, segment: 3)]
        let scaled = HistoryMath.scaled(points, to: 100)
        #expect(scaled.map(\.value) == [25, 100, 0])
        #expect(scaled.map(\.t) == points.map(\.t))
        #expect(scaled.map(\.segment) == [0, 2, 3])
        #expect(points.map(\.value) == [2, 8, -4])
        #expect(HistoryMath.scaled(points, to: 50).map(\.value) == [12.5, 50, 0])
    }

    @Test func scaledDegenerateInputsBecomeZero() {
        let negativeMaximum = [HistoryPoint(t: testTime, value: -3, segment: 0),
                               HistoryPoint(t: testTime.addingTimeInterval(300), value: -1, segment: 1)]
        #expect(HistoryMath.scaled(negativeMaximum, to: 100).map(\.value) == [0, 0])

        let zeroMaximum = [HistoryPoint(t: testTime, value: 0, segment: 0),
                           HistoryPoint(t: testTime.addingTimeInterval(300), value: 0, segment: 1)]
        #expect(HistoryMath.scaled(zeroMaximum, to: 100).map(\.value) == [0, 0])

        let points = [HistoryPoint(t: testTime, value: 2, segment: 0),
                      HistoryPoint(t: testTime.addingTimeInterval(300), value: 8, segment: 1)]
        let zeroTop = HistoryMath.scaled(points, to: 0)
        #expect(zeroTop.map(\.value) == [0, 0])
        #expect(zeroTop.map(\.segment) == [0, 1])
        #expect(HistoryMath.scaled(points, to: -10).map(\.value) == [0, 0])
    }
}
