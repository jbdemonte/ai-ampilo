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
