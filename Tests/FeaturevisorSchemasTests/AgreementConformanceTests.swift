import Featurevisor
import FeaturevisorSchemas
import Foundation
import XCTest

/// Runs conformance/schemas-agreement.json: random schemas and values with the answers of the JavaScript
/// package. Point `FEATUREVISOR_SCHEMAS_AGREEMENT` at a longer file, from
/// scripts/generate-schemas-agreement-conformance.mjs, to run it instead.
final class AgreementConformanceTests: XCTestCase {
    private func texts(_ list: [AnyValue]?) -> [String] { (list ?? []).compactMap { $0.asString() }.sorted() }

    /// The byte range of each case of a file, found without decoding it, so a file of tens of megabytes is
    /// never held as values at once. Foundation's own reader would drop a text's first U+FEFF.
    private static func caseRanges(_ data: Data) -> [Swift.Range<Int>] {
        var ranges: [Swift.Range<Int>] = []
        var depth = 0, start = 0
        var inText = false, escaped = false
        for (index, byte) in data.enumerated() {
            if inText {
                if escaped { escaped = false } else if byte == 0x5C { escaped = true } else if byte == 0x22 { inText = false }
                continue
            }
            switch byte {
            case 0x22: inText = true
            case 0x7B, 0x5B:
                depth += 1
                if depth == 3 && byte == 0x7B { start = index }
            case 0x7D, 0x5D:
                if depth == 3 && byte == 0x7D { ranges.append(start..<index + 1) }
                depth -= 1
            default: break
            }
        }
        return ranges
    }

    func testEveryCase() throws {
        let file = ProcessInfo.processInfo.environment["FEATUREVISOR_SCHEMAS_AGREEMENT"] ?? "conformance/schemas-agreement.json"
        let data = try Data(contentsOf: URL(fileURLWithPath: file))
        let head = String(decoding: data.prefix(400), as: UTF8.self)
        XCTAssertTrue(head.contains("\"kind\": \"featurevisor.schemas-agreement\"") || head.contains("\"kind\":\"featurevisor.schemas-agreement\""))
        XCTAssertTrue(head.contains("\"schemaVersion\": 2") || head.contains("\"schemaVersion\":2"))
        let ranges = Self.caseRanges(data)
        // The segments are objects as deep as a case is, so the cases are those after their key.
        let start = try XCTUnwrap(data.range(of: Data("\"cases\":".utf8))).upperBound
        let cases = ranges.filter { $0.lowerBound > start }
        XCTAssertFalse(cases.isEmpty)
        // What every case's datafile holds sits before the cases, so it is read without decoding them.
        let shared = String(decoding: data[..<(start - 8)], as: UTF8.self)
        let top = try JSONDecoder().decode(AnyValue.self, from: Data((shared.trimmingCharacters(in: CharacterSet(charactersIn: ", \n")) + "}").utf8))
        let segments = try XCTUnwrap(top.asObject()?["segments"])
        let variables = try XCTUnwrap(top.asObject()?["variables"])

        for (index, range) in cases.enumerated() {
            // One pool for each case, since Foundation's regular expressions autorelease what they find and a
            // test method that never returns would keep it all.
            try autoreleasepool { try check(index, JSONDecoder().decode(AnyValue.self, from: data[range]), segments: segments, variables: variables) }
        }
    }

    private func check(_ index: Int, _ testCase: AnyValue, segments: AnyValue, variables: AnyValue) throws {
        let object = try XCTUnwrap(testCase.asObject())
        let datafile: AnyValue = .object([
            "schemaVersion": .string("4"), "revision": .string("1"), "segments": segments,
            "features": .object([:]), "variables": variables, "schemas": try XCTUnwrap(object["schemas"]),
        ])
        let f = createFeaturevisor(FeaturevisorOptions(
            datafile: try DatafileContent.fromData(JSONEncoder().encode(datafile)),
            context: object["context"]?.asObject() ?? [:], logLevel: .fatal
        ))
        let schemas = Schemas(f)
        let handle = schemas.get("form")
        XCTAssertEqual(handle.reads.sorted(), texts(object["reads"]?.asArray()), "case \(index) reads")
        for (position, value) in (object["values"]?.asArray() ?? []).enumerated() {
            let expected = try XCTUnwrap(value.asObject())
            let given = expected["value"] ?? .null
            let detail = "\n schemas: \(canonical(try XCTUnwrap(object["schemas"])))\n context: \(canonical(object["context"] ?? .null))\n value: \(canonical(given))"
            func same(_ what: String, _ actual: AnyValue?, _ wanted: AnyValue?) {
                XCTAssertEqual(canonical(actual ?? .null), canonical(wanted ?? .null), "case \(index) value \(position) \(what)\(detail)")
            }

            let result = handle.validate(given)
            let view = handle.withInput(given)
            same("issues", try issues(result.issues), sorted(expected["issues"]?.asArray()))
            if result.issues.isEmpty {
                same("validated", result.value, expected["validated"])
            } else {
                same("flat", try flat(try json(result.flattened)), try flat(expected["flat"] ?? .null))
                let ordered = orderIssues(result.issues, handle: view).map { AnyValue.array($0.path.map { if case .key(let key) = $0 { return .string(key) } else if case .index(let at) = $0 { return .int(at) } else { return .null } }) }
                same("ordered", ranked(view, ordered), ranked(view, expected["ordered"]?.asArray() ?? []))
            }
            same("payload", view.payload, expected["payload"])
            same("progress", try json(view.progress), expected["progress"])
            same("starting values", handle.startingValues(given), expected["startingValues"])
            let post = (expected["post"]?.asArray() ?? []).map { pair -> (String, String) in
                let pair = pair.asArray() ?? []
                return (pair.first?.asString() ?? "", pair.last?.asString() ?? "")
            }
            same("posted", handle.fromFormData(post), expected["posted"])

            for (path, wantedField) in expected["fields"]?.asObject() ?? [:] {
                let field = view.field(path)
                let constraints: AnyValue, options: AnyValue
                if field.renderAs == .object {
                    constraints = .object(try field.fieldConstraints.mapValues { try json($0) })
                    options = .object(try field.fieldOptions.mapValues { try json($0) })
                } else {
                    constraints = try json(field.constraints)
                    options = try json(field.options)
                }
                let got: [String: AnyValue] = [
                    "annotations": .object(field.annotations), "constraints": constraints, "options": options,
                    "renderAs": field.renderAs.map { .string($0.rawValue) } ?? .null, "excluded": .bool(field.excluded),
                    "dependents": .array(handle.dependents(path).sorted().map { .string($0) }),
                    "issues": try issues(field.validate(valueAt(given, path)).issues),
                ]
                // The fixture leaves out what is empty, false or without an answer.
                let empty: [AnyValue] = [.null, .bool(false), .string(""), .array([]), .object([:])]
                var wanted = wantedField.asObject() ?? [:]
                for name in ["dependents", "issues"] where wanted[name] != nil { wanted[name] = sorted(wanted[name]?.asArray()) }
                same("field \(path)", .object(got.filter { !empty.contains($0.value) }), .object(wanted))
            }
        }
        schemas.close()
        f.close()
    }

    private func json<T: Encodable>(_ value: T) throws -> AnyValue {
        try JSONDecoder().decode(AnyValue.self, from: JSONEncoder().encode(value))
    }

    private func sorted(_ list: [AnyValue]?) -> AnyValue {
        .array((list ?? []).sorted { canonical($0) < canonical($1) })
    }

    /// Issues as the fixture records them, without their schema, in a fixed order.
    private func issues(_ list: [SchemaIssue]) throws -> AnyValue {
        sorted(try list.map { issue in
            var object = try json(issue).asObject() ?? [:]
            object["schema"] = nil
            return .object(object)
        })
    }

    private func flat(_ flat: AnyValue) throws -> AnyValue {
        let object = try XCTUnwrap(flat.asObject())
        return .object([
            "formErrors": sorted(object["formErrors"]?.asArray()),
            "fieldErrors": .object((object["fieldErrors"]?.asObject() ?? [:]).mapValues { sorted($0.asArray()) }),
        ])
    }

    /// Each path cut at the first key the handle does not list, repeats dropped. Issues past such a key
    /// have no order of their own, so they keep the order validation found them in, which differs from
    /// one platform to another.
    private func ranked(_ handle: SchemaHandle, _ paths: [AnyValue]) -> AnyValue {
        var places: [AnyValue] = []
        for path in paths {
            var at = handle
            var place: [AnyValue] = []
            for part in path.asArray() ?? [] {
                if case .string(let name) = part {
                    let listed = at.fields.first { $0.name == name }
                    guard let listed else { place.append(.string("past")); break }
                    at = listed
                } else {
                    at = at.field(part.asInt() ?? 0)
                }
                place.append(part)
            }
            if places.last != .array(place) { places.append(.array(place)) }
        }
        return .array(places)
    }

    /// The value at a field's path, nil where the value holds nothing there.
    private func valueAt(_ value: AnyValue, _ path: String) -> AnyValue? {
        var held: AnyValue? = value
        for part in path.split(separator: ".") {
            switch held {
            case .object(let object)?: held = object[String(part)]
            case .array(let list)?: held = Int(part).flatMap { $0 < list.count ? list[$0] : nil }
            default: return nil
            }
        }
        return held
    }
}
