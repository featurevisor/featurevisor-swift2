import Featurevisor
import FeaturevisorSchemas
import Foundation
import XCTest

/// The snippets of the README's schemas part, run against the datafile of conformance/schemas-datafile.json.
final class ReadmeSchemasTests: XCTestCase {
    private func instance() throws -> Featurevisor {
        let data = try Data(contentsOf: URL(fileURLWithPath: "conformance/schemas-datafile.json"))
        let fixture = try JSONDecoder().decode([String: AnyValue].self, from: data)
        let datafile = try XCTUnwrap(fixture["datafile"])
        return createFeaturevisor(FeaturevisorOptions(
            datafile: try DatafileContent.fromData(JSONEncoder().encode(datafile)), logLevel: .fatal
        ))
    }

    func testStartAForm() throws {
        let s = Schemas(try instance())
        let signUp = s.get("signUp")

        XCTAssertEqual(signUp.startingValues(), .object(["accountType": .string("personal"), "newsletter": .bool(true)]))
        let saved = signUp.startingValues(.object(["id": .int(7), "displayName": .string("Ada"), "accountType": .null]))
        XCTAssertEqual(saved?.asObject()?["displayName"], .string("Ada"))
        XCTAssertNil(saved?.asObject()?["id"])
        XCTAssertNil(saved?.asObject()?["accountType"])
    }

    func testLeaveOutWhatDoesNotApplyAndShowWhatIsLeft() throws {
        let s = Schemas(try instance())
        let signUp = s.get("signUp")

        let view = signUp.withInput(.object([
            "email": .string("user-1@example.com"),
            "displayName": .string("Ada"),
            "accountType": .string("personal"),
            "taxId": .string("NL123456789B01"),
        ]))
        XCTAssertFalse(view.fields.filter { !$0.excluded }.isEmpty)
        XCTAssertEqual(view.payload?.asObject()?["displayName"], .string("Ada"))

        let progress = signUp.withInput(.object(["accountType": .string("business"), "displayName": .string("Ada")])).progress
        XCTAssertTrue(progress.required.contains("taxId"))
        XCTAssertTrue(progress.missing.contains("taxId"))
        XCTAssertFalse(progress.missing.contains("displayName"))
    }

    func testValidateAgainAtTheRightTime() throws {
        let f = try instance()
        let s = Schemas(f)
        XCTAssertTrue(s.get("signUp").dependents("accountType").contains("taxId"))
        let order = s.get("order")
        let before = order.version
        f.setContext(["depositLimit": .int(500)])
        XCTAssertNotEqual(order.version, before)
    }

    func testReadFormDataAndOrderIssues() throws {
        let s = Schemas(try instance())
        var body = URLComponents()
        body.percentEncodedQuery = "country=nl&amount=12&newsletter=on&notify.sms=true"
        let subscription = s.get("subscription")
        let value = subscription.fromFormData(body.queryItems ?? [])
        XCTAssertEqual(value.asObject()?["amount"], .int(12))
        _ = subscription.validate(value)

        let signUp = s.get("signUp")
        let result = signUp.validate(.object(["displayName": .string("A")]))
        let issues = orderIssues(result.issues, handle: signUp)
        XCTAssertEqual(issues.count, result.issues.count)
        let absent: AnyValue? = nil
        XCTAssertEqual(signUp.field("displayName").validate(absent).issues.map(\.code), [.required])
        XCTAssertTrue(signUp.field("taxId").validate(absent).isValid)
    }
}
