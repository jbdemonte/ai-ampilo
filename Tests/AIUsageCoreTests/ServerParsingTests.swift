import Foundation
import Testing
@testable import AIUsageCore

private let parseTime = Date(timeIntervalSince1970: 1_765_272_000)
private let vllm = MetricsSelection(input: "vllm:prompt_tokens_total", output: "vllm:generation_tokens_total",
                                    modelLabel: "model_name")

/// Runs a throwing parse and returns the `ServerParseError` it threw, nil on success. Lets tests
/// assert the exact parser error case (the error carries no received value, by design).
private func parseError(_ block: () throws -> ServerSourceReading) -> ServerParseError? {
    do { _ = try block(); return nil } catch let error as ServerParseError { return error } catch { return nil }
}

private func text(_ string: String) -> Data { Data(string.utf8) }
private func json(_ string: String) -> Data { Data(string.utf8) }

private func jsonModelData(_ count: Int) -> Data {
    let models = (0..<count).map { #"{"name":"model-\#($0)"}"# }
    return json(#"{"version":1,"models":[\#(models.joined(separator: ","))]}"#)
}

@Suite struct ServerCounterValueTests {
    @Test func exactIntegerAcceptance() {
        #expect(ServerCounterValue.parse("0") == 0)
        #expect(ServerCounterValue.parse("12") == 12)
        #expect(ServerCounterValue.parse("+12") == 12)
        #expect(ServerCounterValue.parse("12.0") == 12)
        #expect(ServerCounterValue.parse("1.50e1") == 15)
        #expect(ServerCounterValue.parse("150e-1") == 15)
        #expect(ServerCounterValue.parse("1e3") == 1000)
        #expect(ServerCounterValue.parse("-0") == 0)
        #expect(ServerCounterValue.parse("-0.0") == 0)
        #expect(ServerCounterValue.parse("0.0e5") == 0)
        #expect(ServerCounterValue.parse("9007199254740991") == 9_007_199_254_740_991)
    }

    @Test func fractionsAndInvalidTokensAreRejected() {
        for token in ["1.5", "5e-1", "-5", "0.5", "1e-3", ".5", "NaN", "inf", "Infinity", "",
                      "12abc", "abc", "1e", "1e+", "1e100001", "9007199254740992", "1e999999999999",
                      "--1", "1..2", "1_000", " 12"] {
            #expect(ServerCounterValue.parse(token) == nil, "accepted \(token)")
        }
    }

    @Test func maximumIsTwoToFiftyThree() {
        #expect(ServerCounterValue.max == 9_007_199_254_740_991)
    }
}

@Suite struct ServerJSONParserTests {
    @Test func minimalContractExample() throws {
        let data = json(#"{"version":1,"status":"online","scope":"server","models":[{"name":"demo","input_tokens_total":1200,"output_tokens_total":300}]}"#)
        let reading = try ServerJSONParser.parse(data, fetchedAt: parseTime)
        #expect(reading.kind == .json)
        #expect(reading.models == ["demo"])
        #expect(reading.offline == false)
        #expect(reading.scope == .server)
        let counters = try #require(reading.counters)
        #expect(counters.generation == nil)
        #expect(counters.readings.count == 2)
        #expect(counters.readings[0].model == "demo")
        #expect(counters.readings[0].direction == .input)
        #expect(counters.readings[0].value == 1200)
        #expect(counters.readings[1].direction == .output)
        #expect(counters.readings[1].value == 300)
        #expect(counters.readings.allSatisfy { $0.fingerprint == nil })
    }

    @Test func versionMustBeTheIntegerOne() {
        for version in ["0", "2", "-1", "1.5", "\"1\"", "true", "false", "null", "1e0x"] {
            #expect(parseError { try ServerJSONParser.parse(json(#"{"version":\#(version),"models":[]}"#),
                                                             fetchedAt: parseTime) } == .malformed,
                    "accepted version \(version)")
        }
        // Missing version, missing models array, and non-object roots are malformed.
        #expect(parseError { try ServerJSONParser.parse(json(#"{"models":[]}"#), fetchedAt: parseTime) } == .malformed)
        #expect(parseError { try ServerJSONParser.parse(json(#"{"version":1}"#), fetchedAt: parseTime) } == .malformed)
        #expect(parseError { try ServerJSONParser.parse(json("[]"), fetchedAt: parseTime) } == .malformed)
        #expect(parseError { try ServerJSONParser.parse(json("not json"), fetchedAt: parseTime) } == .malformed)
        // 1.0 is still exactly the integer 1.
        #expect((try? ServerJSONParser.parse(json(#"{"version":1.0,"models":[]}"#), fetchedAt: parseTime)) != nil)
    }

    @Test func unknownFieldsAreIgnored() throws {
        let data = json(#"{"version":1,"extra":{"a":1},"models":[{"name":"demo","unknown":5}]}"#)
        let reading = try ServerJSONParser.parse(data, fetchedAt: parseTime)
        #expect(reading.models == ["demo"])
        #expect(reading.counters == nil) // no counter fields at all: discovery-only source
    }

    @Test func counterFieldsMustBeExactNonNegativeIntegers() {
        for value in ["1.5", "-1", "true", "false", "\"12\"", "null", "9007199254740992", "1e400", "[1]", "{}"] {
            #expect(parseError {
                try ServerJSONParser.parse(json(#"{"version":1,"models":[{"name":"demo","input_tokens_total":\#(value)}]}"#),
                                           fetchedAt: parseTime)
            } == .malformed, "accepted \(value)")
        }
        // Output-only entries are fine, and zero is a valid counter.
        let data = json(#"{"version":1,"models":[{"name":"demo","output_tokens_total":0}]}"#)
        let reading = try? ServerJSONParser.parse(data, fetchedAt: parseTime)
        #expect(reading?.counters?.readings.map(\.value) == [0])
    }

    @Test func namesAreValidatedAndDeduplicatedAfterNormalization() {
        for name in ["\"\"", "\"   \"", "\"demo\\u0000x\"", "\"a\u{1}b\""] {
            #expect(parseError {
                try ServerJSONParser.parse(json(#"{"version":1,"models":[{"name":\#(name)}]}"#), fetchedAt: parseTime)
            } == .malformed, "accepted name \(name)")
        }
        // A missing name is malformed too.
        #expect(parseError { try ServerJSONParser.parse(json(#"{"version":1,"models":[{"input_tokens_total":1}]}"#),
                                                        fetchedAt: parseTime) } == .malformed)
        // Trimming and NFC make two entries collide: duplicates are rejected, not merged.
        #expect(parseError {
            try ServerJSONParser.parse(json(#"{"version":1,"models":[{"name":"demo"},{"name":" demo "}]}"#),
                                       fetchedAt: parseTime)
        } == .malformed)
        // Names are trimmed on success.
        let reading = try? ServerJSONParser.parse(json(#"{"version":1,"models":[{"name":"  demo  "}]}"#),
                                                  fetchedAt: parseTime)
        #expect(reading?.models == ["demo"])
    }

    @Test func offlineStatusKeepsNothing() throws {
        let data = json(#"{"version":1,"status":"offline","scope":"personal","models":[{"name":"demo","input_tokens_total":9}]}"#)
        let reading = try ServerJSONParser.parse(data, fetchedAt: parseTime)
        #expect(reading.offline)
        #expect(reading.models.isEmpty)
        #expect(reading.counters == nil)
        #expect(reading.scope == .personal)
    }

    @Test func invalidStatusAndScopeAreMalformed() {
        #expect(parseError { try ServerJSONParser.parse(json(#"{"version":1,"status":"sleeping","models":[]}"#),
                                                        fetchedAt: parseTime) } == .malformed)
        #expect(parseError { try ServerJSONParser.parse(json(#"{"version":1,"scope":"global","models":[]}"#),
                                                        fetchedAt: parseTime) } == .malformed)
    }

    @Test func modelLimitIsEnforcedOnCounterSources() throws {
        let reading = try ServerJSONParser.parse(jsonModelData(ServerModelNames.maxCount), fetchedAt: parseTime)
        #expect(reading.models.count == ServerModelNames.maxCount)
        // The limit error is a configuration error, not a malformed body.
        #expect(parseError { try ServerJSONParser.parse(jsonModelData(ServerModelNames.maxCount + 1),
                                                        fetchedAt: parseTime) } == .tooManyModels)
        #expect(parseError { try ServerJSONParser.parse(jsonModelData(ServerModelNames.maxCount + 1),
                                                        fetchedAt: parseTime) }?.kind == .serverLimit)
    }

    @Test func oversizedBodiesAreRejected() {
        let huge = Data(count: 4 * 1024 * 1024 + 1)
        #expect(parseError { try ServerJSONParser.parse(huge, fetchedAt: parseTime) } == .tooLarge)
        #expect(parseError { try ServerModelsParser.parse(huge, fetchedAt: parseTime) } == .tooLarge)
        #expect(parseError { try ServerPrometheusParser.parse(huge, selection: vllm, fetchedAt: parseTime) } == .tooLarge)
    }
}

@Suite struct ServerModelsParserTests {
    @Test func discoveryKeepsFirstNamesAndCountsTheRest() throws {
        let empty = try ServerModelsParser.parse(json(#"{"data":[]}"#), fetchedAt: parseTime)
        #expect(empty.models.isEmpty && empty.extraModels == 0 && empty.counters == nil)

        let one = try ServerModelsParser.parse(json(#"{"data":[{"id":"demo","owned_by":"x"}]}"#), fetchedAt: parseTime)
        #expect(one.models == ["demo"])

        // 129 names: the first 128 are kept, the 129th is counted as "+1 other".
        let over = try ServerModelsParser.parse(try JSONSerialization.data(withJSONObject: ["data": (0..<129).map { ["id": String($0)] }]), fetchedAt: parseTime)
        #expect(over.models.count == 128)
        #expect(over.extraModels == 1)
        // Duplicates are rejected outright, even after normalization.
        let repeated = try ServerModelsParser.parse(json(#"{"data":[{"id":"a"},{"id":" a "}]}"#), fetchedAt: parseTime)
        #expect(repeated.models == ["a"])
        #expect(parseError { try ServerModelsParser.parse(json(#"{"models":[]}"#), fetchedAt: parseTime) } == .malformed)
        #expect(parseError { try ServerModelsParser.parse(json(#"{"data":[{"name":"a"}]}"#), fetchedAt: parseTime) } == .malformed)
    }
}

@Suite struct ServerPrometheusParserTests {
    @Test func vllmProfileSelectsCountersAndModels() throws {
        let body = """
        # HELP vllm:prompt_tokens_total Prompt tokens
        # TYPE vllm:prompt_tokens_total counter
        vllm:prompt_tokens_total{model_name="demo"} 1200
        vllm:generation_tokens_total{model_name="demo"} 300
        node_cpu{mode="idle"} not-a-number
        """
        let reading = try ServerPrometheusParser.parse(text(body), selection: vllm, fetchedAt: parseTime)
        #expect(reading.kind == .metrics)
        #expect(reading.scope == .server)
        let counters = try #require(reading.counters)
        #expect(counters.readings.count == 2)
        #expect(counters.readings.allSatisfy { $0.model == "demo" })
        #expect(counters.readings.map(\.value).sorted() == [300, 1200])
        #expect(counters.readings.allSatisfy { $0.fingerprint != nil })
        // The foreign malformed line never invalidates the source.
    }

    @Test func malformedSelectedLinesInvalidateTheWholeSource() {
        // A selected counter with a fractional value rejects the source.
        #expect(parseError {
            try ServerPrometheusParser.parse(text("vllm:prompt_tokens_total{model_name=\"demo\"} 1.5"),
                                             selection: vllm, fetchedAt: parseTime)
        } == .malformed)
        // A malformed selected line is not rescued by a TYPE comment.
        #expect(parseError {
            try ServerPrometheusParser.parse(text("""
            # TYPE vllm:prompt_tokens_total counter
            vllm:prompt_tokens_total{model_name="demo"} abc
            """), selection: vllm, fetchedAt: parseTime)
        } == .malformed)
        // An empty model label while the profile configures one is malformed.
        #expect(parseError {
            try ServerPrometheusParser.parse(text("vllm:prompt_tokens_total{model_name=\" \"} 5"),
                                             selection: vllm, fetchedAt: parseTime)
        } == .malformed)
        // A repeated label is checked before empty-value labels are dropped.
        #expect(parseError {
            try ServerPrometheusParser.parse(text("vllm:prompt_tokens_total{model_name=\"a\",model_name=\"b\"} 5"),
                                             selection: vllm, fetchedAt: parseTime)
        } == .malformed)
        // Duplicate series identity.
        #expect(parseError {
            try ServerPrometheusParser.parse(text("""
            vllm:prompt_tokens_total{model_name="demo"} 5
            vllm:prompt_tokens_total{model_name="demo"} 7
            """), selection: vllm, fetchedAt: parseTime)
        } == .malformed)
        // Fractional timestamps are malformed; integer timestamps are accepted.
        #expect(parseError {
            try ServerPrometheusParser.parse(text("vllm:prompt_tokens_total{model_name=\"demo\"} 5 1.5"),
                                             selection: vllm, fetchedAt: parseTime)
        } == .malformed)
        #expect((try? ServerPrometheusParser.parse(text("vllm:prompt_tokens_total{model_name=\"demo\"} 5 1765272000"),
                                                  selection: vllm, fetchedAt: parseTime)) != nil)
    }

    @Test func openMetricsIsItsOwnError() {
        let error = parseError { try ServerPrometheusParser.parse(text("# EOF\nvllm:prompt_tokens_total 1"),
                                                                  selection: vllm, fetchedAt: parseTime) }
        #expect(error == .openMetrics)
        // It still displays as a malformed body, never as a configuration problem.
        #expect(error?.kind == .malformed)
    }

    @Test func emptyValueLabelsAreDroppedAfterTheDuplicateCheck() throws {
        // model_name="" is dropped, so the series becomes the global (nil-model) one.
        let reading = try ServerPrometheusParser.parse(text("vllm:prompt_tokens_total{model_name=\"\",instance=\"x\"} 5"),
                                                       selection: vllm, fetchedAt: parseTime)
        let counters = try #require(reading.counters)
        #expect(counters.readings.count == 1)
        #expect(counters.readings[0].model == nil)
        // The fingerprint covers the surviving labels only.
        let expected = ServerPrometheusParser.fingerprint(direction: .input, labels: [("instance", "x")])
        #expect(counters.readings[0].fingerprint == expected)
    }

    @Test func escapedLabelValuesAreDecoded() throws {
        let body = #"vllm:prompt_tokens_total{model_name="a\"b\\cd",replica="a\nb"} 5"#
        let reading = try ServerPrometheusParser.parse(text(body), selection: vllm, fetchedAt: parseTime)
        let counters = try #require(reading.counters)
        #expect(counters.readings.count == 1)
        #expect(counters.readings[0].model == "a\"b\\cd")
        // An unsupported escape is malformed.
        #expect(parseError {
            try ServerPrometheusParser.parse(text(#"vllm:prompt_tokens_total{model_name="a\tb"} 5"#),
                                             selection: vllm, fetchedAt: parseTime)
        } == .malformed)
    }

    @Test func generationMarkerRules() throws {
        // Unique unlabeled marker: fractions allowed, stored canonically.
        let withFraction = try ServerPrometheusParser.parse(text("""
        vllm:prompt_tokens_total{model_name="demo"} 5
        process_start_time_seconds 1.75e9
        """), selection: vllm, fetchedAt: parseTime)
        #expect(withFraction.counters?.generation == String(1.75e9))
        // Two identical values still give one generation; different values give none.
        let sameTwice = try ServerPrometheusParser.parse(text("""
        process_start_time_seconds 100
        process_start_time_seconds 100.0
        vllm:prompt_tokens_total{model_name="demo"} 5
        """), selection: vllm, fetchedAt: parseTime)
        #expect(sameTwice.counters?.generation == "100.0")
        let twoValues = try ServerPrometheusParser.parse(text("""
        process_start_time_seconds 100
        process_start_time_seconds 200
        vllm:prompt_tokens_total{model_name="demo"} 5
        """), selection: vllm, fetchedAt: parseTime)
        #expect(twoValues.counters?.generation == nil)
        // A labeled marker invalidates the generation even when unique.
        let labeled = try ServerPrometheusParser.parse(text("""
        process_start_time_seconds{job="x"} 100
        vllm:prompt_tokens_total{model_name="demo"} 5
        """), selection: vllm, fetchedAt: parseTime)
        #expect(labeled.counters?.generation == nil)
        // Zero or negative unlabeled markers are malformed; labeled ones only drop the generation.
        #expect(parseError {
            try ServerPrometheusParser.parse(text("process_start_time_seconds 0"), selection: vllm, fetchedAt: parseTime)
        } == .malformed)
        let labeledZero = try ServerPrometheusParser.parse(text("process_start_time_seconds{job=\"x\"} 0"),
                                                           selection: vllm, fetchedAt: parseTime)
        #expect(labeledZero.counters?.generation == nil)
    }

    @Test func globalSeriesAreDistinctFromALiteralGlobalName() throws {
        let body = """
        vllm:prompt_tokens_total{} 5
        vllm:prompt_tokens_total{model_name="global"} 7
        """
        let reading = try ServerPrometheusParser.parse(text(body), selection: vllm, fetchedAt: parseTime)
        let counters = try #require(reading.counters)
        #expect(counters.readings.count == 2)
        // Sorted: the nil model comes first.
        #expect(counters.readings[0].model == nil)
        #expect(counters.readings[0].value == 5)
        #expect(counters.readings[1].model == "global")
        #expect(counters.readings[1].value == 7)
        // Identities differ even though one name is literally "global".
        #expect(counters.readings[0].identity != counters.readings[1].identity)
    }

    @Test func seriesAndModelLimits() throws {
        // 256 distinct series are accepted, the 257th is a configuration error.
        let lines = (0..<257).map { #"vllm:prompt_tokens_total{instance="m\#($0)"} \#($0)"# }
        let atLimit = try ServerPrometheusParser.parse(text(lines.prefix(256).joined(separator: "\n")),
                                                       selection: vllm, fetchedAt: parseTime)
        #expect(atLimit.counters?.readings.count == 256)
        let over = parseError {
            try ServerPrometheusParser.parse(text(lines.joined(separator: "\n")), selection: vllm, fetchedAt: parseTime)
        }
        #expect(over == .tooManySeries)
        #expect(over?.kind == .serverLimit)
        // 129 distinct model names exceed the model limit.
        let models = (0..<129).map { #"vllm:prompt_tokens_total{model_name="m\#($0)"} 1"# }
        #expect(parseError { try ServerPrometheusParser.parse(text(models.joined(separator: "\n")),
                                                              selection: vllm, fetchedAt: parseTime) } == .tooManyModels)
    }

    @Test func crlfAndBlankLinesAreHandled() throws {
        let body = "vllm:prompt_tokens_total{model_name=\"demo\"} 5\r\n\r\n# comment\r\nvllm:generation_tokens_total{model_name=\"demo\"} 6\r\n"
        let reading = try ServerPrometheusParser.parse(text(body), selection: vllm, fetchedAt: parseTime)
        #expect(reading.counters?.readings.map(\.value).sorted() == [5, 6])
    }

    @Test func fingerprintsAreStableAndSensitive() throws {
        let a = ServerPrometheusParser.fingerprint(direction: .input, labels: [("model_name", "demo"), ("instance", "x")])
        // Label order does not matter.
        let b = ServerPrometheusParser.fingerprint(direction: .input, labels: [("instance", "x"), ("model_name", "demo")])
        #expect(a == b)
        // Direction and values do.
        #expect(ServerPrometheusParser.fingerprint(direction: .output, labels: [("model_name", "demo"), ("instance", "x")]) != a)
        #expect(ServerPrometheusParser.fingerprint(direction: .input, labels: [("model_name", "demo"), ("instance", "y")]) != a)
        // 128-bit truncation, base64: 24 characters.
        #expect(a.count == 24)
        // Long label values are never clamped: the length prefix keeps them distinguishable.
        let long = String(repeating: "x", count: 5000)
        #expect(ServerPrometheusParser.fingerprint(direction: .input, labels: [("a", long)])
                != ServerPrometheusParser.fingerprint(direction: .input, labels: [("a", String(long.dropLast()))]))
    }

    @Test func outputOnlySelectionKeepsOnlyOutputCounters() throws {
        let selection = MetricsSelection(input: nil, output: "out_tokens_total", modelLabel: "model")
        let body = """
        vllm:prompt_tokens_total{model_name="demo"} 99
        out_tokens_total{model="demo"} 42
        """
        let reading = try ServerPrometheusParser.parse(text(body), selection: selection, fetchedAt: parseTime)
        let counters = try #require(reading.counters)
        #expect(counters.readings.count == 1)
        #expect(counters.readings[0].direction == .output)
        #expect(counters.readings[0].value == 42)
        #expect(counters.readings[0].model == "demo")
    }
}

@Suite struct ServerModelNameTests {
    @Test func normalizationAndLimits() {
        #expect(ServerModelNames.valid(" demo ") == "demo")
        #expect(ServerModelNames.valid("") == nil)
        #expect(ServerModelNames.valid("   ") == nil)
        #expect(ServerModelNames.valid(String(repeating: "a", count: 256)) != nil)
        #expect(ServerModelNames.valid(String(repeating: "a", count: 257)) == nil)
        #expect(ServerModelNames.valid("a\u{7}b") == nil) // control character
        #expect(ServerModelNames.valid("a\u{0}b") == nil)
        // NFC: decomposed and precomposed forms normalize to the same name.
        #expect(ServerModelNames.valid("e\u{0301}") == ServerModelNames.valid("\u{00E9}"))
    }

    @Test func readingSortOrderIsIdentityBased() {
        let readings = [
            ServerCounterReading(model: "b", direction: .input, value: 1),
            ServerCounterReading(model: nil, direction: .output, value: 2),
            ServerCounterReading(model: "a", direction: .output, value: 3),
            ServerCounterReading(model: nil, direction: .input, value: 4),
            ServerCounterReading(model: "a", direction: .input, fingerprint: "z", value: 5),
            ServerCounterReading(model: "a", direction: .input, fingerprint: "a", value: 6),
        ]
        let sorted = ServerCounterReading.sorted(readings)
        // Global series first (input before output), then model names by UTF-8 bytes, then
        // direction, then fingerprint.
        #expect(sorted.map(\.value) == [4, 2, 6, 5, 3, 1])
        let counters = ServerCounters(readings: readings)
        #expect(counters.readings == sorted)
    }
}
