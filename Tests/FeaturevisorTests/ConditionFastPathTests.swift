import Foundation
import XCTest
@testable import Featurevisor

/// The unknown check and package conditions take faster paths for objects in hand than for
/// containers being decoded and text being parsed. Each must answer as the other does.
final class ConditionFastPathTests: XCTestCase {
    private static let readersKey = CodingUserInfoKey(rawValue: "readers")!

    /// What the check finds in one object as a datafile's decoding reads it, keys without values.
    private struct DecodedCheck: Decodable {
        let found: String?
        init(from decoder: Decoder) throws {
            let readers = decoder.userInfo[ConditionFastPathTests.readersKey] as? [String: ConditionReader]
            found = unsupportedConstruct(in: try decoder.container(keyedBy: ConditionKey.self), readers: readers)
        }
    }

    private func decodedCheck(_ text: String, readers: [String: ConditionReader]?) throws -> String? {
        let decoder = JSONDecoder()
        if let readers { decoder.userInfo[Self.readersKey] = readers }
        return try decoder.decode(DecodedCheck.self, from: Data(text.utf8)).found
    }

    /// The same object built from Foundation's JSON objects, whose text is bridged, as a package
    /// that converts its own values might build it.
    private func bridged(_ value: Any) -> AnyValue {
        switch value {
        case let text as NSString: return .string(text as String)
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return .bool(number.boolValue) }
            if CFNumberIsFloatType(number) { return .double(number.doubleValue) }
            return .int(number.intValue)
        case let list as NSArray: return .array(list.map(bridged))
        case let object as NSDictionary:
            var fields: [String: AnyValue] = [:]
            for (key, field) in object { fields[key as! NSString as String] = bridged(field) }
            return .object(fields)
        default: return .null
        }
    }

    private func objects(_ text: String) throws -> (decoded: AnyValue, bridged: AnyValue) {
        let data = Data(text.utf8)
        return (try JSONDecoder().decode(AnyValue.self, from: data),
                bridged(try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])))
    }

    /// Leaves made of every key the check knows, keys it does not, and values of each type,
    /// from a fixed seed so a failure repeats.
    private func leaves(count: Int) -> [String] {
        var seed: UInt64 = 0x5EED
        func next(_ bound: Int) -> Int {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Int((seed >> 33) % UInt64(bound))
        }
        let keys = ["attribute", "variable", "feature", "operator", "value", "valueFrom", "regexFlags", "path",
                    "enabled", "variation", "and", "or", "not", "input", "session", "caseInsensitive", "Operator"]
        let operators = [#""equals""#, #""in""#, #""notIncludesAny""#, #""semverGreaterThanOrEquals""#, #""before""#,
                         #""equalsIgnoringCase""#, #""Equals""#, #""equal""#, #""inn""#, #""notincludes""#, "3", "null", "[]"]
        let sources = [#"{"attribute":"b"}"#, #"{"attribute":1}"#, #"{"variable":"v","path":["a",0]}"#,
                       #"{"feature":"f","variable":"v"}"#, #"{"feature":"f"}"#, #"{"input":"x"}"#, #"{"input":"x","path":["a"]}"#,
                       #"{"session":"s"}"#, #"{"input":2}"#, #"{}"#, #""b""#]
        let values = [#""text""#, "1", "2.5", "true", "null", "[1,2]", #"{"a":1}"#]
        let kinds = ["attribute", "variable", "feature", "input", "session"]
        return (0..<count).map { _ in
            var fields: [String: String] = [:]
            if next(5) == 0 {
                // Any keys at all.
                for _ in 0..<(1 + next(5)) {
                    let key = keys[next(keys.count)]
                    switch key {
                    case "operator": fields[key] = operators[next(operators.count)]
                    case "valueFrom": fields[key] = sources[next(sources.count)]
                    case "and", "or", "not": fields[key] = next(2) == 0 ? "[]" : values[next(values.count)]
                    default: fields[key] = values[next(values.count)]
                    }
                }
            } else {
                // A comparison of some kind, mostly well formed, sometimes with a key beside it.
                fields[kinds[next(kinds.count)]] = next(6) == 0 ? values[next(values.count)] : #""name""#
                if next(8) != 0 { fields["operator"] = operators[next(operators.count)] }
                switch next(3) {
                case 0: fields["value"] = values[next(values.count)]
                case 1: fields["valueFrom"] = sources[next(sources.count)]
                default: break
                }
                if next(3) == 0 {
                    let key = keys[next(keys.count)]
                    fields[key] = key == "valueFrom" ? sources[next(sources.count)] : fields[key] ?? values[next(values.count)]
                }
            }
            return "{" + fields.map { "\"\($0.key)\":\($0.value)" }.joined(separator: ",") + "}"
        }
    }

    func testObjectsInHandAndDecodedContainersFindTheSameConstruct() throws {
        let readerSets: [[String: ConditionReader]?] = [nil, ["input": { _ in nil }], ["input": { _ in nil }, "session": { _ in nil }]]
        var unsupported = 0
        for text in leaves(count: 4000) {
            let (decoded, bridged) = try objects(text)
            guard case .object(let fields) = decoded, case .object(let bridgedFields) = bridged else { return XCTFail(text) }
            for readers in readerSets {
                let expected = try decodedCheck(text, readers: readers)
                XCTAssertEqual(unsupportedConstruct(in: fields, readers: readers), expected, text)
                XCTAssertEqual(unsupportedConstruct(in: bridgedFields, readers: readers), expected, text)
                if expected != nil { unsupported += 1 }
            }
        }
        // Both kinds of leaf are among them.
        XCTAssertGreaterThan(unsupported, 1000)
        XCTAssertLessThan(unsupported, 11_000)
    }

    func testOperatorsAreKnownWithoutHashing() {
        let known = Set(knownOperators)
        XCTAssertEqual(known.count, 32)
        for op in knownOperators { XCTAssertTrue(isKnownOperator(op), op) }
        var near: [String] = ["", "i", "IN", "equal", "equalss", "exist", "Exists", "notin", "notIN", "semverLessThanOrEqual",
                              "semverGreaterThanOrEqualz", "greaterThanOrEqual", "lessThanOrEqualss", "includesall", "afte", "bfore"]
        // Every known operator with one letter changed, dropped or added.
        for op in knownOperators {
            near.append(String(op.dropLast()))
            near.append(op + "s")
            near.append("x" + op.dropFirst())
            near.append(op.uppercased())
        }
        for op in near where !known.contains(op) { XCTAssertFalse(isKnownOperator(op), op) }
    }

    func testTextThatStartsWithPrintableASCIINeverStartsWithWhitespace() {
        for byte in UInt8(0x21)...UInt8(0x7F) {
            XCTAssertFalse(CharacterSet.whitespacesAndNewlines.contains(Unicode.Scalar(byte)), "\(byte)")
        }
    }

    // MARK: Package conditions

    private var kept: Featurevisor?

    private func package() throws -> (FeaturevisorModuleApi, ConcurrencyBox<[FeaturevisorDiagnostic]>) {
        let diagnostics = ConcurrencyBox<[FeaturevisorDiagnostic]>([])
        let f = createFeaturevisor(FeaturevisorOptions(
            datafile: try DatafileContent.fromJSON(#"""
            {"schemaVersion":"4","revision":"1","featurevisorVersion":"4.99.0",
             "segments":{"dutch":{"conditions":"{\"attribute\":\"country\",\"operator\":\"equals\",\"value\":\"nl\"}"}},
             "features":{"paid":{"bucketBy":"userId","traffic":[{"key":"all","conditions":"*","percentage":100000}],
               "variablesSchema":{"limit":{"type":"integer","defaultValue":5}}}},
             "variables":{"threshold":{"type":"integer","defaultValue":3}}}
            """#),
            context: ["country": .string("nl"), "userId": .string("user-1"), "age": .int(30), "other": .string("nl")],
            logLevel: .warn,
            onDiagnostic: { diagnostic in diagnostics.mutate { $0.append(diagnostic) } }
        ))
        kept = f
        let api = ConcurrencyBox<FeaturevisorModuleApi?>(nil)
        f.addModule(FeaturevisorModule(name: "package", setup: { api.value = $0 }))
        return (try XCTUnwrap(api.value), diagnostics)
    }

    func testPackageConditionsAnswerAlikeAsTextDecodedAndBridged() throws {
        let (api, diagnostics) = try package()
        let input: [String: AnyValue] = ["email": .string("a@example.com"), "age": .int(30), "confirm": .string("a"),
                                         "password": .string("a"), "country": .string("nl"), "flags": .string("i")]
        let readers: [String: ConditionReader] = ["input": { input[$0] }]
        let cases = [
            #"{"attribute":"country","operator":"equals","value":"nl"}"#,
            #"{"attribute":"country","operator":"equals","value":"nl","caseInsensitive":true}"#,
            #"{"attribute":"country","operator":"equalsIgnoringCase","value":"NL"}"#,
            #"{"attribute":"country","operator":3,"value":"nl"}"#,
            #"{"attribute":"country","operator":"matches","value":"^N","regexFlags":"i"}"#,
            #"{"attribute":"country","operator":"equals","valueFrom":{"attribute":"other"}}"#,
            #"{"attribute":"country","operator":"equals","valueFrom":{"input":"country"}}"#,
            #"{"attribute":"age","operator":"greaterThan","valueFrom":{"variable":"threshold"}}"#,
            #"{"attribute":"age","operator":"greaterThan","valueFrom":{"feature":"paid","variable":"limit"}}"#,
            #"{"variable":"threshold","operator":"lessThan","valueFrom":{"input":"age"}}"#,
            #"{"feature":"paid","variable":"limit","operator":"equals","value":5}"#,
            #"{"variable":"threshold","path":[0],"operator":"exists"}"#,
            #"{"feature":"paid","enabled":true}"#,
            #"{"feature":"paid","enabled":true,"variation":"x"}"#,
            #"{"input":"email","operator":"endsWith","value":"@example.com"}"#,
            #"{"input":"email","operator":"endsWith","value":"@example.com","extra":1}"#,
            #"{"input":"email","operator":"endsWithAny","value":"@example.com"}"#,
            #"{"input":"email","operator":3}"#,
            #"{"input":"missing","operator":"equals"}"#,
            #"{"input":"missing","operator":"notEquals"}"#,
            #"{"input":"password","operator":"equals","valueFrom":{"input":"confirm"}}"#,
            #"{"input":"password","operator":"matches","valueFrom":{"input":"confirm"}}"#,
            #"{"input":"age","operator":"greaterThan","valueFrom":{"variable":"threshold"}}"#,
            #"{"input":"country","operator":"equals","valueFrom":{"attribute":"country"}}"#,
            #"{"input":"email","operator":"matches","value":"^A","regexFlags":"i"}"#,
            #"{"input":7,"operator":"equals","value":7}"#,
            #"{"session":"pages","operator":"greaterThan","value":3}"#,
            #"{"and":[]}"#, #"{"or":[]}"#, #"{"not":[]}"#, #"{"and":"dutch"}"#,
            #"{"not":[{"input":"age","operator":"lessThan","value":18}]}"#,
            #"{"or":[{"input":"password","operator":"equals","valueFrom":{"input":"confirm"}},"dutch"]}"#,
            #"{"not":[{"attribute":"country","operator":"equalsIgnoringCase","value":"NL"}]}"#,
            #"[{"input":"email","operator":"endsWith","value":"@example.com"},"dutch",{"not":[{"attribute":"country","operator":"equals","value":"de"}]}]"#,
            #"["dutch","*"]"#, #"[]"#, #""dutch""#, #""*""#, #"" dutch""#, #"null"#, #"3"#,
        ]
        for (index, text) in cases.enumerated() {
            let (decoded, bridged) = try objects(text)
            let answers = [AnyValue.string(text), decoded, bridged].enumerated().map { variant, conditions in
                api.matchConditions(conditions, options: MatchConditionsOptions(type: "schema", key: "\(index).\(variant)", readers: readers))
            }
            XCTAssertEqual(Set(answers).count, 1, "\(text) \(answers)")
            // Each variant reports what it does not know once, under its own key.
            let reported = diagnostics.value.filter { $0.details["entityKey"]?.asString()?.hasPrefix("\(index).") == true }
            XCTAssertTrue(reported.isEmpty || reported.count == 3, "\(text) \(reported)")
            XCTAssertEqual(Set(reported.compactMap { $0.details["construct"]?.asString() }).count, reported.isEmpty ? 0 : 1, text)
        }
    }
}
