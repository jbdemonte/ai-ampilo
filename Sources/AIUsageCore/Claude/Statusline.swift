import Foundation

public struct StatuslineSnapshot: Codable, Sendable {
    public var fetchedAt: Date
    public var windows: [UsageWindow]
    public static func capture(_ data: Data, now: Date = Date()) throws -> Self {
        struct Input: Decodable {
            struct Limits: Decodable {
                struct Window: Decodable { var used_percentage: Double?; var resets_at: Double? }
                var five_hour: Window?; var seven_day: Window?; var spend_limit: Window?
            }
            var rate_limits: Limits?
        }
        let input = try JSONDecoder().decode(Input.self, from: data)
        var windows: [UsageWindow] = []
        for (kind, value, duration) in [("session", input.rate_limits?.five_hour, 300), ("weekly_all", input.rate_limits?.seven_day, 10080)] {
            guard let value, let percent = value.used_percentage else { continue }
            windows.append(.init(id: "claude:\(kind)::", label: CodexRateLimitsMapper.windowLabel(duration), percent: percent, resetsAt: value.resets_at.map(Date.init(timeIntervalSince1970:)), durationMinutes: duration))
        }
        // Never persist the raw stdin: it contains workspace and session details unrelated to quotas.
        return .init(fetchedAt: now, windows: windows)
    }
    public func compactLine(now: Date = Date()) -> String {
        guard !windows.isEmpty else { return "Claude · " + L("Quota indisponible") }
        return "Claude · " + windows.map {
            $0.displayLabel() + " " + ($0.unconfirmedReset(at: now) ? "≈" : "") + String(Int($0.remainingPercent(at: now).rounded())) + "%"
        }.joined(separator: " | ") + " " + L("restants")
    }
    public func merging(into usage: AccountUsage) -> AccountUsage {
        guard fetchedAt > usage.fetchedAt else { return usage }
        var result = usage
        for window in windows {
            if let index = result.windows.firstIndex(where: { $0.id == window.id }) { result.windows[index] = window }
            else { result.windows.append(window) }
        }
        result.source = "claude-statusline"
        // The hook refreshes neither prepaid credits nor retained scoped windows.
        if result.subscriptionCredits == nil, result.windows.allSatisfy({ old in windows.contains { $0.id == old.id } }) {
            result.fetchedAt = fetchedAt
        }
        return result
    }
}
public struct StatuslineInstallation: Sendable {
    let paths: AppPaths
    public init(paths: AppPaths) { self.paths = paths }
    public func outputURL(account: Account) -> URL { paths.file("statusline/" + digest(account.configPath, length: 8) + ".json") }
    private func backupURL(account: Account) -> URL { account.resolvedConfigDir.appendingPathComponent(".aiusage-statusline-backup.json") }
    private func scriptURL(account: Account) -> URL { paths.file("bin/claude-statusline-" + digest(account.configPath, length: 8) + ".sh") }
    /// The widget's own command, still in Claude's settings.
    private func isInstalled(_ statusline: Any?, account: Account) -> Bool {
        (statusline as? [String: Any])?["command"] as? String == LoginCommand.quote(scriptURL(account: account).path)
    }
    private var localHelper: URL { paths.file("bin/aiusage-cli") }
    /// Installed scripts run a copy of the helper: an app update has to bring it along.
    public func updateHelper(from helper: URL) throws {
        // The helper has a SwiftPM resource bundle for localized quota labels, and stops without it.
        if let resources = Bundle.main.resourceURL?.appendingPathComponent("AIUsage_AIUsageCore.bundle"), FileManager.default.fileExists(atPath: resources.path) {
            try replace(paths.file("bin/AIUsage_AIUsageCore.bundle"), with: resources)
        }
        try replace(localHelper, with: helper)
    }
    /// Claude Code may run the helper at any moment: it never finds a missing or partial file.
    private func replace(_ destination: URL, with source: URL) throws {
        let fm = FileManager.default
        guard !fm.contentsEqual(atPath: source.path, andPath: destination.path) else { return }
        let copy = destination.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: copy) }
        try fm.copyItem(at: source, to: copy)
        if fm.fileExists(atPath: destination.path) { _ = try fm.replaceItemAt(destination, withItemAt: copy) }
        else { try fm.moveItem(at: copy, to: destination) }
    }
    public func install(account: Account, helper: URL) throws {
        let fm = FileManager.default
        let settingsURL = account.resolvedConfigDir.appendingPathComponent("settings.json")
        var settings: [String: Any] = [:]
        if fm.fileExists(atPath: settingsURL.path) { settings = try JSONSerialization.jsonObject(with: Data(contentsOf: settingsURL)) as? [String: Any] ?? [:] }
        let backup = backupURL(account: account)
        guard !fm.fileExists(atPath: backup.path) else { throw ErrorKind.invalidConfig }
        // Without its backup, the widget's own command may still be there: chained to itself, it would run forever.
        let old = isInstalled(settings["statusLine"], account: account) ? nil : settings["statusLine"]
        try fm.createDirectory(at: paths.file("statusline"), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try fm.createDirectory(at: paths.file("bin"), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try fm.createDirectory(at: account.resolvedConfigDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try updateHelper(from: helper)
        let previous = (old as? [String: Any])?["command"] as? String ?? ""
        let script = scriptURL(account: account)
        let command = LoginCommand.quote(localHelper.path) + " --capture-statusline " + LoginCommand.quote(outputURL(account: account).path) + " " + LoginCommand.quote(previous)
        try Data(("#!/bin/sh\nexec " + command + "\n").utf8).write(to: script, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let installedCommand = LoginCommand.quote(script.path)
        let metadata: [String: Any] = ["previous": old ?? NSNull(), "installedCommand": installedCommand]
        try JSONSerialization.data(withJSONObject: metadata, options: [.sortedKeys]).write(to: backup, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: backup.path)
        var statusline = old as? [String: Any] ?? [:]
        statusline["type"] = "command"; statusline["command"] = installedCommand
        settings["statusLine"] = statusline
        try JSONSerialization.data(withJSONObject: settings, options: [.prettyPrinted, .sortedKeys]).write(to: settingsURL, options: .atomic)
    }
    public func uninstall(account: Account) throws {
        let backup = backupURL(account: account), settingsURL = account.resolvedConfigDir.appendingPathComponent("settings.json")
        guard FileManager.default.fileExists(atPath: backup.path) else {
            // The backup is lost, for example in a migration: the previous command is unknown, but the
            // widget's own must not stay active once turned off.
            guard FileManager.default.fileExists(atPath: settingsURL.path),
                  var settings = try JSONSerialization.jsonObject(with: Data(contentsOf: settingsURL)) as? [String: Any],
                  isInstalled(settings["statusLine"], account: account) else { return }
            settings["statusLine"] = nil
            try JSONSerialization.data(withJSONObject: settings, options: [.prettyPrinted, .sortedKeys]).write(to: settingsURL, options: .atomic)
            try? FileManager.default.removeItem(at: outputURL(account: account))
            return
        }
        let metadata = try JSONSerialization.jsonObject(with: Data(contentsOf: backup)) as? [String: Any] ?? [:]
        var settings = try JSONSerialization.jsonObject(with: Data(contentsOf: settingsURL)) as? [String: Any] ?? [:]
        let current = (settings["statusLine"] as? [String: Any])?["command"] as? String
        // Preserve any statusline changes the user made after installation.
        if current == metadata["installedCommand"] as? String {
            settings["statusLine"] = metadata["previous"] is NSNull ? nil : metadata["previous"]
            try JSONSerialization.data(withJSONObject: settings, options: [.prettyPrinted, .sortedKeys]).write(to: settingsURL, options: .atomic)
        }
        try FileManager.default.removeItem(at: backup)
        try? FileManager.default.removeItem(at: outputURL(account: account))
    }
}
