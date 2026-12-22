import Featurevisor
import FeaturevisorSchemas
import Foundation
import XCTest

/// Runs conformance/schemas-agreement.json: random schemas and values with the answers of the JavaScript
/// package. Point `FEATUREVISOR_SCHEMAS_AGREEMENT` at a longer file, from
/// scripts/generate-schemas-agreement-conformance.mjs, to run it instead.
final class AgreementConformanceTests: XCTestCase {
    private func texts(_ list: [AnyValue]?) -> [String] { (list ?? []).compactMap { $0.asString() }.sorted() }

    private func constraints(_ constraints: FieldConstraints) -> AnyValue {
        var map: [String: AnyValue] = [:]
        if constraints.required { map["required"] = .bool(true) }
        if let value = constraints.minLength { map["minLength"] = .int(value) }
        if let value = constraints.maxLength { map["maxLength"] = .int(value) }
        if let value = constraints.min { map["min"] = .double(value) }
        if let value = constraints.max { map["max"] = .double(value) }
        if let value = constraints.step { map["step"] = .double(value) }
        if constraints.multiple { map["multiple"] = .bool(true) }
        return .object(map)
    }

    private static func values(_ any: Any) -> AnyValue {
        switch any {
        case let object as [String: Any]: return .object(object.mapValues(values))
        case let list as [Any]: return .array(list.map(values))
        case let text as String: return .string(text)
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return .bool(number.boolValue) }
            return String(cString: number.objCType) == "d" ? .double(number.doubleValue) : .int(number.intValue)
        default: return .null
        }
    }

    func testEveryCase() throws {
        let file = ProcessInfo.processInfo.environment["FEATUREVISOR_SCHEMAS_AGREEMENT"] ?? "conformance/schemas-agreement.json"
        // A longer file is read as Foundation reads it and each case turned into values as it is run,
        // since decoding a file of tens of megabytes into values at once takes gigabytes.
        let fixture = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: file))) as? [String: Any])
        XCTAssertEqual(fixture["kind"] as? String, "featurevisor.schemas-agreement")
        XCTAssertEqual(fixture["schemaVersion"] as? Int, 1)
        let cases = try XCTUnwrap(fixture["cases"] as? [Any])
        XCTAssertFalse(cases.isEmpty)

        for (index, testCase) in cases.enumerated() {
            // One pool for each case, since Foundation's regular expressions autorelease what they find and a
            // test method that never returns would keep it all.
            try autoreleasepool { try check(index, testCase) }
        }
    }

    private func check(_ index: Int, _ testCase: Any) throws {
        let object = try XCTUnwrap(Self.values(testCase).asObject())
        let datafile: AnyValue = .object([
            "schemaVersion": .string("4"), "revision": .string("1"), "segments": .object([:]),
            "features": .object([:]), "variables": .object([:]), "schemas": try XCTUnwrap(object["schemas"]),
        ])
        let f = createFeaturevisor(FeaturevisorOptions(
            datafile: try DatafileContent.fromData(JSONEncoder().encode(datafile)), logLevel: .fatal
        ))
        let schemas = Schemas(f)
        let handle = schemas.get("form")
        XCTAssertEqual(handle.reads.sorted(), texts(object["reads"]?.asArray()), "case \(index) reads")
        for (position, value) in (object["values"]?.asArray() ?? []).enumerated() {
            let expected = try XCTUnwrap(value.asObject())
            let given = expected["value"] ?? .null
            let label = "case \(index) value \(position)"
            let detail = "\n schemas: \(canonical(try XCTUnwrap(object["schemas"])))\n value: \(canonical(given))"

            let result = handle.validate(given)
            func plain(_ issue: SchemaIssue) -> String {
                var map: [String: AnyValue] = [
                    "message": .string(issue.message), "path": .array(issue.path.map { step -> AnyValue in if case .key(let key) = step { return .string(key) } else if case .index(let index) = step { return .int(index) } else { return .null } }), "code": .string(issue.code.rawValue),
                    "params": .object(issue.params), "schema": .string("form"),
                ]
                if let mutation = issue.mutation { map["mutation"] = .string(mutation) }
                return canonical(.object(map))
            }
            let wanted = (expected["issues"]?.asArray() ?? []).map { issue -> String in
                var map = issue.asObject() ?? [:]
                map["schema"] = .string("form")
                return canonical(.object(map))
            }
            XCTAssertEqual(result.issues.map(plain).sorted(), wanted.sorted(), "\(label) issues\(detail)")
            if result.issues.isEmpty {
                XCTAssertEqual(canonical(result.value ?? .null), canonical(expected["validated"] ?? .null), "\(label) validated\(detail)")
            }
            let view = handle.withInput(given)
            XCTAssertEqual(canonical(view.payload ?? .null), canonical(expected["payload"] ?? .null), "\(label) payload\(detail)")
            let progress = view.progress
            XCTAssertEqual(
                canonical(.object(["required": .array(progress.required.map { .string($0) }), "missing": .array(progress.missing.map { .string($0) })])),
                canonical(expected["progress"] ?? .null), "\(label) progress\(detail)"
            )
            XCTAssertEqual(canonical(handle.startingValues(given) ?? .null), canonical(expected["startingValues"] ?? .null), "\(label) starting values\(detail)")
            for (path, wantedField) in expected["fields"]?.asObject() ?? [:] {
                let wantedField = wantedField.asObject() ?? [:]
                let field = view.field(path)
                let constraints: AnyValue, options: AnyValue
                if field.renderAs == .object {
                    constraints = .object(field.fieldConstraints.mapValues(self.constraints))
                    options = .object(field.fieldOptions.mapValues { .array($0.map { .object($0.fields) }) })
                } else {
                    constraints = self.constraints(field.constraints)
                    options = .array(field.options.map { .object($0.fields) })
                }
                let got: [String: AnyValue] = [
                    "constraints": constraints, "options": options,
                    "renderAs": field.renderAs.map { .string($0.rawValue) } ?? .null, "excluded": .bool(field.excluded),
                ]
                for name in ["constraints", "options", "renderAs", "excluded"] {
                    XCTAssertEqual(canonical(got[name] ?? .null), canonical(wantedField[name] ?? .null), "\(label) field \(path) \(name)\(detail)")
                }
                XCTAssertEqual(view.dependents(path).sorted(), texts(wantedField["dependents"]?.asArray()), "\(label) field \(path) dependents\(detail)")
            }
        }
        schemas.close()
        f.close()
    }
}
