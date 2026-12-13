import Foundation

/// Keychain storage for server keys. The service is reserved and distinct from the DeepSeek one;
/// the account name binds the UUID, a version, and the SHA-256 of the ordered effective URLs and
/// the mode. The reference is non-secret, kept on the account, and verified before any read:
/// there is no fallback to another key nor to an anonymous request when a key is missing.
public struct ServerKeychainStore: APIKeyStoring {
    public static let service = ServerConfig.keychainService
    private let runner: any ProcessInputRunning
    public init(runner: any ProcessInputRunning = ProcessRunner()) { self.runner = runner }

    /// The expected (service, account) pair. `.invalidConfig` when the configuration is not
    /// valid, `.keyMissing` when the stored reference does not match the current configuration.
    public func target(for account: Account) throws -> (service: String, account: String) {
        guard account.provider == .server, let config = account.server else { throw ErrorKind.invalidConfig }
        let expected = try ServerConfig.keychainAccount(uuid: account.id, config: config)
        let service = Self.service
        guard account.apiKeychainService == service, account.apiKeychainAccount == expected else { throw ErrorKind.keyMissing }
        return (service, expected)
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
        let target = try target(for: account)
        let result = try await run(["find-generic-password", "-s", target.service, "-a", target.account, "-w"])
        if result.exitCode == 44 { throw ErrorKind.keyMissing }
        guard result.exitCode == 0 else { throw ErrorKind.process }
        let bytes = result.stdout.last == 10 ? result.stdout.dropLast() : result.stdout[...]
        let key = String(decoding: bytes, as: UTF8.self)
        guard APIKeyFormat.isValid(key) else { throw ErrorKind.keyMissing }
        return key
    }

    /// Saves through `security -i` so the key never appears in process arguments, then verifies
    /// the stored value by reading it back.
    public func save(_ key: String, for account: Account) async throws {
        guard account.provider == .server else { throw ErrorKind.keyInvalid }
        guard APIKeyFormat.isValid(key) else { throw ErrorKind.keyInvalid }
        let target = try target(for: account)
        let command = "add-generic-password -U -s \(target.service) -a \(target.account) -w \(key)\n"
        let result = try await run(["-i"], input: Data(command.utf8))
        guard result.exitCode == 0 else { throw ErrorKind.storage }
        let stored: String
        do { stored = try await read(account: account) } catch { throw ErrorKind.storage }
        guard stored == key else { throw ErrorKind.storage }
    }

    public func delete(for account: Account) async throws {
        // The saved URL may be invalid after a restore. Only the reserved item for this UUID is ours.
        guard account.provider == .server, let name = account.apiKeychainAccount else { return }
        let prefix = account.id.uuidString.lowercased() + "-v1-"
        guard account.apiKeychainService == Self.service, name.hasPrefix(prefix),
              name.count == prefix.count + 64, name.dropFirst(prefix.count).allSatisfy({ $0.isASCII && $0.isHexDigit })
        else { return }
        let service = Self.service
        let result = try await run(["delete-generic-password", "-s", service, "-a", name])
        if result.exitCode == 44 { return }
        guard result.exitCode == 0 else { throw ErrorKind.storage }
    }
}
