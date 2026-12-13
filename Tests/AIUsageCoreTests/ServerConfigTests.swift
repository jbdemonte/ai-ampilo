import Foundation
import Testing
@testable import AIUsageCore

private func serverAccount(_ config: ServerConfig, id: UUID = UUID()) -> Account {
    Account(id: id, provider: .server, label: "Test", server: config)
}

@Suite struct ServerURLValidationTests {
    @Test func validBases() throws {
        // HTTPS anywhere, plain HTTP only for the literal loopback addresses.
        _ = try ServerURLValidator.base("https://example.com")
        _ = try ServerURLValidator.base("https://example.com:8443/api")
        _ = try ServerURLValidator.base("http://127.0.0.1:8384")
        _ = try ServerURLValidator.base("http://[::1]:9090/v1")
        // Surrounding whitespace is trimmed.
        _ = try ServerURLValidator.base("  https://example.com  ")
    }

    @Test func plainHTTPOutsideLiteralLoopbackIsRefused() {
        for raw in ["http://example.com", "http://localhost:8080", "http://192.168.1.10:8080",
                    "http://127.0.0.2", "http://[::2]", "http://server.local:8080"] {
            #expect(throws: ErrorKind.invalidConfig) { _ = try ServerURLValidator.base(raw) }
        }
    }

    @Test func malformedURLsAreRefused() {
        for raw in ["ftp://example.com", "example.com", "https://", "https:///path",
                    "https://user:pass@example.com", "https://example.com/a?b=c",
                    "https://example.com/#frag", "https://example.com/../secret",
                    "https://exa mple.com", "https://exa\n", "https://exa\u{0}mple.com",
                    "https://ex%7Ample.com"] {
            #expect(throws: ErrorKind.invalidConfig) { _ = try ServerURLValidator.base(raw) }
        }
    }

    @Test func loopbackDetectionAcceptsIPv4AndBracketedIPv6() {
        #expect(ServerURLValidator.isLiteralLoopback("127.0.0.1"))
        #expect(ServerURLValidator.isLiteralLoopback("::1"))
        #expect(!ServerURLValidator.isLiteralLoopback("127.0.0.2"))
        #expect(!ServerURLValidator.isLiteralLoopback("localhost"))
        #expect(ServerURLValidator.unbracketed("[::1]") == "::1")
        #expect(ServerURLValidator.unbracketed("127.0.0.1") == "127.0.0.1")
    }

    @Test func relativePathsAreValidated() throws {
        #expect(try ServerURLValidator.relative("usage.json", fallback: "d") == "usage.json")
        #expect(try ServerURLValidator.relative("a/b.json", fallback: "d") == "a/b.json")
        // Empty falls back to the default.
        #expect(try ServerURLValidator.relative("", fallback: "usage.json") == "usage.json")
        #expect(try ServerURLValidator.relative("   ", fallback: "metrics") == "metrics")
        for bad in ["/absolute", "//host", "a:b", "a@b", "a?b", "a#b", "a\\b", "a/../b", "a b",
                    "a\u{0}b", "a\nb"] {
            #expect(throws: ErrorKind.invalidConfig) {
                _ = try ServerURLValidator.relative(bad, fallback: "x")
            }
        }
    }

    @Test func metricAndLabelNamesAreASCIIValid() throws {
        #expect(try ServerURLValidator.metricName("vllm:prompt_tokens_total") == "vllm:prompt_tokens_total")
        #expect(try ServerURLValidator.metricName("_x9") == "_x9")
        #expect(throws: ErrorKind.invalidConfig) { _ = try ServerURLValidator.metricName("9bad") }
        #expect(throws: ErrorKind.invalidConfig) { _ = try ServerURLValidator.metricName("bad-name") }
        #expect(throws: ErrorKind.invalidConfig) { _ = try ServerURLValidator.metricName("") }
        #expect(throws: ErrorKind.invalidConfig) { _ = try ServerURLValidator.metricName("métrique") }
        #expect(try ServerURLValidator.labelName("model_name") == "model_name")
        #expect(throws: ErrorKind.invalidConfig) { _ = try ServerURLValidator.labelName("9label") }
        #expect(throws: ErrorKind.invalidConfig) { _ = try ServerURLValidator.labelName("model-name") }
        #expect(throws: ErrorKind.invalidConfig) { _ = try ServerURLValidator.labelName("") }
    }
}

@Suite struct ServerConfigTests {
    @Test func effectiveURLsPerMode() throws {
        let automatic = ServerConfig(baseURL: "https://srv.example/api")
        let urls = try automatic.effectiveURLs()
        #expect(urls.map(\.kind) == [.models, .metrics])
        #expect(urls[0].url.absoluteString == "https://srv.example/api/v1/models")
        #expect(urls[1].url.absoluteString == "https://srv.example/api/metrics")

        let models = ServerConfig(baseURL: "https://srv.example", mode: .openAIModels)
        #expect(try models.effectiveURLs().map(\.kind) == [.models])

        let prometheus = ServerConfig(baseURL: "https://srv.example", mode: .prometheus, metricsPath: "my-metrics")
        let metricsOnly = try prometheus.effectiveURLs()
        #expect(metricsOnly.map(\.kind) == [.metrics])
        #expect(metricsOnly[0].url.absoluteString == "https://srv.example/my-metrics")

        let custom = ServerConfig(baseURL: "https://srv.example", mode: .customJSON, jsonPath: "stats.json")
        let jsonOnly = try custom.effectiveURLs()
        #expect(jsonOnly.map(\.kind) == [.json])
        #expect(jsonOnly[0].url.absoluteString == "https://srv.example/stats.json")
    }

    @Test func joinNeverDoublesSlashes() throws {
        let trailing = ServerConfig(baseURL: "https://srv.example/", mode: .openAIModels)
        #expect(try trailing.effectiveURLs()[0].url.absoluteString == "https://srv.example/v1/models")
        let rooted = ServerConfig(baseURL: "http://127.0.0.1:8384", mode: .openAIModels)
        #expect(try rooted.effectiveURLs()[0].url.absoluteString == "http://127.0.0.1:8384/v1/models")
        let deep = ServerConfig(baseURL: "https://srv.example/a/b/", mode: .openAIModels)
        #expect(try deep.effectiveURLs()[0].url.absoluteString == "https://srv.example/a/b/v1/models")
    }

    @Test func prefixEndingWithV1IsDetected() throws {
        #expect(ServerConfig(baseURL: "https://srv.example/v1").prefixAlreadyEndsWithV1)
        #expect(ServerConfig(baseURL: "https://srv.example/v1/").prefixAlreadyEndsWithV1)
        #expect(!ServerConfig(baseURL: "https://srv.example/v2").prefixAlreadyEndsWithV1)
        #expect(!ServerConfig(baseURL: "https://srv.example").prefixAlreadyEndsWithV1)
        // The widget still reads <prefix>/v1/models even when the prefix ends with /v1.
        let config = ServerConfig(baseURL: "https://srv.example/v1", mode: .openAIModels)
        #expect(try config.effectiveURLs()[0].url.absoluteString == "https://srv.example/v1/v1/models")
    }

    @Test func invalidConfigHasNoEffectiveURLs() {
        let config = ServerConfig(baseURL: "http://example.com", mode: .automatic)
        #expect(throws: ErrorKind.invalidConfig) { _ = try config.effectiveURLs() }
        #expect(config.origin == nil)
        #expect(!config.isLoopbackBase)
    }

    @Test func originNormalizesSchemeHostAndEffectivePort() throws {
        let config = ServerConfig(baseURL: "https://EXAMPLE.com:443/api")
        #expect(config.origin == ServerOrigin(scheme: "https", host: "example.com", port: 443))
        let local = ServerConfig(baseURL: "http://127.0.0.1:8384")
        #expect(local.origin == ServerOrigin(scheme: "http", host: "127.0.0.1", port: 8384))
        #expect(local.isLoopbackBase)
        let v6 = ServerConfig(baseURL: "http://[::1]:9090")
        #expect(v6.origin == ServerOrigin(scheme: "http", host: "::1", port: 9090))
        #expect(v6.isLoopbackBase)
        // Default ports are applied by normalization, not by the URL itself.
        #expect(ServerOrigin.of(URL(string: "https://example.com")!)?.port == 443)
        #expect(ServerOrigin.of(URL(string: "http://example.com")!)?.port == 80)
        #expect(ServerOrigin.of(URL(string: "http://127.0.0.1:8384")!)?.fingerprint == "http|127.0.0.1|8384")
    }

    @Test func keychainAccountBindsUUIDURLsAndMode() throws {
        let uuid = UUID()
        let config = ServerConfig(baseURL: "https://srv.example/api", mode: .automatic)
        let account = try ServerConfig.keychainAccount(uuid: uuid, config: config)
        // Stable, and names the UUID plus a fingerprint of the ordered URLs and the mode.
        #expect(try ServerConfig.keychainAccount(uuid: uuid, config: config) == account)
        #expect(account.hasPrefix(uuid.uuidString.lowercased() + "-v1-"))
        // Changing the address or the mode orphans the stored reference.
        let moved = ServerConfig(baseURL: "https://other.example/api", mode: .automatic)
        #expect(try ServerConfig.keychainAccount(uuid: uuid, config: moved) != account)
        let changedMode = ServerConfig(baseURL: "https://srv.example/api", mode: .prometheus)
        #expect(try ServerConfig.keychainAccount(uuid: uuid, config: changedMode) != account)
        // Several accounts may point at the same address: each keeps its own UUID-bound item.
        let second = try ServerConfig.keychainAccount(uuid: UUID(), config: config)
        #expect(second != account)
    }

    @Test func codableRoundTripAndLegacyDefaults() throws {
        let config = ServerConfig(baseURL: "http://127.0.0.1:8384", mode: .customJSON, bearer: true,
                                  jsonPath: "usage.json", metricsPath: "metrics", profile: .vllm,
                                  inputCounter: "", outputCounter: "out_tokens", modelLabel: "model")
        let data = try JSONEncoder().encode(config)
        #expect(try JSONDecoder().decode(ServerConfig.self, from: data) == config)
        // A stored config written before the custom fields existed still decodes with defaults.
        let legacy = Data(#"{"baseURL":"https://srv.example","mode":"automatic"}"#.utf8)
        let decoded = try JSONDecoder().decode(ServerConfig.self, from: legacy)
        #expect(decoded.bearer == false)
        #expect(decoded.jsonPath == ServerConfig.defaultJSONPath)
        #expect(decoded.metricsPath == ServerConfig.defaultMetricsPath)
        #expect(decoded.profile == .vllm)
        #expect(decoded.inputCounter == "" && decoded.outputCounter == "" && decoded.modelLabel == "")
    }

    @Test func modeCapabilities() {
        #expect(ServerConfig(baseURL: "https://x.test").usesModels)
        #expect(ServerConfig(baseURL: "https://x.test").usesMetrics)
        let models = ServerConfig(baseURL: "https://x.test", mode: .openAIModels)
        #expect(models.usesModels && !models.usesMetrics)
        let prometheus = ServerConfig(baseURL: "https://x.test", mode: .prometheus)
        #expect(!prometheus.usesModels && prometheus.usesMetrics)
        let custom = ServerConfig(baseURL: "https://x.test", mode: .customJSON)
        #expect(!custom.usesModels && !custom.usesMetrics)
    }

    @Test func serverAccountsAllowSeveralUUIDsOnTheSameAddress() throws {
        let config = ServerConfig(baseURL: "http://127.0.0.1:8384")
        let first = serverAccount(config, id: UUID())
        let second = serverAccount(config, id: UUID())
        // No config-directory conflict: server accounts are exempt from the shared-directory rule.
        let paths = AppPaths(root: FileManager.default.temporaryDirectory
            .appendingPathComponent("ServerConfigTests-\(UUID().uuidString)", isDirectory: true))
        try paths.validate(first, among: [first, second])
        try paths.validate(second, among: [first, second])
        try? FileManager.default.removeItem(at: paths.root)
    }

    @Test func metricsSelectionProfiles() throws {
        let vllm = try MetricsSelection.forConfig(ServerConfig(baseURL: "https://x.test", mode: .prometheus))
        #expect(vllm.input == "vllm:prompt_tokens_total")
        #expect(vllm.output == "vllm:generation_tokens_total")
        #expect(vllm.modelLabel == "model_name")
        // An output-only custom profile is valid.
        let outputOnly = try MetricsSelection.forConfig(ServerConfig(
            baseURL: "https://x.test", mode: .prometheus, profile: .custom, outputCounter: "out_tokens_total",
            modelLabel: "model"))
        #expect(outputOnly.input == nil)
        #expect(outputOnly.output == "out_tokens_total")
        #expect(outputOnly.modelLabel == "model")
        // Both counters empty, or the same counter twice, are invalid.
        #expect(throws: ErrorKind.invalidConfig) {
            _ = try MetricsSelection.forConfig(ServerConfig(baseURL: "https://x.test", mode: .prometheus,
                                                            profile: .custom))
        }
        #expect(throws: ErrorKind.invalidConfig) {
            _ = try MetricsSelection.forConfig(ServerConfig(baseURL: "https://x.test", mode: .prometheus,
                                                            profile: .custom, inputCounter: "same",
                                                            outputCounter: "same"))
        }
        // A non-ASCII counter name is invalid.
        #expect(throws: ErrorKind.invalidConfig) {
            _ = try MetricsSelection.forConfig(ServerConfig(baseURL: "https://x.test", mode: .prometheus,
                                                            profile: .custom, inputCounter: "entrée"))
        }
    }
}
