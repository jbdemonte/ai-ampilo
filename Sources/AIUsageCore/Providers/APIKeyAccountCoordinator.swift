import Foundation

/// Keeps credential changes ordered with the widget's account and cache writes.
/// The commit closure runs on the main actor so it can merge into the latest account list.
public struct APIKeyAccountCoordinator {
    private let keys: any APIKeyStoring
    public init(keys: any APIKeyStoring) { self.keys = keys }

    @MainActor
    public func save(_ draft: Account, apiKey: String?, previous: Account?,
                     invalidateUsage: () throws -> Void,
                     rollbackFailed: () -> Void = {},
                     commit: (Account) throws -> Void) async throws -> Bool {
        var account = draft
        guard account.provider.usesAPIKey, account.configDirMode == .cliDefault else { throw ErrorKind.invalidConfig }
        let source = account.apiKeySource ?? .stored
        account.apiKeySource = source
        var key = source == .stored && apiKey != "" ? apiKey : nil
        if let key, !APIKeyFormat.isValid(key) { throw ErrorKind.keyInvalid }

        var previousKey: String?
        switch source {
        case .stored:
            account.apiKeychainService = nil
            account.apiKeychainAccount = nil
            if key == nil {
                _ = try await keys.read(account: account)
            } else if previous?.apiKeySource == .stored {
                // A failed settings write must also roll back a replacement key.
                do { previousKey = try await keys.read(account: account) }
                catch ErrorKind.keyMissing { /* Allow repairing a missing or invalid item. */ }
                // The same key typed again changes nothing: its balance history goes on.
                if key == previousKey { key = nil }
            }
        case .keychainItem:
            _ = try KeychainAPIKeyStore.target(for: account)
            // A new reference drops the history, and any key typed earlier: a mistyped name must fail before that.
            if let previous, previous.apiKeySource != .keychainItem || previous.apiKeychainService != account.apiKeychainService
                || previous.apiKeychainAccount != account.apiKeychainAccount { _ = try await keys.read(account: account) }
        }

        if let previous, key != nil || previous.apiKeySource != source ||
            previous.apiKeychainService != account.apiKeychainService || previous.apiKeychainAccount != account.apiKeychainAccount {
            // Evict the old balance durably before a key can change, even if a later
            // write fails or the app quits between the Keychain and JSON writes.
            try invalidateUsage()
        }
        var commitAttempted = false
        do {
            if let key { try await keys.save(key, for: account) }
            commitAttempted = true
            try commit(account)
        } catch {
            if key != nil {
                do {
                    if let previousKey { try await keys.save(previousKey, for: account) }
                    else { try await keys.delete(for: account) }
                } catch {
                    // The active key is uncertain unless the previous one can be read back: a save may
                    // write before it throws, and the account file may have changed before commit threw.
                    // Tell the caller before rethrowing.
                    var confirmed = false
                    if let previousKey, (try? await keys.read(account: account)) == previousKey { confirmed = true }
                    // An external item is never written here: while the account file was not touched,
                    // it is still the credential in use.
                    if previous?.apiKeySource == .keychainItem, !commitAttempted { confirmed = true }
                    if !confirmed { rollbackFailed() }
                    throw error
                }
            }
            throw ErrorKind.storage
        }

        if let previous, previous.apiKeySource == .stored && source == .keychainItem {
            do { try await keys.delete(for: previous) } catch { return false }
        }
        return true
    }
}
