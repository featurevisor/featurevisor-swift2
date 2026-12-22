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

    private func json(_ text: String) throws -> AnyValue {
        try JSONDecoder().decode(AnyValue.self, from: Data(text.utf8))
    }

    func testDescribesFieldsAsJavaScriptDoes() throws {
        let members = try XCTUnwrap(expected()["members"]?.asObject())
        let schemas = Schemas(try instance([:]))
        let signUp = schemas.get("signUp")
        let business = signUp.withInput(try json(#"{"accountType":"business"}"#))
        let bank = schemas.get("payment").withInput(try json(#"{"method":"bank","amount":5000,"cardToken":"a"}"#))
        let moving = schemas.get("household").withInput(try json(#"{"moving":true}"#))
        let membership = schemas.get("membership").withInput(try json(#"""
        {"accountType":"personal","companyName":"Acme","nickname":"","seats":null,"password":"","billing":{"city":5},"guests":[{"email":" "}]}
        """#))
        let memberBusiness = schemas.get("membership").withInput(try json(#"""
        {"accountType":"business","companyName":" Acme ","nickname":"  ","billing":{"country":"nl"},"guests":[{"email":" "}]}
        """#))
        let booking = schemas.get("booking")
        let bookingStreet = booking.withInput(try json(#"{"street":"Markt","guests":[{"idType":"passport"},{}]}"#))
        let order = schemas.get("order")
        let dutchOrder = order.withInput(try json(#"{"country":"nl","payment":"giftCard"}"#), context: ["country": .string("nl"), "depositLimit": .int(500)])
        let handles: [String: SchemaHandle] = [
            "signUp": signUp, "accountType": signUp.field("accountType"), "displayName": signUp.field("displayName"),
            "taxId": signUp.field("taxId"), "businessTaxId": business.field("taxId"), "business": business,
            "newsletter": signUp.field("newsletter"), "businessNewsletter": business.field("newsletter"),
            "checkout": schemas.get("checkout"), "register": schemas.get("register"), "profile": schemas.get("profile"),
            "delivery": schemas.get("delivery"),
            "deliveryExpress": schemas.get("delivery").withInput(try json(#"{"country":"nl","express":true}"#)),
            "payment": schemas.get("payment"), "paymentIban": schemas.get("payment").field("iban"), "paymentBank": bank,
            "paymentBankMethod": bank.field("method"), "household": schemas.get("household"),
            "householdHoliday": schemas.get("household").field("holiday"), "householdMoving": moving,
            "membership": membership, "membershipCompany": membership.field("companyName"), "membershipBusiness": memberBusiness,
            "membershipBusinessCompany": memberBusiness.field("companyName"), "membershipGuest": memberBusiness.field("guests.0"),
            "booking": booking, "bookingCheckIn": booking.field("checkIn"), "bookingStreet": bookingStreet,
            "bookingStreetCity": bookingStreet.field("city"), "bookingStreetGuest": bookingStreet.field("guests.0"),
            "subscription": schemas.get("subscription"), "subscriptionReader": schemas.get("subscription").field("readers[]"),
            "subscriptionNotify": schemas.get("subscription").field("notify"),
            "order": order, "dutchOrder": dutchOrder, "dutchOrderKind": dutchOrder.field("documentKind"),
        ]
        XCTAssertEqual(handles.count, members.count, "the fixture describes as many handles as the test builds")
        for (name, handle) in handles {
            let wanted = try XCTUnwrap(members[name]?.asObject(), name)
            XCTAssertEqual(handle.path, wanted["path"]?.asString(), name)
            let keys = (wanted["fieldKeys"]?.asArray() ?? []).compactMap { $0.asString() }
            // Fields an order leaves out come in name order by code point, in every SDK.
            XCTAssertEqual(handle.fields.map(\.name), keys, "\(name) fieldKeys")
            XCTAssertEqual(handle.renderAs?.rawValue, wanted["renderAs"]?.asString(), "\(name) renderAs")
            XCTAssertEqual(handle.reads, (wanted["reads"]?.asArray() ?? []).compactMap { $0.asString() }, "\(name) reads")
            XCTAssertEqual(canonical(.object(handle.annotations)), canonical(wanted["annotations"] ?? .object([:])), "\(name) annotations")
            let constraints: AnyValue
            let options: AnyValue
            if handle.renderAs == .object {
                constraints = .object(handle.fieldConstraints.mapValues(Self.constraints))
                options = .object(handle.fieldOptions.mapValues { .array($0.map { .object($0.fields) }) })
            } else {
                constraints = Self.constraints(handle.constraints)
                options = .array(handle.options.map { .object($0.fields) })
            }
            XCTAssertEqual(canonical(constraints), canonical(wanted["constraints"] ?? .null), "\(name) constraints")
            XCTAssertEqual(canonical(options), canonical(wanted["options"] ?? .null), "\(name) options")
            XCTAssertEqual(handle.hash.map { AnyValue.string($0) }, wanted["hash"], "\(name) hash")
            var dependents: [String: AnyValue] = [:]
            for read in handle.reads { dependents[read] = .array(handle.dependents(read).sorted().map { .string($0) }) }
            let wantedDependents = (wanted["dependents"]?.asObject() ?? [:]).mapValues { list in
                AnyValue.array((list.asArray() ?? []).compactMap { $0.asString() }.sorted().map { .string($0) })
            }
            XCTAssertEqual(canonical(.object(dependents)), canonical(.object(wantedDependents)), "\(name) dependents")
            // Compared in order, which every SDK keeps without the order a datafile was written in.
            XCTAssertEqual(
                canonical(.object(["required": .array(handle.progress.required.map { .string($0) }), "missing": .array(handle.progress.missing.map { .string($0) })])),
                canonical(wanted["progress"] ?? .null), "\(name) progress"
            )
            XCTAssertEqual(handle.excluded, wanted["excluded"]?.asBool(), "\(name) excluded")
            // Nothing is `null` in a fixture, which JSON has no other way to write.
            XCTAssertEqual(canonical(handle.startingValues() ?? .null), canonical(wanted["startingValues"] ?? .null), "\(name) starting values")
            XCTAssertEqual(canonical(handle.payload ?? .null), canonical(wanted["payload"] ?? .null), "\(name) payload")
        }
    }

    func testReadsFieldPathsAsJavaScriptDoes() throws {
        let schemas = Schemas(try instance([:]))
        for testCase in try XCTUnwrap(expected()["paths"]?.asArray()) {
            let object = try XCTUnwrap(testCase.asObject())
            let field = schemas.get(object["schema"]?.asString() ?? "").field(object["field"]?.asString() ?? "")
            XCTAssertEqual(field.path, object["path"]?.asString(), "\(object["field"] ?? .null)")
            XCTAssertEqual(field.name, object["name"]?.asString(), "\(object["field"] ?? .null)")
        }
    }

    func testStartsAsJavaScriptDoes() throws {
        for testCase in try XCTUnwrap(expected()["starts"]?.asArray()) {
            let object = try XCTUnwrap(testCase.asObject())
            let schemas = Schemas(try instance([:]))
            let saved = object["saved"]
            let actual = schemas.get(object["schema"]?.asString() ?? "").startingValues(saved, context: object["context"]?.asObject())
            XCTAssertEqual(canonical(actual ?? .null), canonical(object["startingValues"] ?? .null), "\(object["schema"] ?? .null) \(saved ?? .null)")
        }
    }

    func testReadsFormDataAsJavaScriptDoes() throws {
        for testCase in try XCTUnwrap(expected()["forms"]?.asArray()) {
            let object = try XCTUnwrap(testCase.asObject())
            let schemas = Schemas(try instance([:]))
            let data = (object["data"]?.asArray() ?? []).map { pair -> URLQueryItem in
                let pair = pair.asArray() ?? []
                return URLQueryItem(name: pair[0].asString() ?? "", value: pair[1].asString())
            }
            let actual = schemas.get(object["schema"]?.asString() ?? "").fromFormData(data)
            XCTAssertEqual(canonical(actual), canonical(object["value"] ?? .null), "\(object["schema"] ?? .null) \(object["data"] ?? .null)")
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
