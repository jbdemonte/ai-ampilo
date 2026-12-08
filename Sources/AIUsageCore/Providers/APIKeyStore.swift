import Foundation

/// A process runner that can feed data to standard input.
/// `security -i` reads its commands from stdin, so keys never appear in argv.
public protocol ProcessInputRunning: Sendable {
    func run(_ executable: String, arguments: [String], environment: [String: String], timeout: TimeInterval, input: Data) async throws -> ProcessResult
}

extension ProcessRunner: ProcessInputRunning {
    public func run(_ executable: String, arguments: [String], environment: [String: String], timeout: TimeInterval, input: Data) async throws -> ProcessResult {
        let session = try ProcessSession(executable: executable, arguments: arguments, environment: environment)
        defer { session.close() }
        return try await session.collect(timeout: timeout, input: input)
    }
}

public enum APIKeyFormat {
    /// Also keeps the key far below the 4,096-byte `security -i` input buffer.
    private static let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-")
    public static func isValid(_ key: String) -> Bool {
        (1...256).contains(key.unicodeScalars.count) && key.unicodeScalars.allSatisfy(allowed.contains)
    }
}

public protocol APIKeyStoring: Sendable {
    func read(account: Account) async throws -> String
    func save(_ key: String, for account: Account) async throws
    func delete(for account: Account) async throws
}

public struct KeychainAPIKeyStore: APIKeyStoring {
    /// Reserved for items created by the widget. Never accepted as an external item.
    public static let widgetService = "com.jbd.AIUsage.deepseek"
    private let runner: any ProcessInputRunning
    public init(runner: any ProcessInputRunning = ProcessRunner()) { self.runner = runner }

    static func target(for account: Account) throws -> (service: String, account: String) {
        switch account.apiKeySource {
        case .stored:
            return (widgetService, account.id.uuidString)
        case .keychainItem:
            guard let service = account.apiKeychainService, let name = account.apiKeychainAccount,
                  !service.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !service.utf8.contains(0), !name.utf8.contains(0), service != widgetService else {
                throw ErrorKind.keyMissing
            }
            return (service, name)
        case nil:
            throw ErrorKind.keyMissing
        }
    }

    private func run(_ arguments: [String], input: Data = Data()) async throws -> ProcessResult {
        do {
            return try await runner.run("/usr/bin/security", arguments: arguments, environment: [:], timeout: 20, input: input)
        } catch let error as ErrorKind {
            throw error
        } catch {
            throw Task.isCancelled ? ErrorKind.cancelled : ErrorKind.process
        }
    }

    public func read(account: Account) async throws -> String {
        let target = try Self.target(for: account)
        let result = try await run(["find-generic-password", "-s", target.service, "-a", target.account, "-w"])
        if result.exitCode == 44 { throw ErrorKind.keyMissing }
        guard result.exitCode == 0 else { throw ErrorKind.process }
        let bytes = result.stdout.last == 10 ? result.stdout.dropLast() : result.stdout[...]
        let key = String(decoding: bytes, as: UTF8.self)
        guard APIKeyFormat.isValid(key) else { throw ErrorKind.keyMissing }
        return key
    }

    public func save(_ key: String, for account: Account) async throws {
        guard account.apiKeySource == .stored else { throw ErrorKind.keyInvalid }
        guard APIKeyFormat.isValid(key) else { throw ErrorKind.keyInvalid }
        let command = "add-generic-password -U -s \(Self.widgetService) -a \(account.id.uuidString) -w \(key)\n"
        let result = try await run(["-i"], input: Data(command.utf8))
        guard result.exitCode == 0 else { throw ErrorKind.storage }
        // `security -i` can exit with 0 after a failure, so verify the stored value.
        let stored: String
        do { stored = try await read(account: account) } catch { throw ErrorKind.storage }
        guard stored == key else { throw ErrorKind.storage }
    }

    public func delete(for account: Account) async throws {
        guard account.apiKeySource == .stored else { return }
        let result = try await run(["delete-generic-password", "-s", Self.widgetService, "-a", account.id.uuidString])
        if result.exitCode == 44 { return }
        guard result.exitCode == 0 else { throw ErrorKind.storage }
    }
}

/// A generic password the user may point an API-key account at. Holds names only, never a secret.
public struct KeychainItemReference: Identifiable, Hashable, Sendable {
    public var service: String
    public var account: String
    public var id: String { service + "\u{0}" + account }
    public init(service: String, account: String) { self.service = service; self.account = account }
}

extension KeychainAPIKeyStore {
    /// Lists generic passwords whose service or account name contains `keyword`.
    /// `dump-keychain` without `-d` prints attributes only: no secret is read and macOS asks nothing.
    public func candidates(matching keyword: String) async throws -> [KeychainItemReference] {
        let result = try await run(["dump-keychain"])
        guard result.exitCode == 0 else { throw ErrorKind.process }
        return Self.candidates(in: String(decoding: result.stdout, as: UTF8.self), matching: keyword)
    }

    static func candidates(in dump: String, matching keyword: String) -> [KeychainItemReference] {
        let needle = keyword.lowercased()
        guard !needle.isEmpty else { return [] }
        // A record starts at a `keychain: ` header in column 0; attribute lines are indented.
        var records: [[Substring]] = []
        for line in dump.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("keychain: ") { records.append([]) }
            else if !records.isEmpty { records[records.count - 1].append(line) }
        }
        var counts: [KeychainItemReference: Int] = [:]
        for record in records where record.contains("class: \"genp\"") {
            guard let service = attribute("svce", in: record), let account = attribute("acct", in: record) else { continue }
            counts[.init(service: service, account: account), default: 0] += 1
        }
        // The same names in two keychains are ambiguous: the read takes the first one, so offer neither.
        return counts.filter { $0.value == 1 }.keys.filter { item in
            guard item.service.lowercased().contains(needle) || item.account.lowercased().contains(needle) else { return false }
            var probe = Account(provider: .deepseek, apiKeySource: .keychainItem)
            probe.apiKeychainService = item.service; probe.apiKeychainAccount = item.account
            return (try? target(for: probe)) != nil
        }.sorted { ($0.service, $0.account) < ($1.service, $1.account) }
    }

    /// Reads `"name"<blob>="value"` or the hexadecimal form `security` uses for non-ASCII names.
    /// Returns nil for anything that cannot be passed back unchanged as an argument.
    private static func attribute(_ name: String, in record: [Substring]) -> String? {
        let prefix = "\"" + name + "\"<blob>="
        for line in record {
            let trimmed = line.drop { $0 == " " || $0 == "\t" }
            guard trimmed.hasPrefix(prefix) else { continue }
            let raw = trimmed.dropFirst(prefix.count)
            let value: String
            if raw.hasPrefix("0x") {
                let hex = Array(raw.dropFirst(2).prefix { $0 != " " }.utf8)
                guard !hex.isEmpty, hex.count % 2 == 0 else { return nil }
                var bytes: [UInt8] = []
                for index in stride(from: 0, to: hex.count, by: 2) {
                    guard let byte = UInt8(String(decoding: hex[index..<index + 2], as: UTF8.self), radix: 16) else { return nil }
                    bytes.append(byte)
                }
                guard let decoded = String(bytes: bytes, encoding: .utf8) else { return nil }
                value = decoded
            } else if raw.count >= 2, raw.hasPrefix("\""), raw.hasSuffix("\"") {
                value = String(raw.dropFirst().dropLast())
                guard !value.contains("\""), !value.contains("\\") else { return nil }
            } else { return nil }
            guard !value.isEmpty, !value.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else { return nil }
            return value
        }
        return nil
    }
}
