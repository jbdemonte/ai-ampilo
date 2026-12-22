import Foundation
import CryptoKit

public func L(_ key: String, language: String? = nil) -> String {
    let language = language ?? UserDefaults.standard.string(forKey: "AIUsageLanguage") ?? "fr"
    let resources = (Bundle.main.resourceURL?.appendingPathComponent("AIUsage_AIUsageCore.bundle").path)
        .flatMap { Bundle(path: $0) } ?? Bundle.module
    // SwiftPM lowercases regional resource directories (e.g. pt-BR → pt-br).
    let localizedPath = resources.path(forResource: language, ofType: "lproj")
        ?? resources.path(forResource: language.lowercased(), ofType: "lproj")
    let bundle = localizedPath.flatMap(Bundle.init(path:)) ?? resources
    return bundle.localizedString(forKey: key, value: key, table: nil)
}

public func appLocale(_ language: String? = nil) -> Locale {
    Locale(identifier: language ?? UserDefaults.standard.string(forKey: "AIUsageLanguage") ?? "fr")
}

public func digest(_ value: String, length: Int = 64) -> String {
    String(SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined().prefix(length))
}

public enum Provider: String, Codable, CaseIterable, Sendable {
    case claude, codex, gemini, grok, copilot, cursor, deepseek, server
    public var title: String {
        switch self { case .claude: "Claude"; case .codex: "Codex"; case .gemini: "Gemini"; case .grok: "Grok"; case .copilot: "Copilot"; case .cursor: "Cursor"; case .deepseek: "DeepSeek"; case .server: L("Serveur IA") }
    }
    public var symbol: String {
        switch self { case .claude: "sun.max"; case .codex: "terminal"; case .gemini: "sparkles"; case .grok: "bolt"; case .copilot: "airplane"; case .cursor: "cursorarrow"; case .deepseek: "water.waves"; case .server: "server.rack" }
    }
    public var binaryName: String { self == .cursor ? "cursor-agent" : rawValue }
    public var automaticallyAdded: Bool { self == .claude || self == .codex }
    public var experimental: Bool { self != .claude && self != .codex && self != .deepseek }
    public var usesAPIKey: Bool { self == .deepseek }
    /// The provider reads its data over HTTP from a user-owned server: no CLI, no interception.
    public var isServer: Bool { self == .server }
    /// True when the data comes from a local CLI binary that must be located first.
    public var requiresBinary: Bool { self != .deepseek && self != .server }
    /// True when the account displays balances in place of quotas.
    public var hasBalance: Bool { self == .deepseek }
    public var supportsConfigDirectory: Bool { self == .claude || self == .codex }
    public var supportsMultipleAccounts: Bool { supportsConfigDirectory || usesAPIKey || isServer }
    public var minimumInterval: TimeInterval { self == .codex ? 60 : 120 }
    public var installURL: URL? {
        let url: String? = switch self {
        case .claude: "https://code.claude.com/docs/en/setup"
        case .codex: "https://developers.openai.com/codex/cli"
        case .gemini: "https://geminicli.com/docs/get-started/installation/"
        case .grok: "https://docs.x.ai/build/overview"
        case .copilot: "https://docs.github.com/en/copilot/how-tos/copilot-cli/set-up-copilot-cli/install-copilot-cli"
        case .cursor: "https://cursor.com/docs/cli/overview"
        case .deepseek: "https://platform.deepseek.com/api_keys"
        case .server: nil
        }
        return url.flatMap(URL.init(string:))
    }
}
public enum ConfigDirMode: String, Codable, CaseIterable, Sendable { case cliDefault, dedicated, custom }
public enum APIKeySource: String, Codable, Sendable { case stored, keychainItem }
public struct Balance: Codable, Hashable, Sendable {
    public var currency: String
    public var amount: Decimal
    public init(currency: String, amount: Decimal) { self.currency = currency; self.amount = amount }
}
public func formatBalance(_ balance: Balance, language: String? = nil) -> String {
    let formatter = NumberFormatter()
    formatter.numberStyle = .currency
    formatter.locale = appLocale(language)
    formatter.currencyCode = balance.currency
    return formatter.string(from: NSDecimalNumber(decimal: balance.amount)) ?? "\(balance.amount) \(balance.currency)"
}
/// Optional credits alongside a subscription. They never participate in quota calculations.
public enum SubscriptionCredits: Codable, Hashable, Sendable {
    case money(Balance)
    case count(Decimal)
    case unlimited

    public func formatted(compact: Bool = false, language: String? = nil) -> String {
        switch self {
        case .money(let balance): return formatBalance(balance, language: language)
        case .unlimited: return compact ? "∞" : L("Illimité", language: language)
        case .count(let amount):
            let formatter = NumberFormatter()
            formatter.locale = appLocale(language)
            formatter.numberStyle = .decimal
            formatter.maximumFractionDigits = 2
            let text = formatter.string(from: NSDecimalNumber(decimal: amount)) ?? "\(amount)"
            return compact ? text + " cr" : text
        }
    }
}
public struct Account: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var provider: Provider
    public var label: String
    public var configDirMode: ConfigDirMode
    public var configDir: URL?
    public var enabled: Bool
    public var createdAt: Date
    public var keychainServiceOverride: String?
    public var statuslineEnabled: Bool?
    public var cursorWebUsageEnabled: Bool?
    public var apiKeySource: APIKeySource?
    public var apiKeychainService: String?
    public var apiKeychainAccount: String?
    /// Connection settings of a server account; nil for every other provider. Never holds a secret.
    public var server: ServerConfig?
    public init(id: UUID = UUID(), provider: Provider, label: String = "", configDirMode: ConfigDirMode = .cliDefault,
                configDir: URL? = nil, enabled: Bool = true, apiKeySource: APIKeySource? = nil,
                apiKeychainService: String? = nil, apiKeychainAccount: String? = nil, server: ServerConfig? = nil) {
        self.id = id; self.provider = provider; self.label = label.isEmpty ? provider.title : label
        self.configDirMode = configDirMode; self.configDir = configDir; self.enabled = enabled; createdAt = Date()
        self.apiKeySource = apiKeySource; self.apiKeychainService = apiKeychainService; self.apiKeychainAccount = apiKeychainAccount
        self.server = server
    }
    public var displayName: String {
        let name = label.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty || name.caseInsensitiveCompare(provider.title) == .orderedSame { return provider.title }
        if [" - ", " — ", " · "].contains(where: { name.lowercased().hasPrefix(provider.title.lowercased() + $0) }) { return name }
        return provider.title + " - " + name
    }
    /// Whether a reading started for `other` still applies: a new name does not change its source.
    public func readsSameSource(as other: Self) -> Bool {
        var renamed = other
        renamed.label = label
        return renamed == self
    }
    public var resolvedConfigDir: URL {
        if configDirMode == .cliDefault { return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".\(provider.rawValue)") }
        // No folder yet in the editor, or missing from a restored file: an empty one, never another account's.
        return configDir ?? URL(fileURLWithPath: "/var/empty", isDirectory: true)
    }
    public var configPath: String { resolvedConfigDir.path.precomposedStringWithCanonicalMapping }
    public var environment: [String: String] {
        guard configDirMode != .cliDefault else { return [:] }
        switch provider {
        case .claude:
            var env = ["CLAUDE_CONFIG_DIR": configPath]
            if configDirMode == .dedicated { env["CLAUDE_SECURESTORAGE_CONFIG_DIR"] = configPath }
            return env
        case .codex: return ["CODEX_HOME": configPath]
        default: return [:]
        }
    }
    public var keychainService: String {
        keychainServiceOverride ?? KeychainServiceName.name(configDir: configDirMode == .cliDefault ? nil : configPath)
    }
}
public enum Severity: String, Codable, Sendable {
    case normal, warning, critical, blocked
    public static func threshold(_ percent: Double) -> Self {
        percent >= 100 ? .blocked : percent >= 95 ? .critical : percent >= 80 ? .warning : .normal
    }
}
public struct UsageWindow: Identifiable, Codable, Hashable, Sendable {
    public var id: String
    public var label: String
    public var group: String?
    public var percent: Double // Consumed quota as returned by the provider; presentation uses remainingPercent.
    public var resetsAt: Date?
    public var durationMinutes: Int?
    public var severity: Severity
    public var isActive: Bool
    public init(id: String, label: String, group: String? = nil, percent: Double, resetsAt: Date? = nil,
                durationMinutes: Int? = nil, severity: Severity? = nil, isActive: Bool = false) {
        self.id = id; self.label = label; self.group = group; self.percent = percent.isFinite ? percent : 0
        // A date beyond the year 9999 is a provider error, and may not fit the conversions to whole seconds.
        self.resetsAt = resetsAt.flatMap { abs($0.timeIntervalSince1970) < 253_402_300_800 ? $0 : nil }
        self.durationMinutes = durationMinutes
        self.severity = severity ?? .threshold(percent); self.isActive = isActive
    }
    public func unconfirmedReset(at now: Date) -> Bool { resetsAt.map { $0 <= now } ?? false }
    public func remainingPercent(at now: Date) -> Double { 100 - min(100, max(0, percent)) }
}
/// The Claude quota windows the menu bar can show, as chosen in the settings.
public enum ClaudeMenuBarWindow: String, CaseIterable, Sendable {
    case session, weekly, weeklyScoped, extraUsage
    public static let defaultSelection: Set<Self> = [.weekly, .weeklyScoped]
    /// nil for a window that matches no choice: unknown kinds, legacy non-weekly quotas, other providers.
    public init?(windowID: String) {
        if windowID.hasPrefix("claude:session:") { self = .session }
        else if windowID.hasPrefix("claude:weekly_all:") { self = .weekly }
        else if windowID.hasPrefix("claude:weekly_scoped:") { self = .weeklyScoped }
        else if windowID.hasPrefix("claude:extra_usage:") { self = .extraUsage }
        else { return nil }
    }
}
public struct AccountIdentity: Codable, Hashable, Sendable {
    public var email: String?
    public var plan: String?
    public var tier: String?
    public init(email: String? = nil, plan: String? = nil, tier: String? = nil) { self.email = email; self.plan = plan; self.tier = tier }
}
public enum IdentityComparison: Sendable { case same, different, incomparable }
public struct ProviderIdentity: Codable, Hashable, Sendable {
    public var accountId: String?
    public var orgId: String?
    public var email: String?
    public init(accountId: String? = nil, orgId: String? = nil, email: String? = nil) { self.accountId = accountId; self.orgId = orgId; self.email = email }
    public func compare(to other: Self) -> IdentityComparison {
        if let a = accountId, let b = other.accountId { return a == b ? .same : .different }
        if let a = orgId, let b = other.orgId, a != b { return .different }
        if let a = email, let b = other.email { return a == b ? .same : .different }
        return .incomparable
    }
    public func merging(_ other: Self) -> Self {
        Self(accountId: other.accountId ?? accountId, orgId: other.orgId ?? orgId, email: other.email ?? email)
    }
    public var hashed: Self { Self(accountId: accountId.map { digest($0, length: 16) }, orgId: orgId.map { digest($0, length: 16) }, email: email.map { digest($0, length: 16) }) }
}
public struct AccountUsage: Codable, Hashable, Sendable {
    public var accountId: UUID
    public var identity: AccountIdentity?
    public var windows: [UsageWindow]
    public var fetchedAt: Date
    public var source: String
    public var providerIdentity: ProviderIdentity
    public var balances: [Balance]?
    public var balanceAvailable: Bool?
    public var subscriptionCredits: SubscriptionCredits?
    /// Per-source reading of a server account; nil for every other provider.
    public var server: ServerSnapshot?
    public init(accountId: UUID, identity: AccountIdentity? = nil, windows: [UsageWindow], fetchedAt: Date = Date(), source: String, providerIdentity: ProviderIdentity = .init(), balances: [Balance]? = nil, balanceAvailable: Bool? = nil, subscriptionCredits: SubscriptionCredits? = nil, server: ServerSnapshot? = nil) {
        self.accountId = accountId; self.identity = identity; self.windows = windows; self.fetchedAt = fetchedAt; self.source = source; self.providerIdentity = providerIdentity
        self.balances = balances; self.balanceAvailable = balanceAvailable; self.server = server
        self.subscriptionCredits = subscriptionCredits
    }
    public var representative: UsageWindow? {
        windows.first(where: \.isActive) ?? windows.enumerated().sorted {
            if $0.element.percent != $1.element.percent { return $0.element.percent > $1.element.percent }
            if $0.element.durationMinutes != $1.element.durationMinutes { return ($0.element.durationMinutes ?? .max) < ($1.element.durationMinutes ?? .max) }
            return $0.offset < $1.offset
        }.first?.element
    }
    public func remainingPercent(at now: Date) -> Double? { windows.map { $0.remainingPercent(at: now) }.min() }
    public func hasUnconfirmedReset(at now: Date) -> Bool { windows.contains { $0.unconfirmedReset(at: now) } }
    /// Any unconfirmed window makes the account minimum provisional, even if another window is lower.
    public func remainingPercentText(at now: Date) -> String? {
        guard let percent = remainingPercent(at: now) else { return nil }
        return (hasUnconfirmedReset(at: now) ? "≈" : "") + "\(Int(percent.rounded()))%"
    }
    /// Claude: one value per chosen window, in the panel's order. Other providers, or no chosen window available: the lowest remaining value.
    public func menuBarValues(provider: Provider, claudeWindows: Set<ClaudeMenuBarWindow>, at now: Date) -> [MenuBarValue] {
        guard !windows.isEmpty else { return [] }
        if provider == .claude {
            let chosen = windows.filter { window in
                guard let kind = ClaudeMenuBarWindow(windowID: window.id) else { return false }
                return claudeWindows.contains(kind)
            }
            if !chosen.isEmpty {
                return chosen.map { window in
                    let remaining = window.remainingPercent(at: now)
                    let unconfirmed = window.unconfirmedReset(at: now)
                    let blocked = window.severity == .blocked
                    return MenuBarValue(text: (unconfirmed ? "≈" : "") + "\(Int(remaining.rounded()))%",
                                        remaining: remaining, label: window.displayLabel(),
                                        unconfirmed: unconfirmed, blocked: blocked,
                                        tone: Self.menuBarTone(remaining: remaining, blocked: blocked),
                                        windowID: window.id)
                }
            }
        }
        // The lowest remaining value, with the account-wide flags: the current display for every
        // other provider, and the Claude fallback when no chosen window is available.
        let remaining = remainingPercent(at: now)!
        let unconfirmed = hasUnconfirmedReset(at: now)
        let blocked = windows.contains { $0.severity == .blocked }
        return [MenuBarValue(text: remainingPercentText(at: now) ?? "—", remaining: remaining, label: nil,
                             unconfirmed: unconfirmed, blocked: blocked,
                             tone: Self.menuBarTone(remaining: remaining, blocked: blocked))]
    }
    private static func menuBarTone(remaining: Double, blocked: Bool) -> MenuBarTone {
        blocked || remaining <= 5 ? .critical : remaining <= 20 ? .warning : .normal
    }
}
public enum MenuBarTone: Sendable { case normal, warning, critical }
/// One value shown in the menu bar for an account.
public struct MenuBarValue: Hashable, Sendable {
    public var text: String        // "31%", "≈31%"
    public var remaining: Double   // 0...100, not rounded
    public var label: String?      // window label when the account shows one value per window; nil for the account minimum
    public var unconfirmed: Bool   // a reset time passed without a new value
    public var blocked: Bool
    public var tone: MenuBarTone   // critical if blocked or remaining <= 5, warning if remaining <= 20, else normal
    public var windowID: String? = nil
}

/// Local display preferences follow a field even when its label or value changes.
public enum MenuBarField: Hashable, Sendable {
    case minimum, window(String), credits, balance

    fileprivate var key: String {
        switch self {
        case .minimum: "minimum"
        case .window(let id): "window:" + id
        case .credits: "credits"
        case .balance: "balance"
        }
    }
}
public enum AccountState: Hashable, Sendable {
    case renewing(AccountUsage?), renewalPending(AccountUsage?), permissionRequired
    case ok(AccountUsage), stale(AccountUsage, reason: String), needsLogin, tokenInvalid(AccountUsage?), cliMissing(Provider), error(String, AccountUsage?)
    public var usage: AccountUsage? {
        switch self { case .ok(let u), .stale(let u, _): u; case .tokenInvalid(let u), .renewing(let u), .renewalPending(let u), .error(_, let u): u; default: nil }
    }
    public var message: String? {
        switch self {
        case .renewing: L("Renouvellement en cours…")
        case .renewalPending: L("Renouvellement au prochain rafraîchissement")
        case .permissionRequired: ErrorKind.permissionRequired.message
        case .ok: nil
        case .stale(_, let reason), .error(let reason, _): reason
        case .needsLogin: L("Connexion requise")
        case .tokenInvalid: L("Jeton expiré ou rejeté : reconnectez-vous")
        case .cliMissing(let p): p.title + " — " + L("CLI introuvable")
        }
    }
    public var isRenewing: Bool { if case .renewing = self { true } else { false } }
    /// The last reading failed for a reason that another attempt may solve.
    public var offersCheck: Bool {
        switch self { case .ok, .renewing, .renewalPending, .permissionRequired: false; default: true }
    }
    /// Old values after a timeout, an outage or a restart: the session itself was not refused.
    public var offersReconnect: Bool {
        if case .stale = self { false } else { offersCheck }
    }
    public var isOK: Bool { if case .ok = self { true } else { false } }
    public var category: String {
        switch self { case .renewing: "renewing"; case .renewalPending: "renewalPending"; case .permissionRequired: "permissionRequired"; case .ok: "ok"; case .stale: "stale"; case .needsLogin: "needsLogin"; case .tokenInvalid: "tokenInvalid"; case .cliMissing: "cliMissing"; case .error: "error" }
    }
}
public enum ErrorKind: String, Error, Codable, Sendable {
    case serverLimit, serverPath, serverOffline
    case timeout, process, malformed, network, needsLogin, tokenInvalid, missingScope, policy, rateLimited, server, cancelled, storage, invalidConfig, quotaUnavailable, accessDenied, permissionRequired, keyMissing, keyInvalid
    public var message: String {
        switch self {
        case .serverLimit: L("Limite de mesures dépassée")
        case .serverPath: L("Chemin introuvable")
        case .serverOffline: L("Serveur hors ligne")
        case .timeout: L("Délai dépassé")
        case .process: L("Le CLI a échoué")
        case .malformed: L("Réponse du fournisseur non reconnue")
        case .network: L("Réseau indisponible")
        case .needsLogin: L("Connexion requise")
        case .tokenInvalid: L("Jeton expiré ou rejeté : reconnectez-vous")
        case .missingScope: L("Jeton sans portée profil : reconnectez-vous avec claude auth login")
        case .permissionRequired: L("Autorisez la lecture des quotas Cursor dans les réglages du compte.")
        case .accessDenied: L("Accès refusé par le fournisseur")
        case .policy: L("Accès refusé par le fournisseur — pause de 6 h")
        case .rateLimited: L("Trop de requêtes — nouvelle tentative différée")
        case .server: L("Fournisseur temporairement indisponible")
        case .cancelled: L("Opération annulée")
        case .storage: L("Impossible de lire ou écrire les réglages")
        case .quotaUnavailable: L("Quota d’abonnement indisponible pour cette session CLI")
        case .invalidConfig: L("Dossier de configuration invalide ou déjà utilisé")
        case .keyMissing: L("Clé API introuvable dans le trousseau")
        case .keyInvalid: L("Clé API refusée par le fournisseur")
        }
    }
}
public struct ProviderFailure: Error, Sendable {
    public var kind: ErrorKind
    public var retryAfter: TimeInterval?
    public var identity: ProviderIdentity?
    public init(_ kind: ErrorKind, retryAfter: TimeInterval? = nil, identity: ProviderIdentity? = nil) { self.kind = kind; self.retryAfter = retryAfter; self.identity = identity }
}
public struct Settings: Codable, Equatable, Sendable {
    public var interval: TimeInterval = 300
    public var showPercent = true
    private var showMenuBarColors: Bool?
    public var menuBarColorsEnabled: Bool {
        get { showMenuBarColors ?? true }
        set { showMenuBarColors = newValue }
    }
    public var showSubscriptionCredits: Bool?
    public var subscriptionCreditsEnabled: Bool {
        get { showSubscriptionCredits ?? true }
        set { showSubscriptionCredits = newValue }
    }
    public func visibleCredits(_ usage: AccountUsage?) -> SubscriptionCredits? {
        subscriptionCreditsEnabled ? usage?.subscriptionCredits : nil
    }
    public var notify80 = false
    public var notify100 = false
    public var perAccountMenu = false
    private var hiddenMenuBarValues: [String: [String]]?

    public func showsInMenuBar(_ field: MenuBarField, for account: UUID) -> Bool {
        hiddenMenuBarValues?[account.uuidString]?.contains(field.key) != true
    }

    public mutating func setMenuBarVisibility(_ visible: Bool, of field: MenuBarField, for account: UUID) {
        var hidden = Set(hiddenMenuBarValues?[account.uuidString] ?? [])
        if visible { hidden.remove(field.key) } else { hidden.insert(field.key) }
        if hidden.isEmpty {
            resetMenuBarVisibility(for: account)
        } else {
            if hiddenMenuBarValues == nil { hiddenMenuBarValues = [:] }
            hiddenMenuBarValues?[account.uuidString] = hidden.sorted()
        }
    }

    public mutating func resetMenuBarVisibility(for account: UUID) {
        hiddenMenuBarValues?[account.uuidString] = nil
        if hiddenMenuBarValues?.isEmpty == true { hiddenMenuBarValues = nil }
    }

    public var extraUsage = false
    public var language = AppLanguage.systemSetting
    public var claudeBinary = ""
    public var codexBinary = ""
    public var additionalBinaries: [String: String]?
    // Stored as strings so an unknown value from a future version does not break decoding; nil means the default selection.
    public var claudeMenuBarWindows: [String]?
    public var claudeMenuBarSelection: Set<ClaudeMenuBarWindow> {
        get { claudeMenuBarWindows.map { Set($0.compactMap(ClaudeMenuBarWindow.init(rawValue:))) } ?? ClaudeMenuBarWindow.defaultSelection }
        set { claudeMenuBarWindows = ClaudeMenuBarWindow.allCases.filter(newValue.contains).map(\.rawValue) }
    }
    /// The chosen windows, without extra credits while they are not fetched.
    public var claudeMenuBarWindowsShown: Set<ClaudeMenuBarWindow> {
        extraUsage ? claudeMenuBarSelection : claudeMenuBarSelection.subtracting([.extraUsage])
    }
    public init() {}
    public func binaryOverride(_ provider: Provider) -> String? {
        let value = provider == .claude ? claudeBinary : provider == .codex ? codexBinary : additionalBinaries?[provider.rawValue] ?? ""
        return value.isEmpty ? nil : value
    }
}
public enum KeychainServiceName {
    public static func name(configDir: String?, secureStorageDir: String? = nil) -> String {
        let dir = secureStorageDir ?? configDir
        guard let dir, !(secureStorageDir != nil && dir.isEmpty) else { return "Claude Code-credentials" }
        return "Claude Code-credentials-" + digest(dir.precomposedStringWithCanonicalMapping, length: 8)
    }
}
