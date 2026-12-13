import Foundation
import CryptoKit

// MARK: - Shared vocabulary

public enum TokenDirection: String, Codable, CaseIterable, Sendable {
    case input, output
    /// Stable byte order, used to sort readings before comparison and writing.
    public var sortKey: String { rawValue }
}

/// The data a producer guarantees: `server` for the whole machine, `personal` when the producer
/// documents individual data. Never inferred from the presence of a key.
public enum ServerScope: String, Codable, Sendable { case server, personal }

/// Per-source state of the last reading. `stale` keeps the previous dated values; `notExposed`
/// and `error` record nothing new.
public enum ServerSourceState: String, Codable, Sendable {
    case success, notExposed, stale, error
}

/// One cumulative counter reading. `model == nil` is the global "Serveur entier" series, distinct
/// from any literal model name. `fingerprint` identifies a Prometheus series (128-bit SHA-256,
/// base64) and is nil for JSON sources, whose identity is (name, direction, scope).
public struct ServerCounterReading: Codable, Hashable, Sendable {
    public var model: String?
    public var direction: TokenDirection
    public var fingerprint: String?
    public var value: UInt64

    public init(model: String?, direction: TokenDirection, fingerprint: String? = nil, value: UInt64) {
        self.model = model; self.direction = direction; self.fingerprint = fingerprint; self.value = value
    }

    /// Sorts by identity: global series first, then model name by UTF-8 bytes, direction, fingerprint.
    public static func sorted(_ readings: [ServerCounterReading]) -> [ServerCounterReading] {
        readings.sorted { a, b in
            if a.model != b.model {
                if a.model == nil { return true }
                if b.model == nil { return false }
                let ab = Array(a.model!.utf8)
                let bb = Array(b.model!.utf8)
                return ab.lexicographicallyPrecedes(bb)
            }
            if a.direction != b.direction { return a.direction.sortKey < b.direction.sortKey }
            return (a.fingerprint ?? "") < (b.fingerprint ?? "")
        }
    }

    /// The identity used to compare two readings: (model, direction, fingerprint).
    public var identity: String {
        (model ?? "\u{0}global") + "\u{1}" + direction.sortKey + "\u{1}" + (fingerprint ?? "")
    }
}

/// The cumulative counters of one reading, with the scope and the optional generation
/// (`process_start_time_seconds`). Readings are sorted by identity before comparison and writing.
public struct ServerCounters: Codable, Hashable, Sendable {
    public var scope: ServerScope
    public var generation: String?
    public var readings: [ServerCounterReading]

    public init(scope: ServerScope = .server, generation: String? = nil, readings: [ServerCounterReading]) {
        self.scope = scope; self.generation = generation; self.readings = ServerCounterReading.sorted(readings)
    }
}

/// Model name rules: 1...256 UTF-8 bytes after trimming, no control characters, unique after
/// NFC normalization.
public enum ServerModelNames {
    public static let maxCount = 128
    public static let maxBytes = 256

    /// Normalizes (trim + NFC) and validates; nil when invalid.
    public static func valid(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = trimmed.precomposedStringWithCanonicalMapping
        guard !normalized.isEmpty, normalized.utf8.count <= maxBytes else { return nil }
        guard !normalized.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return nil }
        return normalized
    }
}

// MARK: - Parsed sources

/// The result of one successful source reading.
public struct ServerSourceReading: Sendable {
    public var kind: ServerSourceKind
    public var fetchedAt: Date
    /// Discovered models (models and JSON sources), truncated for discovery-only sources.
    public var models: [String]
    /// How many distinct names were dropped by the discovery limit ("+ N others").
    public var extraModels: Int
    /// Cumulative counters, when the source reports them.
    public var counters: ServerCounters?
    public var scope: ServerScope
    /// The JSON v1 `status` was `offline`: keep the previous values as stale, record nothing.
    public var offline: Bool

    public init(kind: ServerSourceKind, fetchedAt: Date, models: [String] = [], extraModels: Int = 0,
                counters: ServerCounters? = nil, scope: ServerScope = .server, offline: Bool = false) {
        self.kind = kind; self.fetchedAt = fetchedAt; self.models = models; self.extraModels = extraModels
        self.counters = counters; self.scope = scope; self.offline = offline
    }
}

/// Parse errors carry no received value: no raw body, URL, label, or secret ever reaches them.
public enum ServerParseError: Error, Sendable {
    case malformed
    case openMetrics
    case tooLarge
    case tooManyModels
    case tooManySeries
}

extension ServerParseError {
    public var kind: ErrorKind {
        switch self {
        case .malformed, .openMetrics: .malformed
        case .tooLarge, .tooManyModels, .tooManySeries: .serverLimit
        }
    }
}

// MARK: - Counter values

public enum ServerCounterValue {
    public static let max: UInt64 = 9_007_199_254_740_991 // 2^53 - 1

    /// Integer counters only: no fractions (never rounded), no NaN, no infinities, no out-of-range
    /// values. The token is checked digit by digit: `[+-]?digits[.digits][eE[+-]?digits]`, and it
    /// denotes an integer only when its exact decimal value has no significant digit below the
    /// point — so `1.5` and `5e-1` are rejected while `1.50e1` (= 15) and `150e-1` (= 15) are
    /// accepted, without ever rounding a `Double`.
    public static func parse(_ token: String) -> UInt64? {
        var index = token.startIndex
        var negative = false
        if index < token.endIndex, token[index] == "+" || token[index] == "-" {
            negative = token[index] == "-"
            index = token.index(after: index)
        }
        var intDigits = ""
        while index < token.endIndex, token[index].isASCIINumber { intDigits.append(token[index]); index = token.index(after: index) }
        var fracDigits = ""
        if index < token.endIndex, token[index] == "." {
            index = token.index(after: index)
            while index < token.endIndex, token[index].isASCIINumber { fracDigits.append(token[index]); index = token.index(after: index) }
        }
        guard !intDigits.isEmpty || !fracDigits.isEmpty else { return nil }
        var exponent = 0
        if index < token.endIndex, token[index] == "e" || token[index] == "E" {
            index = token.index(after: index)
            var expNegative = false
            if index < token.endIndex, token[index] == "+" || token[index] == "-" {
                expNegative = token[index] == "-"
                index = token.index(after: index)
            }
            var expDigits = ""
            while index < token.endIndex, token[index].isASCIINumber { expDigits.append(token[index]); index = token.index(after: index) }
            guard !expDigits.isEmpty else { return nil }
            guard let value = Int(expDigits), value <= 100_000 else { return nil }
            exponent = expNegative ? -value : value
        }
        guard index == token.endIndex else { return nil } // nothing else may follow
        // Exact integrality: the value is `digits × 10^p` with `digits = intDigits + fracDigits`
        // and `p = exponent - fracDigits.count`. It is an integer when `p >= 0`, or when the last
        // `-p` digits are all zero — judged digit by digit, never by rounding a `Double`.
        let digits = intDigits + fracDigits
        let power = exponent - fracDigits.count
        if power < 0 {
            let zeros = -power
            if digits.count < zeros {
                guard digits.allSatisfy({ $0 == "0" }) else { return nil }
            } else {
                guard digits.suffix(zeros).allSatisfy({ $0 == "0" }) else { return nil }
            }
        }
        if negative {
            guard digits.allSatisfy({ $0 == "0" }) else { return nil }
        }
        guard let value = Double(token), value.isFinite, value >= 0, value <= Double(max) else { return nil }
        return UInt64(value)
    }
}

private extension Character {
    var isASCIINumber: Bool { isASCII && ("0"..."9").contains(self) }
}

// MARK: - JSON v1 contract

/// `{"version":1,"status":"online","scope":"server","models":[{"name":"demo",
/// "input_tokens_total":1200,"output_tokens_total":300}]}`
public enum ServerJSONParser {
    static let maxResponseBytes = 4 * 1024 * 1024

    public static func parse(_ data: Data, fetchedAt: Date) throws -> ServerSourceReading {
        guard data.count <= maxResponseBytes else { throw ServerParseError.tooLarge }
        guard let object = try? JSONSerialization.jsonObject(with: data),
              let root = object as? [String: Any] else { throw ServerParseError.malformed }
        guard integerValue(root["version"]) == 1,
              let models = root["models"] as? [[String: Any]] else { throw ServerParseError.malformed }

        guard root["status"] == nil || root["status"] is String,
              root["scope"] == nil || root["scope"] is String else { throw ServerParseError.malformed }
        let status = (root["status"] as? String) ?? "online"
        guard status == "online" || status == "offline" else { throw ServerParseError.malformed }
        var scope = ServerScope.server
        if let raw = root["scope"] as? String {
            guard raw == "server" || raw == "personal" else { throw ServerParseError.malformed }
            scope = ServerScope(rawValue: raw)!
        }
        if status == "offline" {
            // The producer says it is offline: its models are ignored, nothing is recorded.
            return ServerSourceReading(kind: .json, fetchedAt: fetchedAt, scope: scope, offline: true)
        }

        var names: [String] = []
        var seen = Set<String>()
        var readings: [ServerCounterReading] = []
        for model in models {
            guard let rawName = model["name"] as? String, let name = ServerModelNames.valid(rawName),
                  !seen.contains(name) else { throw ServerParseError.malformed }
            seen.insert(name)
            names.append(name)
            for (key, direction) in [("input_tokens_total", TokenDirection.input), ("output_tokens_total", TokenDirection.output)] {
                guard let value = model[key] else { continue }
                guard let counter = parseNumber(value) else { throw ServerParseError.malformed }
                readings.append(ServerCounterReading(model: name, direction: direction, value: counter))
            }
        }
        // A counter source rejects the limit explicitly instead of truncating silently.
        guard names.count <= ServerModelNames.maxCount else { throw ServerParseError.tooManyModels }
        guard readings.count <= 2 * ServerModelNames.maxCount else { throw ServerParseError.tooManySeries }
        let counters = readings.isEmpty ? nil : ServerCounters(scope: scope, readings: readings)
        return ServerSourceReading(kind: .json, fetchedAt: fetchedAt, models: names,
                                   counters: counters, scope: scope)
    }

    /// JSON numbers: integers within the accepted range, booleans rejected.
    static func integerValue(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let double = number.doubleValue
        guard double.isFinite, double == double.rounded(), abs(double) < 9e15 else { return nil }
        let int = Int(double)
        return Double(int) == double ? int : nil
    }

    static func parseNumber(_ value: Any) -> UInt64? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let double = number.doubleValue
        guard double.isFinite, double >= 0, double <= Double(ServerCounterValue.max),
              double == double.rounded() else { return nil }
        return ServerCounterValue.parse(number.stringValue)
    }
}

// MARK: - OpenAI-compatible model list

public enum ServerModelsParser {
    static let maxResponseBytes = 4 * 1024 * 1024

    /// `{"data":[{"id":"..."}]}`. An empty list is valid: "no models".
    /// Discovery-only: keeps the first 128 distinct names and counts the rest.
    public static func parse(_ data: Data, fetchedAt: Date) throws -> ServerSourceReading {
        guard data.count <= maxResponseBytes else { throw ServerParseError.tooLarge }
        guard let object = try? JSONSerialization.jsonObject(with: data),
              let root = object as? [String: Any],
              let models = root["data"] as? [[String: Any]] else { throw ServerParseError.malformed }
        var names: [String] = []
        var seen = Set<String>()
        var extra = 0
        for model in models {
            guard let rawName = model["id"] as? String, let name = ServerModelNames.valid(rawName) else {
                throw ServerParseError.malformed
            }
            guard seen.insert(name).inserted else { continue }
            if names.count >= ServerModelNames.maxCount { extra += 1; continue }
            names.append(name)
        }
        return ServerSourceReading(kind: .models, fetchedAt: fetchedAt, models: names, extraModels: extra)
    }
}

// MARK: - Prometheus text format 0.0.4

/// The counter names and model label a metrics source uses.
public struct MetricsSelection: Sendable {
    public var input: String?
    public var output: String?
    public var modelLabel: String?

    public static func forConfig(_ config: ServerConfig) throws -> MetricsSelection {
        switch (config.mode == .automatic ? MetricsProfile.vllm : config.profile) {
        case .vllm:
            return MetricsSelection(input: "vllm:prompt_tokens_total", output: "vllm:generation_tokens_total",
                                    modelLabel: "model_name")
        case .custom:
            // At least one of the two counters; an output-only profile is valid.
            let input = config.inputCounter.isEmpty ? nil : try ServerURLValidator.metricName(config.inputCounter)
            let output = config.outputCounter.isEmpty ? nil : try ServerURLValidator.metricName(config.outputCounter)
            if input == nil, output == nil { throw ErrorKind.invalidConfig }
            if let input, let output, input == output { throw ErrorKind.invalidConfig }
            let label = config.modelLabel.isEmpty ? nil : try ServerURLValidator.labelName(config.modelLabel)
            return MetricsSelection(input: input, output: output, modelLabel: label)
        }
    }
}

public enum ServerPrometheusParser {
    static let maxResponseBytes = 4 * 1024 * 1024
    static let maxSeriesPerSource = 256
    public static let generationMetric = "process_start_time_seconds"

    /// Parses the text exposition and keeps only the selected series. Any malformed selected
    /// line, repeated label, duplicate series, or explicit OpenMetrics invalidates the whole
    /// source, even when a TYPE declares the metric something else than a counter.
    public static func parse(_ data: Data, selection: MetricsSelection, fetchedAt: Date) throws -> ServerSourceReading {
        guard data.count <= maxResponseBytes else { throw ServerParseError.tooLarge }
        guard let text = String(data: data, encoding: .utf8) else { throw ServerParseError.malformed }


        var selected: [TokenDirection: [ServerCounterReading]] = [:]
        var seriesSeen = Set<String>()
        var seriesCount = 0
        var modelNames = Set<String>()
        var generationValues = Set<String>()
        var generationHasLabeled = false

        for rawLine in text.split(whereSeparator: { $0.isNewline }) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line == "# EOF" { throw ServerParseError.openMetrics }
            if line.hasPrefix("#") {
                let words = line.dropFirst().split(whereSeparator: { $0.isWhitespace })
                if words.count >= 2, words[0] == "TYPE",
                   String(words[1]) == selection.input || String(words[1]) == selection.output {
                    guard words.count == 3, words[2] == "counter" else { throw ServerParseError.malformed }
                }
                continue
            }
            var probe = Scanner(line: String(line))
            let probedName = probe.readMetricName() ?? ""
            let isSelected = probedName == selection.input || probedName == selection.output
            if probedName != generationMetric, !isSelected { continue }
            let parsed = try parseSampleLine(String(line))
            if parsed.name == generationMetric {
                generationHasLabeled = generationHasLabeled || !parsed.labels.isEmpty
                if parsed.labels.isEmpty {
                    // The marker is independent of the counters: fractions are allowed, but the
                    // value must be finite and strictly positive.
                    guard let double = Double(parsed.valueToken), double.isFinite, double > 0 else {
                        throw ServerParseError.malformed
                    }
                    let canonical = String(double)
                    generationValues.insert(canonical)
                }
                continue
            }
            let direction: TokenDirection
            if let input = selection.input, parsed.name == input { direction = .input }
            else if let output = selection.output, parsed.name == output { direction = .output }
            else { continue } // foreign series

            guard let value = ServerCounterValue.parse(parsed.valueToken) else { throw ServerParseError.malformed }
            let identity = fingerprint(direction: direction, labels: parsed.labels)
            guard !seriesSeen.contains(identity) else { throw ServerParseError.malformed } // repeated series
            seriesSeen.insert(identity)
            seriesCount += 1
            guard seriesCount <= maxSeriesPerSource else { throw ServerParseError.tooManySeries }

            let modelLabel = selection.modelLabel.flatMap { label in parsed.labels.first { $0.0 == label }?.1 }
            let model = modelLabel.flatMap { ServerModelNames.valid($0) }
            if modelLabel != nil, model == nil { throw ServerParseError.malformed }
            if let model {
                if !modelNames.contains(model) {
                    modelNames.insert(model)
                    guard modelNames.count <= ServerModelNames.maxCount else { throw ServerParseError.tooManyModels }
                }
            }
            selected[direction, default: []].append(
                ServerCounterReading(model: model, direction: direction, fingerprint: identity, value: value))
        }

        // A unique unlabeled marker gives the generation; anything else (labeled, several values)
        // leaves it absent, so counters are compared across readings without generation checks.
        var generation: String?
        if !generationHasLabeled, generationValues.count == 1 { generation = generationValues.first }
        let readings = selected.values.flatMap { $0 }
        let counters = readings.isEmpty ? nil : ServerCounters(scope: .server, generation: generation, readings: readings)
        // Scope is always server for a metrics source.
        return ServerSourceReading(kind: .metrics, fetchedAt: fetchedAt, counters: counters, scope: .server)
    }

    /// SHA-256 truncated to 128 bits over a version byte, the direction, and length-prefixed
    /// (UTF-8 byte counts, 4 bytes big-endian so no length is ever clamped) key/value pairs sorted
    /// by UTF-8 bytes. Base64 of the 16 bytes.
    /// The fingerprint identifies the series; it does not promise confidentiality of labels.
    public static func fingerprint(direction: TokenDirection, labels: [(String, String)]) -> String {
        var material = Data([1]) // version
        func appendLength(_ count: Int) {
            let value = UInt32(clamping: count)
            material.append(Data([UInt8(truncatingIfNeeded: value >> 24), UInt8(truncatingIfNeeded: value >> 16),
                                  UInt8(truncatingIfNeeded: value >> 8), UInt8(truncatingIfNeeded: value)]))
        }
        material.append(Data(direction.sortKey.utf8))
        appendLength(labels.count)
        let sorted = labels.sorted { a, b in
            let ab = Array(a.0.utf8), bb = Array(b.0.utf8)
            return ab.lexicographicallyPrecedes(bb)
        }
        for (key, value) in sorted {
            let keyBytes = Data(key.utf8)
            let valueBytes = Data(value.utf8)
            appendLength(keyBytes.count); material.append(keyBytes)
            appendLength(valueBytes.count); material.append(valueBytes)
        }
        return Data(SHA256.hash(data: material).prefix(16)).base64EncodedString()
    }

    // MARK: Line parsing

    struct SampleLine {
        var name: String
        var labels: [(String, String)]
        var valueToken: String
    }

    /// Parses `name{label="value",...} value [timestamp]`. Rejects malformed lines and repeated
    /// labels (checked before dropping empty-value labels).
    static func parseSampleLine(_ line: String) throws -> SampleLine {
        var scanner = Scanner(line: line)
        guard let name = scanner.readMetricName(), !name.isEmpty else { throw ServerParseError.malformed }
        var labels: [(String, String)] = []
        var keys = Set<String>()
        if scanner.peek() == "{" {
            scanner.advance()
            var closed = false
            while !scanner.isEof {
                scanner.skipWhitespace()
                if scanner.peek() == "}" { scanner.advance(); closed = true; break }
                guard let key = scanner.readLabelKey(), !key.isEmpty else { throw ServerParseError.malformed }
                guard scanner.next() == "=", !scanner.isEof else { throw ServerParseError.malformed }
                guard let value = scanner.readQuotedString() else { throw ServerParseError.malformed }
                guard keys.insert(key).inserted, (try? ServerURLValidator.labelName(key)) != nil else { throw ServerParseError.malformed }
                labels.append((key, value))
                scanner.skipWhitespace()
                if scanner.peek() == "," { scanner.advance(); continue }
                if scanner.peek() == "}" { scanner.advance(); closed = true; break }
                throw ServerParseError.malformed
            }
            guard closed else { throw ServerParseError.malformed }
        }
        // Empty-value labels are dropped after the duplicate check, as the format allows.
        guard scanner.peek()?.isWhitespace == true else { throw ServerParseError.malformed }
        labels = labels.filter { !$0.1.isEmpty }
        guard let valueToken = scanner.readToken(), !valueToken.isEmpty else { throw ServerParseError.malformed }
        if let timestamp = scanner.readToken() {
            // An optional integer timestamp; the reading's local time is used for attribution.
            guard Int64(timestamp) != nil else {
                throw ServerParseError.malformed
            }
        }
        guard scanner.isAtEnd else { throw ServerParseError.malformed }
        return SampleLine(name: name, labels: labels, valueToken: valueToken)
    }
}

/// A tiny character scanner for exposition lines.
struct Scanner {
    private let characters: [Character]
    private var index = 0
    init(line: String) { characters = Array(line) }
    var isEof: Bool { index >= characters.count }
    var isAtEnd: Bool { isEof }
    func peek() -> Character? { isEof ? nil : characters[index] }
    mutating func advance() { if !isEof { index += 1 } }
    mutating func skipWhitespace() {
        while !isEof, characters[index].isWhitespace { index += 1 }
    }
    mutating func readToken() -> String? {
        skipWhitespace()
        var result = ""
        while !isEof, !characters[index].isWhitespace { result.append(characters[index]); index += 1 }
        return result.isEmpty ? nil : result
    }
    mutating func readMetricName() -> String? {
        var result = ""
        while !isEof {
            let c = characters[index]
            if c.isLetter || c.isNumber || c == "_" || c == ":" { result.append(c); index += 1 } else { break }
        }
        return result
    }
    mutating func readLabelKey() -> String? {
        skipWhitespace()
        var result = ""
        while !isEof {
            let c = characters[index]
            if c.isLetter || c.isNumber || c == "_" { result.append(c); index += 1 } else { break }
        }
        return result
    }
    mutating func readQuotedString() -> String? {
        skipWhitespace()
        guard peek() == "\"" else { return nil }
        advance()
        var result = ""
        while !isEof {
            let c = characters[index]; index += 1
            if c == "\\" {
                guard !isEof else { return nil }
                let escaped = characters[index]; index += 1
                switch escaped {
                case "\"": result.append("\"")
                case "\\": result.append("\\")
                case "n": result.append("\n")
                default: return nil
                }
            } else if c == "\"" {
                return result
            } else {
                result.append(c)
            }
        }
        return nil
    }
    mutating func next() -> Character? {
        skipWhitespace()
        guard !isEof else { return nil }
        let c = characters[index]; index += 1
        return c
    }
}

extension ServerURLValidator {
    /// ASCII metric name: `[a-zA-Z_:][a-zA-Z0-9_:]*`.
    static func metricName(_ raw: String) throws -> String? {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.utf8.count <= 256 else { throw ErrorKind.invalidConfig }
        guard let first = value.first, first.isASCII, first.isLetter || first == "_" || first == ":" else {
            throw ErrorKind.invalidConfig
        }
        guard value.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == ":") }) else {
            throw ErrorKind.invalidConfig
        }
        return value
    }
    /// ASCII label name: `[a-zA-Z_][a-zA-Z0-9_]*`.
    static func labelName(_ raw: String) throws -> String? {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.utf8.count <= 256 else { throw ErrorKind.invalidConfig }
        guard let first = value.first, first.isASCII, first.isLetter || first == "_" else {
            throw ErrorKind.invalidConfig
        }
        guard value.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }) else {
            throw ErrorKind.invalidConfig
        }
        return value
    }
}
