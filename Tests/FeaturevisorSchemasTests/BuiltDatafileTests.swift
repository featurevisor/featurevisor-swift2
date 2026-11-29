import Featurevisor
import FeaturevisorSchemas
import Foundation
import XCTest

/// conformance/schemas-datafile.json: a datafile the CLI built, with conditions
/// as JSON text, against what the JavaScript package answers for it, messages
/// and handle members included.
final class BuiltDatafileTests: XCTestCase {
    private func fixture() throws -> [String: AnyValue] {
        let data = try Data(contentsOf: URL(fileURLWithPath: "conformance/schemas-datafile.json"))
        return try JSONDecoder().decode([String: AnyValue].self, from: data)
    }

    private func instance(_ context: Context) throws -> Featurevisor {
        let datafile = try XCTUnwrap(fixture()["datafile"])
        return createFeaturevisor(FeaturevisorOptions(
            datafile: try DatafileContent.fromData(JSONEncoder().encode(datafile)),
            context: context,
            logLevel: .fatal
        ))
    }

    private func expected() throws -> [String: AnyValue] {
        try fixture()
    }

    func testIsTheVersionThisRunnerKnows() throws {
        let fixture = try fixture()
        XCTAssertEqual(fixture["kind"], .string("featurevisor.schemas-datafile"))
        XCTAssertEqual(fixture["schemaVersion"], .int(1))
    }

    func testValidatesAsJavaScriptDoes() throws {
        for testCase in try XCTUnwrap(expected()["cases"]?.asArray()) {
            let object = try XCTUnwrap(testCase.asObject())
            let schemas = Schemas(try instance(object["context"]?.asObject() ?? [:]))
            let result = schemas.validate(object["schema"]?.asString() ?? "", object["value"] ?? .null)
            let actual = result.issues.map { issue -> String in
                var plain: [String: AnyValue] = [
                    "message": .string(issue.message),
                    "path": .array(issue.path.map { part in
                        switch part {
                        case .key(let key): return .string(key)
                        case .index(let index): return .int(index)
                        }
                    }),
                    "code": .string(issue.code.rawValue),
                    "params": .object(issue.params),
                    "schema": .string(issue.schema),
                ]
                if let mutation = issue.mutation { plain["mutation"] = .string(mutation) }
                return canonical(.object(plain))
            }.sorted()
            let wanted = (object["issues"]?.asArray() ?? []).map(canonical).sorted()
            XCTAssertEqual(actual, wanted, "\(object["schema"] ?? .null) \(object["value"] ?? .null)")
        }
    }

    func testDescribesFieldsAsJavaScriptDoes() throws {
        let members = try XCTUnwrap(expected()["members"]?.asObject())
        let schemas = Schemas(try instance([:]))
        let signUp = schemas.get("signUp")
        let business = signUp.withInput(.object(["accountType": .string("business")]))
        let handles: [String: SchemaHandle] = [
            "signUp": signUp,
            "accountType": signUp.at("accountType"),
            "displayName": signUp.at("displayName"),
            "taxId": signUp.at("taxId"),
            "businessTaxId": business.at("taxId"),
            "newsletter": signUp.at("newsletter"),
            "businessNewsletter": business.at("newsletter"),
            "business": business,
            "checkout": schemas.get("checkout"),
            "register": schemas.get("register"),
        ]
        for (name, handle) in handles {
            let wanted = try XCTUnwrap(members[name]?.asObject())
            XCTAssertEqual(handle.path, wanted["path"]?.asString(), name)
            let keys = (wanted["fieldKeys"]?.asArray() ?? []).compactMap { $0.asString() }
            // Swift's dictionaries keep no key order, so only an `order` annotation orders fields.
            if handle.annotations["order"] != nil { XCTAssertEqual(handle.fields.map(\.name), keys, "\(name) fieldKeys") }
            else { XCTAssertEqual(handle.fields.map(\.name).sorted(), keys.sorted(), "\(name) fieldKeys") }
            XCTAssertEqual(handle.kind?.rawValue, wanted["kind"]?.asString(), "\(name) kind")
            XCTAssertEqual(handle.reads, (wanted["reads"]?.asArray() ?? []).compactMap { $0.asString() }, "\(name) reads")
            XCTAssertEqual(canonical(.object(handle.annotations)), canonical(wanted["annotations"] ?? .object([:])), "\(name) annotations")
            let constraints: AnyValue
            let options: AnyValue
            if handle.kind == .object {
                constraints = .object(handle.fieldConstraints.mapValues(Self.constraints))
                options = .object(handle.fieldOptions.mapValues { .array($0.map { .object($0.fields) }) })
            } else {
                constraints = Self.constraints(handle.constraints)
                options = .array(handle.options.map { .object($0.fields) })
            }
            XCTAssertEqual(canonical(constraints), canonical(wanted["constraints"] ?? .null), "\(name) constraints")
            XCTAssertEqual(canonical(options), canonical(wanted["options"] ?? .null), "\(name) options")
        }
    }

    private static func constraints(_ constraints: FieldConstraints) -> AnyValue {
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
}
