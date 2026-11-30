import Foundation
import XCTest
@testable import Featurevisor

/// Runs conformance/sdk-sections.json: sections change no evaluation, and modules read them by entry.
final class SectionsConformanceTests: XCTestCase {
    private func fixture() throws -> [String: AnyValue] {
        let data = try Data(contentsOf: URL(fileURLWithPath: "conformance/sdk-sections.json"))
        let fixture = try JSONDecoder().decode([String: AnyValue].self, from: data)
        XCTAssertEqual(fixture["kind"], .string("featurevisor.sdk-sections"))
        XCTAssertEqual(fixture["schemaVersion"], .int(1))
        return fixture
    }

    private func datafileText(_ value: AnyValue?) throws -> String {
        if case .string(let text)? = value { return text }
        return String(decoding: try JSONEncoder().encode(XCTUnwrap(value)), as: UTF8.self)
    }

    func testSectionsChangeNoEvaluation() throws {
        guard case .array(let cases)? = try fixture()["evaluationCases"] else { return XCTFail("no cases") }
        for testCase in cases {
            let object = try XCTUnwrap(testCase.asObject())
            let datafile = try DatafileContent.fromJSON(datafileText(object["datafile"]))
            let f = createFeaturevisor(FeaturevisorOptions(
                datafile: datafile,
                context: object["context"]?.asObject() ?? [:],
                logLevel: .fatal
            ))
            for _ in 0..<2 {
                for result in try XCTUnwrap(object["results"]?.asArray()) {
                    let entry = try XCTUnwrap(result.asObject())
                    let args = try XCTUnwrap(entry["args"]?.asArray()).compactMap { $0.asString() }
                    let actual: AnyValue?
                    switch entry["method"]?.asString() {
                    case "isEnabled": actual = .bool(f.isEnabled(args[0]))
                    case "getVariation": actual = f.getVariation(args[0]).map { .string($0) } ?? .null
                    case "getVariable": actual = args.count == 1 ? f.getVariable(args[0]) : f.getVariable(args[0], args[1])
                    default: return XCTFail("unknown method")
                    }
                    XCTAssertEqual(actual, entry["value"], "\(object["name"] ?? .null) \(args)")
                }
            }
        }
    }

    func testSectionsCarryThroughMergeAndReplace() throws {
        guard case .array(let cases)? = try fixture()["carriageCases"] else { return XCTFail("no cases") }
        for testCase in cases {
            let object = try XCTUnwrap(testCase.asObject())
            let name = object["name"]?.asString() ?? ""
            let api = ConcurrencyBox<FeaturevisorModuleApi?>(nil)
            let events = ConcurrencyBox<[[String: AnyValue]]>([])
            let initial = try XCTUnwrap(object["initial"]?.asObject())
            let f = createFeaturevisor(FeaturevisorOptions(
                datafile: try DatafileContent.fromJSON(datafileText(initial["datafile"])),
                logLevel: .fatal
            ))
            f.addModule(FeaturevisorModule(name: "sections", setup: { api.value = $0 }))
            _ = f.on(.datafileSet) { payload in events.mutate { $0.append(payload.params) } }
            try expect("\(name) initially", api.value!, object["expectInitial"], details: nil)

            for (index, operation) in (object["operations"]?.asArray() ?? []).enumerated() {
                let step = try XCTUnwrap(operation.asObject())
                XCTAssertEqual(step["action"], .string("setDatafile"))
                f.setDatafile(json: try datafileText(step["datafile"]), replace: step["replace"]?.asBool() ?? false)
                try expect("\(name) after operation \(index)", api.value!, step["expect"], details: events.value.last)
            }
        }
    }

    private func expect(_ name: String, _ api: FeaturevisorModuleApi, _ expected: AnyValue?, details: [String: AnyValue]?) throws {
        let expected = try XCTUnwrap(expected?.asObject())
        if case .object(let sections)? = expected["sections"] {
            let actual = try XCTUnwrap(details?["sections"]?.asObject(), name)
            XCTAssertEqual(Set(actual.keys), Set(sections.keys), "\(name): sections")
            for (key, value) in sections {
                XCTAssertEqual(strings(actual[key]), strings(value), "\(name): changed entries of \(key)")
            }
        }
        if case .object(let entryKeys)? = expected["entryKeys"] {
            for (key, value) in entryKeys {
                XCTAssertEqual(Set(api.getEntryKeys(key)), strings(value), "\(name): entry keys of \(key)")
            }
        }
        for entry in expected["entries"]?.asArray() ?? [] {
            let fields = try XCTUnwrap(entry.asObject())
            let actual = api.getEntry(fields["section"]?.asString() ?? "", fields["key"]?.asString() ?? "")
            if fields["value"] == .null { XCTAssertNil(actual, "\(name): entry is absent") }
            else { XCTAssertEqual(actual, fields["value"], "\(name): entry") }
        }
    }

    func testDecodingAndEncodingKeepSections() throws {
        let text = #"{"schemaVersion":"4","revision":"1","segments":{},"features":{},"variables":{},"schemas":{"signUp":{"hash":"s1","type":"object"}},"note":"kept"}"#
        let datafile = try DatafileContent.fromJSON(text)
        XCTAssertEqual(datafile.section("schemas")?["signUp"]?.asObject()?["hash"], .string("s1"))
        XCTAssertNil(datafile.section("note"))
        XCTAssertEqual(datafile.sections["note"], .string("kept"))
        let written = try JSONDecoder().decode([String: AnyValue].self, from: Data(try datafile.toJSON().utf8))
        XCTAssertEqual(written["note"], .string("kept"))
        XCTAssertNotNil(written["schemas"]?.asObject()?["signUp"])
        XCTAssertNil(written["sections"])
    }
}

private func strings(_ value: AnyValue?) -> Set<String> {
    Set((value?.asArray() ?? []).compactMap { $0.asString() })
}
