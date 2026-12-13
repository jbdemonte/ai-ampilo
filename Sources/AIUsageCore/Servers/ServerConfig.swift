import Foundation

/// How a server account reads its measurements.
public enum ServerMode: String, Codable, CaseIterable, Sendable {
    /// Reads `v1/models` and `metrics` independently; one usable source suffices.
    case automatic
    /// Reads only `v1/models` (OpenAI-compatible model list).
    case openAIModels
    /// Reads only the metrics exposition (vLLM profile or custom counter names).
    case prometheus
    /// Reads only a custom JSON path following the v1 contract.
    case customJSON
}

/// Which counter names and model label a metrics source uses.
public enum MetricsProfile: String, Codable, Sendable {
    case vllm
    case custom
}

/// One endpoint a server account reads, with its role.
public enum ServerSourceKind: String, Codable, CaseIterable, Sendable {
    case models, metrics, json
}

/// The normalized origin of a server URL: scheme, lowercased host, effective port.
/// Used for the shared 429 pauses and the Keychain reference; never logged or displayed raw.
public struct ServerOrigin: Hashable, Sendable {
    public var scheme: String
    public var host: String
    public var port: Int
    public init(scheme: String, host: String, port: Int) {
        self.scheme = scheme; self.host = host; self.port = port
    }
    public static func of(_ url: URL) -> ServerOrigin? {
        guard let scheme = url.scheme?.lowercased(), let host = url.host?.lowercased(), !host.isEmpty else { return nil }
        let port = url.port ?? (scheme == "https" ? 443 : 80)
        return ServerOrigin(scheme: scheme, host: ServerURLValidator.unbracketed(host), port: port)
    }
    /// A stable, non-secret identifier of the origin for fingerprints. Not for logs.
    public var fingerprint: String { "\(scheme)|\(host)|\(port)" }
}

/// The connection settings of a server account, stored on the account (never a secret).
public struct ServerConfig: Codable, Hashable, Sendable {
    public static let defaultJSONPath = "usage.json"
    public static let defaultMetricsPath = "metrics"
    /// Reserved Keychain service for server keys, distinct from the DeepSeek one.
    public static let keychainService = "com.jbd.AIUsage.server"

    public var baseURL: String
    public var mode: ServerMode
    /// Send `Authorization: Bearer` on the displayed paths only when a key exists.
    public var bearer: Bool
    public var jsonPath: String
    public var metricsPath: String
    public var profile: MetricsProfile
    /// Custom counter names (ASCII, distinct, at least one) and the model label, for `.custom`.
    public var inputCounter: String
    public var outputCounter: String
    public var modelLabel: String

    public init(baseURL: String, mode: ServerMode = .automatic, bearer: Bool = false,
                jsonPath: String = ServerConfig.defaultJSONPath, metricsPath: String = ServerConfig.defaultMetricsPath,
                profile: MetricsProfile = .vllm, inputCounter: String = "", outputCounter: String = "", modelLabel: String = "") {
        self.baseURL = baseURL; self.mode = mode; self.bearer = bearer
        self.jsonPath = jsonPath; self.metricsPath = metricsPath; self.profile = profile
        self.inputCounter = inputCounter; self.outputCounter = outputCounter; self.modelLabel = modelLabel
    }

    private enum CodingKeys: String, CodingKey {
        case baseURL, mode, bearer, jsonPath, metricsPath, profile, inputCounter, outputCounter, modelLabel
    }

    public init(from decoder: Decoder) throws {
        do {
            try self.init(validating: decoder)
        } catch {
            // Keep the account removable without letting malformed settings enable any request.
            self.init(baseURL: "")
        }
    }

    private init(validating decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        baseURL = try values.decode(String.self, forKey: .baseURL)
        mode = try values.decode(ServerMode.self, forKey: .mode)
        bearer = try values.decodeIfPresent(Bool.self, forKey: .bearer) ?? false
        jsonPath = try values.decodeIfPresent(String.self, forKey: .jsonPath) ?? Self.defaultJSONPath
        metricsPath = try values.decodeIfPresent(String.self, forKey: .metricsPath) ?? Self.defaultMetricsPath
        profile = try values.decodeIfPresent(MetricsProfile.self, forKey: .profile) ?? .vllm
        inputCounter = try values.decodeIfPresent(String.self, forKey: .inputCounter) ?? ""
        outputCounter = try values.decodeIfPresent(String.self, forKey: .outputCounter) ?? ""
        modelLabel = try values.decodeIfPresent(String.self, forKey: .modelLabel) ?? ""
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(baseURL, forKey: .baseURL)
        try values.encode(mode, forKey: .mode)
        try values.encode(bearer, forKey: .bearer)
        try values.encode(jsonPath, forKey: .jsonPath)
        try values.encode(metricsPath, forKey: .metricsPath)
        try values.encode(profile, forKey: .profile)
        try values.encode(inputCounter, forKey: .inputCounter)
        try values.encode(outputCounter, forKey: .outputCounter)
        try values.encode(modelLabel, forKey: .modelLabel)
    }

    public var usesMetrics: Bool { mode == .automatic || mode == .prometheus }
    public var usesModels: Bool { mode == .automatic || mode == .openAIModels }

    /// The validated base URL, rejecting credentials, query, fragment, traversal and plain HTTP
    /// outside the literal loopback addresses.
    public var validatedBase: URL {
        get throws { try ServerURLValidator.base(baseURL) }
    }

    /// The exact URLs this configuration reads, in a stable order, with their roles.
    /// Throws `.invalidConfig` when the configuration is not valid.
    public func effectiveURLs() throws -> [(kind: ServerSourceKind, url: URL)] {
        let base = try validatedBase
        let metrics = usesMetrics ? try ServerURLValidator.relative(metricsPath, fallback: Self.defaultMetricsPath) : ""
        switch mode {
        case .automatic:
            return [( .models, try ServerURLValidator.join(base, "v1/models")),
                    ( .metrics, try ServerURLValidator.join(base, metrics))]
        case .openAIModels:
            return [( .models, try ServerURLValidator.join(base, "v1/models"))]
        case .prometheus:
            return [( .metrics, try ServerURLValidator.join(base, metrics))]
        case .customJSON:
            let json = try ServerURLValidator.relative(jsonPath, fallback: Self.defaultJSONPath)
            return [( .json, try ServerURLValidator.join(base, json))]
        }
    }

    /// The normalized origin every effective URL must share; nil when the configuration is invalid.
    public var origin: ServerOrigin? {
        guard let base = try? validatedBase, let origin = ServerOrigin.of(base) else { return nil }
        return origin
    }

    /// True when the validated base points at a literal loopback address (IPv4 or IPv6, with or
    /// without brackets): such a server stays readable while the network path is unsatisfied.
    public var isLoopbackBase: Bool {
        guard let base = try? validatedBase, let host = base.host else { return false }
        return ServerURLValidator.isLiteralLoopback(ServerURLValidator.unbracketed(host))
    }

    /// True when the path prefix already ends with `/v1` while the mode discovers models:
    /// the widget still reads `<prefix>/v1/models`, so the editor warns the user.
    public var prefixAlreadyEndsWithV1: Bool {
        (try? validatedBase).map { $0.path.hasSuffix("/v1") || $0.path.hasSuffix("/v1/") } ?? false
    }

    /// The Keychain account name: the UUID, a version, and the SHA-256 of the ordered effective
    /// URLs and the mode. Non-secret; kept on the account and verified before any read.
    public static func keychainAccount(uuid: UUID, config: ServerConfig) throws -> String {
        let urls = try config.effectiveURLs().map { $0.url.absoluteString }.sorted()
        let material = urls.joined(separator: "\n") + "\n" + config.mode.rawValue
        return uuid.uuidString.lowercased() + "-v1-" + digest(material)
    }
}

/// Input validation for server addresses and relative paths. Errors are localized at display.
public enum ServerURLValidator {
    /// Only the literal loopback addresses may use plain HTTP, and only over a direct connection.
    public static func isLiteralLoopback(_ host: String) -> Bool {
        host == "127.0.0.1" || host == "::1"
    }

    /// Strips the brackets an IPv6 literal may carry (`[::1]` → `::1`).
    static func unbracketed(_ host: String) -> String {
        host.count >= 2 && host.hasPrefix("[") && host.hasSuffix("]")
            ? String(host.dropFirst().dropLast())
            : host
    }

    public static func base(_ raw: String) throws -> URL {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.contains(where: { $0.isNewline }), !trimmed.contains("\\"), !trimmed.utf8.contains(0), !trimmed.contains(where: { $0.isWhitespace || $0.isNewline }),
              let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = components.percentEncodedHost ?? components.host, !host.isEmpty,
              !host.contains("%"), // no percent escapes in the host: only plain literals are accepted
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil,
              (1...65535).contains(components.port ?? 443), !components.path.contains("%"), !components.path.contains("\\"), !components.path.utf8.contains(0), !components.path.split(separator: "/").contains(".."),
              scheme == "https" || isLiteralLoopback(Self.unbracketed(host)) else {
            throw ErrorKind.invalidConfig
        }
        guard let url = components.url, url.scheme != nil, url.host != nil else { throw ErrorKind.invalidConfig }
        return url
    }

    /// A path relative to the prefix: no leading slash, no scheme, no query, no fragment,
    /// no traversal, no NUL. Empty falls back to the default.
    public static func relative(_ path: String, fallback: String) throws -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        let value = trimmed.isEmpty ? fallback : trimmed
        guard !value.isEmpty, !value.utf8.contains(0),
              !value.hasPrefix("/"), !value.hasPrefix("//"),
              !value.contains("%"), !value.contains(":"), !value.contains("@"), !value.contains("?"),
              !value.contains("#"), !value.contains("\\"),
              !value.split(separator: "/").contains(".."),
              !value.contains(where: { $0.isWhitespace || $0.isNewline }) else {
            throw ErrorKind.invalidConfig
        }
        return value
    }

    /// Joins a validated base with a validated relative path, without doubling slashes,
    /// keeping the same origin.
    public static func join(_ base: URL, _ relative: String) throws -> URL {
        guard var components = URLComponents(url: base, resolvingAgainstBaseURL: false),
              components.user == nil, components.password == nil else { throw ErrorKind.invalidConfig }
        let basePath = components.path
        let normalized = basePath.hasSuffix("/") ? String(basePath.dropLast()) : basePath
        components.path = normalized + "/" + relative
        guard let url = components.url, url.scheme == base.scheme, url.host == base.host,
              url.port == base.port, url.user == nil, url.query == nil, url.fragment == nil else {
            throw ErrorKind.invalidConfig
        }
        return url
    }
}
