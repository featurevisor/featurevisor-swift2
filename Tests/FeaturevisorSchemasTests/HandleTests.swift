import Featurevisor
@testable import FeaturevisorSchemas
import Foundation
import XCTest

/// What a handle answers that the shared fixtures cannot hold: its wire shape, typed parse, checks in
/// code, versions, dependents and subscribers.
final class HandleTests: XCTestCase {
    private func schemas(_ json: String) throws -> Schemas {
        let datafile = #"{"schemaVersion":"4","revision":"1","segments":{},"features":{},"variables":{},"schemas":"# + json + "}"
        return Schemas(createFeaturevisor(FeaturevisorOptions(datafile: try DatafileContent.fromJSON(datafile), logLevel: .fatal)))
    }

    private func json<T: Encodable>(_ value: T) throws -> AnyValue {
        let encoder = JSONEncoder()
        return try JSONDecoder().decode(AnyValue.self, from: encoder.encode(value))
    }

    private func value(_ text: String) throws -> AnyValue {
        try JSONDecoder().decode(AnyValue.self, from: Data(text.utf8))
    }

    private let signUp = #"{"signUp":{"hash":"s","type":"object","required":["name","age"],"properties":{"name":{"type":"string","minLength":3,"maxLength":10,"annotations":{"title":"Name"}},"age":{"type":"integer","minimum":18,"maximum":99},"plan":{"type":"string","enum":["free","pro"]},"tags":{"type":"array","items":{"type":"string"}}}}}"#

    func testAFailingResultSerialisesInTheJavaScriptShape() throws {
        let s = try schemas(signUp)
        let result = s.validate("signUp", try value(#"{"name":"Al","age":12}"#))
        XCTAssertFalse(result.isValid)
        let issue = try XCTUnwrap(try json(result.issues.first { $0.field == "name" }).asObject())
        XCTAssertEqual(Set(issue.keys), ["message", "path", "code", "params", "schema"])
        XCTAssertEqual(issue["path"], .array([.string("name")]))
        XCTAssertEqual(issue["code"], .string("minLength"))
        XCTAssertEqual(issue["schema"], .string("signUp"))
        XCTAssertEqual(issue["params"]?.asObject()?["minLength"], .int(3))

        let flat = try XCTUnwrap(try json(result.flattened).asObject())
        XCTAssertEqual(Set(flat.keys), ["formErrors", "fieldErrors"])
        XCTAssertEqual(flat["formErrors"], .array([]))
        XCTAssertEqual(Set(flat["fieldErrors"]?.asObject()?.keys ?? [:].keys), ["age", "name"])

        let mutated = SchemaIssue(message: "m", path: [.key("rows"), .index(1)], code: "mine", schema: "x", mutation: "dutch")
        let shown = try XCTUnwrap(try json(mutated).asObject())
        XCTAssertEqual(shown["path"], .array([.string("rows"), .int(1)]))
        XCTAssertEqual(shown["mutation"], .string("dutch"))
        XCTAssertEqual(shown["params"], .object([:]))
    }

    func testConstraintsOptionsAndProgressUseTheJavaScriptNames() throws {
        let s = try schemas(signUp)
        let handle = s.get("signUp")
        let name = try XCTUnwrap(try json(handle.field("name").constraints).asObject())
        XCTAssertEqual(name, ["required": .bool(true), "minLength": .int(3), "maxLength": .int(10)])
        let age = try XCTUnwrap(try json(handle.field("age").constraints).asObject())
        XCTAssertEqual(age["min"], .int(18))
        XCTAssertEqual(age["max"], .int(99))
        XCTAssertEqual(age["step"], .int(1))
        XCTAssertEqual(try json(handle.field("tags").constraints), .object(["multiple": .bool(true)]))
        XCTAssertEqual(try json(FieldConstraints()), .object([:]))

        let options = try json(handle.field("plan").options)
        XCTAssertEqual(options, .array([.object(["value": .string("free")]), .object(["value": .string("pro")])]))

        let progress = try XCTUnwrap(try json(handle.withInput(try value(#"{"name":"Ada"}"#)).progress).asObject())
        XCTAssertEqual(progress["required"], .array([.string("name"), .string("age")]))
        XCTAssertEqual(progress["missing"], .array([.string("age")]))
    }

    func testAnyListOfIssuesIsFlattenedAndOrderedWithOneOfYourOwn() throws {
        let s = try schemas(signUp)
        let handle = s.get("signUp")
        let result = handle.validate(try value(#"{"name":"Ada","age":12}"#))
        let taken = SchemaIssue(message: "That name is taken", path: [.key("name")], code: "taken")
        let all = result.issues + [taken]
        let flat = flattenIssues(all)
        XCTAssertEqual(flat.fieldErrors["name"], ["That name is taken"])
        XCTAssertEqual(flat.fieldErrors["age"]?.count, 1)
        XCTAssertEqual(orderIssues(all.reversed(), handle: handle).map(\.field), ["age", "name"])
        XCTAssertEqual(taken.params, [:])
        XCTAssertEqual(taken.schema, "")
    }

    private struct Account: Decodable, Equatable {
        var name: String
        var age: Int
        var plan: String?
    }

    private struct Body: Encodable {
        var name: String
        var age: Int
        var plan: String?
    }

    func testParseAsDecodesTheValueTheRulesRead() throws {
        let schema = #"{"a":{"hash":"a","type":"object","required":["name","age"],"properties":{"name":{"type":"string","trim":true},"age":{"type":"integer"},"plan":{"type":"string","blank":"absent"}}}}"#
        let s = try schemas(schema)
        let account = try s.parse("a", Body(name: " Ada ", age: 36, plan: ""), as: Account.self)
        XCTAssertEqual(account, Account(name: "Ada", age: 36, plan: nil))
        XCTAssertEqual(try s.get("a").parse(Body(name: "Al", age: 1, plan: "pro"), as: Account.self), Account(name: "Al", age: 1, plan: "pro"))
        do {
            _ = try s.parse("a", try value(#"{"name":"x"}"#), as: Account.self)
            XCTFail("expected issues")
        } catch let error as SchemaError {
            XCTAssertEqual(error.issues.map(\.code), [.required])
        }
        XCTAssertThrowsError(try s.parse("a", try value(#"{"name":"x","age":1,"plan":"p"}"#), as: Int.self)) { XCTAssertTrue($0 is DecodingError) }
    }

    func testARawFormBodyIsReadInTheOrderPosted() throws {
        let schema = #"{"f":{"hash":"f","type":"object","properties":{"name":{"type":"string"},"age":{"type":"integer"},"tags":{"type":"array","items":{"type":"string"}},"agree":{"type":"boolean"}}}}"#
        let h = try schemas(schema).get("f")
        let body = "name=Ada+Lovelace%21&age=36&tags=a&tags=b%20c&agree=on&unknown=1&&bad=%zz%&caf%C3%A9="
        XCTAssertEqual(h.fromFormData(body), try value(#"{"name":"Ada Lovelace!","age":36,"tags":["a","b c"],"agree":true}"#))
        XCTAssertEqual(h.fromFormData(body), h.fromFormData([
            URLQueryItem(name: "name", value: "Ada Lovelace!"), URLQueryItem(name: "age", value: "36"),
            URLQueryItem(name: "tags", value: "a"), URLQueryItem(name: "tags", value: "b c"), URLQueryItem(name: "agree", value: "on"),
        ]))
        // Bytes that are not UTF-8 never raise.
        _ = h.fromFormData("name=%FF%FE&age=%")
    }

    func testAnUnknownKeyLeavesNothingBehind() throws {
        let s = try schemas(signUp)
        for index in 0..<2000 {
            let result = s.validate("missing\(index)", AnyValue.object([:]))
            XCTAssertEqual(result.issues.map(\.code), [.schemaNotFound])
            _ = s.get("missing\(index)").progress
            _ = s.get("missing\(index)").excluded
        }
        XCTAssertEqual(s.keys, ["signUp"])
    }

    func testAMessageReadsTheContextOfAValidationThatReadNothing() throws {
        let datafile = #"{"schemaVersion":"4","revision":"1","segments":{},"features":{},"variables":{},"schemas":{"a":{"hash":"a","type":"string","minLength":3}}}"#
        let f = createFeaturevisor(FeaturevisorOptions(datafile: try DatafileContent.fromJSON(datafile), context: ["country": .string("nl")], logLevel: .fatal))
        let seen = Box<[String]>([])
        let s = Schemas(f, options: SchemasOptions(messages: [.minLength: .custom { _, info in
            seen.mutate { $0.append("\(info.context["country"]?.asString() ?? "")\(info.context["plan"]?.asString() ?? "")") }
            return "short"
        }]))
        let result = s.validate("a", AnyValue.string("ab"), context: ["plan": .string("pro")])
        XCTAssertEqual(result.issues.map(\.message), ["short"])
        XCTAssertEqual(seen.value, ["nlpro"])
        XCTAssertTrue(s.isValid("a", AnyValue.string("abc")))
    }

    func testADatafileWithTheSameRevisionIsNotServedStaleToAHeldView() throws {
        func datafile(_ country: String) -> String {
            #"{"schemaVersion":"4","revision":"1","features":{},"variables":{},"segments":{"dutch":{"conditions":[{"attribute":"country","operator":"equals","value":""# + country + #""}]}},"schemas":{"signUp":{"hash":"s","type":"object","properties":{"taxId":{"type":"string"}},"required":[],"mutations":[{"key":"dutch","conditions":["dutch"],"operations":[{"op":"append","path":["required"],"value":"taxId"}]}]}}}"#
        }
        let f = createFeaturevisor(FeaturevisorOptions(datafile: try DatafileContent.fromJSON(datafile("nl")), context: ["country": .string("nl")], logLevel: .fatal))
        let s = Schemas(f)
        let view = s.get("signUp").withInput(AnyValue.object([:]))
        XCTAssertTrue(view.field("taxId").constraints.required)
        XCTAssertTrue(f.setDatafile(try DatafileContent.fromJSON(datafile("de"))))
        XCTAssertFalse(s.get("signUp").withInput(AnyValue.object([:])).field("taxId").constraints.required)
        XCTAssertFalse(view.field("taxId").constraints.required)
        XCTAssertTrue(s.validate("signUp", AnyValue.object([:])).isValid)
    }

    func testAFieldFarPastTheEndOfAListIsValidatedOnItsOwn() throws {
        let s = try schemas(#"{"rows":{"hash":"r","type":"object","properties":{"items":{"type":"array","items":{"type":"object","properties":{"name":{"type":"string","minLength":2}}}}}}}"#)
        let view = s.get("rows").withInput(AnyValue.object(["items": .array([])]))
        let start = Date()
        let result = view.field("items.900000000.name").validate(AnyValue.string("x"))
        XCTAssertEqual(result.issues.map(\.code), [.minLength])
        _ = view.field("items.900000000.name").constraints
        XCTAssertLessThan(Date().timeIntervalSince(start), 1)
    }

    func testNullAndZeroDoNotShareAFingerprint() {
        XCTAssertNotEqual(JSON.fingerprint(.object(["const": .null])), JSON.fingerprint(.object(["const": .int(0)])))
        XCTAssertNotEqual(JSON.fingerprint(.array([.null])), JSON.fingerprint(.array([.int(0)])))
        XCTAssertNotEqual(JSON.fingerprint(.bool(false)), JSON.fingerprint(.int(0)))
    }

    func testAFormsMessagesCanBeNestedAsASchemasAre() throws {
        let s = try schemas(#"{"a":{"hash":"a","type":"object","properties":{"address":{"type":"object","properties":{"city":{"type":"string","minLength":3}}},"rows":{"type":"array","items":{"type":"object","properties":{"name":{"type":"string","minLength":3}}}}}}}"#)
        let nested = s.get("a", options: HandleOptions(nestedMessages: [
            "address": ["city": ["minLength": "City is short"]],
            "rows": ["[]": ["name": ["minLength": "Row name is short"]]],
        ]))
        let written = s.get("a", options: HandleOptions(messages: [
            "address.city": [.minLength: "City is short"], "rows[].name": [.minLength: "Row name is short"],
        ]))
        let value = try value(#"{"address":{"city":"x"},"rows":[{"name":"y"},{"name":"zz"}]}"#)
        let first = nested.validate(value).issues.map(\.message).sorted()
        XCTAssertEqual(first, ["City is short", "Row name is short", "Row name is short"])
        XCTAssertEqual(first, written.validate(value).issues.map(\.message).sorted())
        let both = s.get("a", options: HandleOptions(nestedMessages: ["address.city": ["minLength": "Written out in a tree"]]))
        XCTAssertEqual(both.validate(value).issues.first { $0.field == "address.city" }?.message, "Written out in a tree")
    }

    func testIsValidAndParseWaitForChecksToo() async throws {
        let s = try schemas(#"{"a":{"hash":"a","type":"string"}}"#)
        let handle = s.get("a", options: HandleOptions(refine: [Refinement("free", asyncCheck: { value, _ in
            try await Task.sleep(nanoseconds: 1_000_000)
            return value.asString() == "free"
        })]))
        let free = AnyValue.string("free"), taken = AnyValue.string("taken")
        let yes = try await handle.isValid(free)
        let no = try await handle.isValid(taken)
        XCTAssertTrue(yes)
        XCTAssertFalse(no)
        let parsed = try await handle.parse(free)
        XCTAssertEqual(parsed, free)
        do {
            _ = try await handle.parse(taken)
            XCTFail("expected issues")
        } catch is SchemaError {}
        // Without waiting, a check that answers later fails closed, as validate does.
        XCTAssertEqual(waitless(handle, free).map(\.code), [.refineError])
        XCTAssertFalse(waitlessIsValid(handle, free))
    }

    /// The call a synchronous caller makes, where Swift would pick the asynchronous overload in an async test.
    private func waitless(_ handle: SchemaHandle, _ value: AnyValue) -> [SchemaIssue] {
        handle.validate(value).issues
    }

    private func waitlessIsValid(_ handle: SchemaHandle, _ value: AnyValue) -> Bool {
        handle.isValid(value)
    }

    func testAResultSerialisesAsStandardSchemaDoes() throws {
        let s = try schemas(signUp)
        let passed = try json(s.validate("signUp", try value(#"{"name":"Ada","age":30}"#)))
        XCTAssertEqual(Set(passed.asObject()?.keys ?? [:].keys), ["value"])
        let failed = try json(s.validate("signUp", try value(#"{"name":"A","age":30}"#)))
        XCTAssertEqual(Set(failed.asObject()?.keys ?? [:].keys), ["issues"])
    }

    func testKeysAreInCodePointOrderAndPairsAreRead() throws {
        let s = try schemas(#"{"zeta":{"type":"string"},"Alpha":{"type":"string"},"alpha":{"type":"string"}}"#)
        XCTAssertEqual(s.keys, ["Alpha", "alpha", "zeta"])
        let handle = try schemas(#"{"f":{"hash":"f","type":"object","properties":{"age":{"type":"integer"}}}}"#).get("f")
        XCTAssertEqual(handle.fromFormData([("age", "12")]), try value(#"{"age":12}"#))
    }

    func testAFailedCheckGivesParamsForItsMessageAndChecksOnOnePlaceStopAtTheFirstFailure() async throws {
        let s = try schemas(#"{"a":{"hash":"a","type":"object","properties":{"slug":{"type":"string","annotations":{"title":"Slug"}}}}}"#)
        let calls = Box<[String]>([])
        let handle = s.get("a", options: HandleOptions(refine: [
            Refinement.answering("shape", path: "slug", message: "{slug} is not a slug") { value, _ in
                calls.mutate { $0.append("shape") }
                return value.asString()?.contains(" ") == true ? .fail(params: ["slug": value, "refine": .string("no"), "title": .string("no")]) : .pass
            },
            Refinement.answeringLater("free", path: "slug") { _, _ in
                calls.mutate { $0.append("free") }
                return false
            },
        ]))
        let bad = try await handle.validate(AnyValue.object(["slug": .string("a b")]))
        XCTAssertEqual(bad.issues.map(\.message), ["a b is not a slug"])
        XCTAssertEqual(bad.issues.first?.params["refine"], .string("shape"))
        XCTAssertEqual(bad.issues.first?.params["title"], .string("Slug"))
        XCTAssertEqual(calls.value, ["shape"])
        calls.mutate { $0 = [] }
        let taken = try await handle.validate(AnyValue.object(["slug": .string("ab")]))
        XCTAssertEqual(taken.issues.map(\.code), [.refine])
        XCTAssertEqual(calls.value, ["shape", "free"])
    }

    func testACheckOnAFieldOnlyAMutationAddsHasItsTitle() throws {
        let s = try schemas(#"{"o":{"hash":"o","type":"object","properties":{"business":{"type":"boolean"}},"mutations":[{"key":"b","conditions":[{"input":"business","operator":"equals","value":true}],"operations":[{"op":"set","path":["properties","vat"],"value":{"type":"string","annotations":{"title":"VAT number"}}}]}]}}"#)
        let handle = s.get("o", options: HandleOptions(refine: [Refinement("known", path: "vat", check: { _, _ in false })]))
        let result = handle.validate(AnyValue.object(["business": .bool(true), "vat": .string("NL1")]))
        XCTAssertEqual(result.issues.first?.params["title"], .string("VAT number"))
        XCTAssertEqual(result.issues.first?.message, "VAT number is not valid.")
    }

    func testAVersionFollowsWhatTheSchemaReadsAndHoldsNoContext() throws {
        let datafile = #"{"schemaVersion":"4","revision":"1","features":{},"variables":{},"segments":{},"schemas":{"signUp":{"hash":"s1","type":"object","properties":{"displayName":{"type":"string","maxLength":10}},"required":[],"mutations":[{"key":"paying","conditions":[{"attribute":"plan","operator":"in","value":["paid","enterprise"]}],"operations":[{"op":"set","path":["properties","displayName","maxLength"],"value":80}]}]}}}"#
        let f = createFeaturevisor(FeaturevisorOptions(datafile: try DatafileContent.fromJSON(datafile), context: ["plan": .string("free"), "email": .string("user-1@example.com")], logLevel: .fatal))
        let handle = Schemas(f).get("signUp")
        let free = handle.version
        // The locale is read by nothing, so a language switch asks nothing again.
        f.setContext(["locale": .string("nl")])
        XCTAssertEqual(handle.version, free)
        f.setContext(["plan": .string("paid")])
        let paid = handle.version
        XCTAssertNotEqual(paid, free)
        // From paid to enterprise answers the same, so a digest of answers does not change.
        f.setContext(["plan": .string("enterprise")])
        XCTAssertEqual(handle.version, paid)
        let view = handle.withInput(AnyValue.object([:]), context: ["email": .string("user-2@example.com"), "plan": .string("free")])
        XCTAssertFalse(view.version.contains("example"))
        XCTAssertFalse(view.version.contains("free"))
    }

    func testAVersionOfASchemaThatReadsASegmentFollowsOnlyWhatTheSegmentAnswers() throws {
        let datafile = #"{"schemaVersion":"4","revision":"1","features":{},"variables":{},"segments":{"payingAccounts":{"hash":"g1","conditions":[{"attribute":"plan","operator":"in","value":["paid","enterprise"]}]}},"schemas":{"signUp":{"hash":"s1","type":"object","properties":{"displayName":{"type":"string","maxLength":10}},"required":[],"mutations":[{"key":"paying","conditions":"payingAccounts","operations":[{"op":"set","path":["properties","displayName","maxLength"],"value":80}]}]}}}"#
        let f = createFeaturevisor(FeaturevisorOptions(datafile: try DatafileContent.fromJSON(datafile), context: ["plan": .string("free")], logLevel: .fatal))
        let handle = Schemas(f).get("signUp")
        let free = handle.version
        f.setContext(["plan": .string("starter"), "locale": .string("nl")])
        XCTAssertEqual(handle.version, free)
        f.setContext(["plan": .string("paid")])
        let paid = handle.version
        XCTAssertNotEqual(paid, free)
        f.setContext(["plan": .string("enterprise")])
        XCTAssertEqual(handle.version, paid)
        XCTAssertFalse(paid.contains("enterprise") || paid.contains("paid"))
    }

    func testAFieldCheckedAcrossRowsListsTheOtherRowsAndFieldTakesARowIndex() throws {
        let s = try schemas(#"{"a":{"hash":"a","type":"object","properties":{"invites":{"type":"array","items":{"type":"object","properties":{"email":{"type":"string"},"name":{"type":"string"}}}}}}}"#)
        let handle = s.get("a", options: HandleOptions(refine: [
            Refinement("unique", path: "invites[].email", reads: ["invites[].email"], check: { _, _ in true }),
        ]))
        XCTAssertEqual(handle.dependents("invites.1.email"), ["invites[].email"])
        XCTAssertEqual(handle.reads, ["invites[].email"])
        XCTAssertEqual(handle.field("invites").field(1).path, "invites.1")
        XCTAssertEqual(handle.field("invites").field(1).field("email").path, "invites.1.email")
    }

    private let contacts = #"{"contacts":{"hash":"con1","type":"object","properties":{"contact":{"type":"string"},"summary":{"type":"string"},"notifications":{"type":"object","properties":{"sms":{"type":"boolean"},"phone":{"type":"string"}},"mutations":[{"key":"smsOn","conditions":[{"input":"sms","operator":"equals","value":true}],"operations":[{"op":"appendUnique","path":["required"],"value":"phone"}]}]},"invites":{"type":"array","items":{"type":"object","properties":{"name":{"type":"string"},"email":{"type":"string"}},"mutations":[{"key":"named","conditions":[{"input":"name","operator":"exists"}],"operations":[{"op":"appendUnique","path":["required"],"value":"email"}]}]}},"emergencyContacts":{"type":"array","items":{"type":"object","properties":{"primary":{"type":"boolean"}}}}},"mutations":[{"key":"smsContact","conditions":[{"input":"notifications.sms","operator":"equals","value":true}],"operations":[{"op":"appendUnique","path":["required"],"value":"contact"}]}]}}"#

    private func contactsHandle() throws -> SchemaHandle {
        try schemas(contacts).get("contacts", options: HandleOptions(refine: [
            Refinement("uniqueEmail", path: "invites[].email", reads: ["invites[].email"], check: { _, _ in true }),
            Refinement("summaryFits", path: "summary", reads: ["invites[].email"], check: { _, _ in true }),
            Refinement("onePrimary", path: "emergencyContacts", reads: ["emergencyContacts[].primary"], check: { value, _ in
                (value.asArray() ?? []).filter { $0.asObject()?["primary"] == .bool(true) }.count == 1
            }),
            Refinement("rowFits", path: "emergencyContacts[]", reads: ["emergencyContacts[].primary"], check: { value, _ in
                value.asObject()?["primary"] != nil
            }),
            Refinement("needsContact", path: "emergencyContacts", reads: ["contact"], check: { _, _ in false }),
        ]))
    }

    func testAFieldsHandleRunsACheckThatReadsOnlyInsideTheField() throws {
        let handle = try contactsHandle()
        let rows = try value(#"[{"primary":true},{"primary":true}]"#)
        XCTAssertEqual(handle.field("emergencyContacts").validate(rows).issues.map(\.code), [.refine])
        XCTAssertTrue(handle.field("emergencyContacts").validate(try value(#"[{"primary":true}]"#)).issues.isEmpty)
        // A row's handle does not hold the other rows that a read of `[]` names, so it runs none of them.
        XCTAssertTrue(handle.field("emergencyContacts.1").validate(try value("{}")).issues.isEmpty)
    }

    func testDependentsOfAGroupOrAListAreWhatReadsAroundOrInsideIt() throws {
        let handle = try contactsHandle()
        // The check on the emergency contacts reads `contact`, so it waits while that one is required and missing.
        XCTAssertEqual(handle.dependents("notifications.sms"), ["contact", "notifications.phone", "emergencyContacts"])
        XCTAssertEqual(handle.dependents("notifications"), ["contact", "emergencyContacts"])
        XCTAssertEqual(handle.dependents("notifications.phone"), ["notifications.sms"])
        // The unique email check names every row, so it stays for a row, and goes for the list.
        XCTAssertEqual(handle.dependents("invites"), ["summary"])
        XCTAssertEqual(handle.dependents("invites.0"), ["invites[].email", "summary"])
        // A name makes its row's email required, which the checks that read every email wait for.
        XCTAssertEqual(handle.dependents("invites.1.name"), ["invites.1.email", "invites[].email", "summary"])
        XCTAssertEqual(handle.dependents("invites.1.email"), ["invites[].email", "summary"])
        XCTAssertEqual(handle.dependents("nothing.here"), [])
    }

    func testACheckOrMutationThatReadsAValueIsADependentOfWhatIsInsideIt() throws {
        let group = #"{"type":"object","properties":{"street":{"type":"string"},"city":{"type":"string"}}}"#
        let s = try schemas(#"{"form":{"hash":"a1","type":"object","properties":{"total":{"type":"string"},"gift":{"type":"string"},"lines":{"type":"array","items":{"type":"object","properties":{"qty":{"type":"number"}}}},"other":"# + group + #"},"issues":[{"key":"total","conditions":[{"input":"lines","operator":"exists"}],"path":"total","message":"No"},{"key":"gift","conditions":[{"input":"other","operator":"exists"}],"path":"gift","message":"No"}]}}"#)
        let handle = s.get("form")
        XCTAssertEqual(handle.dependents("lines.0.qty"), ["total"])
        XCTAssertEqual(handle.dependents("other.city"), ["other.street", "gift"])
        XCTAssertEqual(handle.dependents("total"), [])
        let coded = s.get("form", options: HandleOptions(refine: [Refinement("sum", path: "gift", reads: ["lines"], check: { _, _ in true })]))
        XCTAssertEqual(coded.dependents("lines.0.qty"), ["total", "gift"])
    }

    func testARequiredObjectsFieldsAreNotEachOthersDependentsUnlessTheRequirementCanChange() throws {
        func form(_ extra: String, required: String = #"["billing"]"#) -> String {
            #"{"hash":"r1","type":"object","properties":{"note":{"type":"string"},"billing":{"type":"object","properties":{"street":{"type":"string"},"city":{"type":"string"}}},"maybe":{"oneOf":[{"type":"object","properties":{"street":{"type":"string"},"city":{"type":"string"}}},{"const":null}]}},"required":"# + required + extra + "}"
        }
        let drop = #","mutations":[{"key":"drop","conditions":[{"input":"note","operator":"exists"}],"operations":[{"op":"remove","path":["required"]}]}]"#
        let s = try schemas(#"{"required":"# + form("") + #","nullable":"# + form("", required: #"["billing","maybe"]"#) + #","changed":"# + form(drop) + "}")
        XCTAssertEqual(s.get("required").dependents("billing.street"), [])
        XCTAssertEqual(s.get("required").dependents("maybe.street"), ["maybe.city"])
        XCTAssertEqual(s.get("nullable").dependents("maybe.street"), ["maybe.city"])
        XCTAssertEqual(s.get("changed").dependents("billing.street"), ["billing.city"])
    }

    func testNoCheckRunsInAVariantTheContextDoesNotOffer() throws {
        let datafile = #"{"schemaVersion":"4","revision":"1","features":{},"variables":{},"segments":{"business":{"conditions":[{"attribute":"accountType","operator":"equals","value":"business"}]}},"schemas":{"a":{"hash":"a","type":"object","properties":{"name":{"type":"string"}},"required":[],"mutations":[{"key":"b","conditions":["business"],"operations":[{"op":"set","path":["properties","vat"],"value":{"type":"string"}}]}]}}}"#
        let calls = Box<[String]>([])
        for plan in ["personal", "business"] {
            let f = createFeaturevisor(FeaturevisorOptions(datafile: try DatafileContent.fromJSON(datafile), context: ["accountType": .string(plan)], logLevel: .fatal))
            let handle = Schemas(f).get("a", options: HandleOptions(refine: [Refinement("vat", path: "vat", check: { _, _ in calls.mutate { $0.append("vat \(plan)") }; return true })]))
            _ = handle.validate(AnyValue.object(["name": .string("x"), "vat": .string("NL1")]))
        }
        XCTAssertEqual(calls.value, ["vat business"])
    }

    func testSubscribeFollowsTheVersionAContextChangeIncluded() throws {
        let datafile = #"{"schemaVersion":"4","revision":"1","features":{},"variables":{},"segments":{},"schemas":{"o":{"hash":"o","type":"object","properties":{"qty":{"type":"integer","maximum":10}},"required":[],"mutations":[{"key":"free","conditions":[{"attribute":"plan","operator":"equals","value":"free"}],"operations":[{"op":"set","path":["properties","qty","maximum"],"value":2}]}]}}}"#
        let f = createFeaturevisor(FeaturevisorOptions(datafile: try DatafileContent.fromJSON(datafile), context: ["plan": .string("pro")], logLevel: .fatal))
        let handle = Schemas(f).get("o")
        let calls = Box(0)
        let stop = handle.subscribe { calls.mutate { $0 += 1 } }
        f.setContext(["locale": .string("nl")])
        XCTAssertEqual(calls.value, 0)
        f.setContext(["plan": .string("free")])
        XCTAssertEqual(calls.value, 1)
        stop()
    }

    func testCheckParamsThatAreNotJSONFailTheCheckClosed() throws {
        let s = try schemas(#"{"a":{"hash":"a","type":"string"}}"#)
        let handle = s.get("a", options: HandleOptions(refine: [Refinement.answering("odd") { _, _ in .fail(params: ["n": .double(.nan)]) }]))
        XCTAssertEqual(handle.validate(AnyValue.string("x")).issues.map(\.code), [.refineError])
    }

    private let noted = #"{"type":"object","properties":{"text":{"type":"string"},"note":{"type":"string"}},"required":[],"mutations":[{"key":"noted","conditions":[{"input":"text","operator":"exists"}],"operations":[{"op":"set","path":["properties","note","minLength"],"value":2}]}]}"#

    func testAKeyOfAnOpenObjectHasThatKeysDependentsAndAListedKeyItsOwn() throws {
        let s = try schemas(#"{"page":{"hash":"p1","type":"object","properties":{"titles":{"type":"object","properties":{"en":{"type":"string"}},"additionalProperties":"#
            + noted + #"},"rows":{"type":"array","items":{"type":"object","additionalProperties":"# + noted + #"}}},"required":["titles"]}}"#)
        let handle = s.get("page")
        XCTAssertEqual(handle.dependents("titles.*.text"), ["titles.*.note"])
        XCTAssertEqual(handle.dependents("titles.nl.text"), ["titles.nl.note"])
        XCTAssertEqual(handle.dependents(#"titles["nl.be"].text"#), [#"titles["nl.be"].note"#])
        XCTAssertEqual(handle.dependents("rows.1.nl.text"), ["rows.1.nl.note"])
        XCTAssertEqual(handle.field("titles").dependents("nl.text"), ["nl.note"])
        // `en` is a field of its own, which none of the others' rules are about.
        XCTAssertEqual(handle.dependents("titles.en.text"), [])
    }

    func testAFieldOfAnOptionalOpenObjectDecidesWhetherAKeyItRequiresIsAskedFor() throws {
        let handle = try schemas(#"{"page":{"hash":"p2","type":"object","properties":{"titles":{"type":"object","properties":{"en":{"type":"string"}},"additionalProperties":{"type":"string"},"required":["nl"]}}}}"#).get("page")
        XCTAssertTrue(handle.validate(try value("{}")).isValid)
        XCTAssertEqual(handle.validate(try value(#"{"titles":{"en":"Home"}}"#)).issues.count, 1)
        XCTAssertEqual(handle.dependents("titles.en"), ["titles.nl"])
        XCTAssertEqual(handle.dependents("titles.de"), ["titles.en", "titles.nl"])
    }

    func testProgressCountsInsideTheValuesOfAnOpenObjectAfterTheFieldsItLists() throws {
        let label = #"{"type":"object","properties":{"text":{"type":"string"}},"required":["text"]}"#
        let s = try schemas(#"{"titles":{"hash":"t1","type":"object","properties":{"en":"# + label + #"},"additionalProperties":"# + label + #","required":["en","fr"]}}"#)
        let progress = s.get("titles").withInput(try value(#"{"nl":{"text":"Thuis"},"de":{},"en":{},"nl.be":{}}"#)).progress
        XCTAssertEqual(progress.required, ["fr", "en.text", "de.text", "nl.text", #"["nl.be"].text"#])
        XCTAssertEqual(progress.missing, ["fr", "en.text", "de.text", #"["nl.be"].text"#])
    }

    func testProgressCountsInASchemaThatHoldsItselfAtEveryDepthOfTheValue() throws {
        let s = try schemas(#"{"comment":{"hash":"c1","type":"object","properties":{"text":{"type":"string"},"replies":{"type":"array","items":{"schema":"comment"}}},"required":["text"]},"chain":{"hash":"c2","type":"object","properties":{"name":{"type":"string"},"next":{"schema":"chain"}},"required":["name","next"]}}"#)
        let thread = try value(#"{"text":"Hello","replies":[{"replies":[{"text":"Hi","replies":[{}]}]}]}"#)
        XCTAssertEqual(s.get("comment").withInput(thread).progress.missing, ["replies.0.text", "replies.0.replies.0.replies.0.text"])
        // One that always requires itself has no end, so what nothing was entered for is not followed.
        XCTAssertEqual(s.get("chain").withInput(try value(#"{"next":{"name":"b"}}"#)).progress.missing, ["name"])
    }

    func testProgressOfAThreadTooDeepForASmallStackStopsWhereValidationDoes() throws {
        let s = try schemas(#"{"comment":{"hash":"c1","type":"object","properties":{"text":{"type":"string"},"replies":{"type":"array","items":{"schema":"comment"}}},"required":["text"]}}"#)
        var thread = AnyValue.object([:])
        for _ in 0..<200 { thread = .object(["replies": .array([thread])]) }
        // Held for good, since letting a value this deep go takes more stack than the small thread has.
        let held = Box(thread)
        let counted = Box(0)
        let done = DispatchSemaphore(value: 0)
        let small = Thread {
            counted.mutate { $0 = s.get("comment").withInput(held.value).progress.missing.count }
            done.signal()
        }
        small.stackSize = 512 << 10
        small.start()
        done.wait()
        // One `text` for each object within 128 steps into the value, a list and its item being one each.
        XCTAssertEqual(counted.value, 65)
    }

    /// Rules, entries and checks name a list's item and an open object's value alike.
    func testRulesEntriesAndChecksNameAListsItemAndAnOpenObjectsValueAlike() throws {
        func whole(_ name: String) -> String {
            #"{"type":"object","properties":{"by":{"type":"string"}},"issues":[{"key":"entry","conditions":[{"input":"by","operator":"equals","value":"entry"}],"message":""# + name + #", entry"}]}"#
        }
        let s = try schemas(#"{"form":{"hash":"f","type":"object","properties":{"rows":{"type":"array","annotations":{"title":"Rows"},"items":"#
            + whole("{title}") + #"},"labels":{"type":"object","additionalProperties":"# + whole("{key}") + "}}}}")
        let checks = [("row", "rows[]", "{title}, check"), ("label", "labels.*", "{key}, check")].map { key, path, message in
            Refinement(key, path: path, message: message) { _, _ in false }
        }
        let handle = s.get("form", options: HandleOptions(
            messages: ["rows[]": [.type: "{title}, rule"], "labels.*": [.type: "{key}, rule"]], refine: checks
        ))
        let given = try value(#"{"rows":[1,{"by":"entry"},{}],"labels":{"nl":1,"a.b":{"by":"entry"},"de":{}}}"#)
        XCTAssertEqual(handle.validate(given).issues.map(\.message).sorted(), [
            "Rows, check", "Rows, entry", "Rows, rule", "a.b, entry", "de, check", "nl, rule",
        ])
        let view = handle.withInput(given)
        let alone = ["rows.0": "Rows, rule", "rows.1": "Rows, entry", "rows.2": "Rows, check", "labels.nl": "nl, rule", "labels.de": "de, check"]
        let values: [String: String] = ["rows.0": "1", "rows.1": #"{"by":"entry"}"#, "rows.2": "{}", "labels.nl": "1", "labels.de": "{}"]
        for (path, message) in alone {
            XCTAssertEqual(view.field(path).validate(try value(values[path] ?? "")).issues.map(\.message), [message], path)
        }
    }

    func testAGroupNobodyFilledInAsksForNoOtherAndOneThatIsAskedForDoes() throws {
        func group(_ field: String) -> String {
            #"{"type":"object","properties":{"\#(field)":{"type":"string"}},"required":["\#(field)"]}"#
        }
        let form = try schemas(#"{"f":{"hash":"f","type":"object","properties":{"code":{"type":"string","blank":"absent"},"billing":\#(group("name")),"shipping":\#(group("street")),"contact":\#(group("phone"))},"dependentRequired":{"code":["shipping"],"billing":["shipping"],"shipping":["contact"]}}}"#).get("f")

        for given in [#"{"billing":{},"shipping":{},"contact":{}}"#, #"{"billing":{},"shipping":{},"contact":{},"code":" "}"#] {
            XCTAssertEqual(try form.validate(value(given)).value, try value("{}"), given)
        }
        let filled = try value(#"{"billing":{"name":"Ada"},"shipping":{},"contact":{}}"#)
        XCTAssertEqual(form.validate(filled).issues.map(\.field).sorted(), ["contact.phone", "shipping.street"])
    }

    func testAKeyAddedToAnOpenObjectIsStillThereWhenTheFormOpensAgain() throws {
        let page = #"{"type":"object","properties":{"title":{"type":"string","blank":"absent"}}}"#
        let form = try schemas(#"{"f":{"hash":"f","type":"object","properties":{"cover":\#(page),"pages":{"type":"object","additionalProperties":\#(page)}}}}"#).get("f")
        let pages = #"{"en":{"title":"Hello"},"nl":{"title":""}}"#

        XCTAssertEqual(form.startingValues(try value(#"{"cover":{"title":""},"pages":\#(pages)}"#)), try value(#"{"pages":\#(pages)}"#))
        XCTAssertEqual(form.startingValues(try value(#"{"pages":{"nl":{}}}"#)), try value(#"{"pages":{"nl":{}}}"#))
    }

    func testAFieldAloneInAnOptionalObjectThatIsEmptyOrAbsentIsNotRequired() throws {
        let s = try schemas(#"{"a":{"hash":"a","type":"object","properties":{"at":{"type":"object","properties":{"city":{"type":"string"}},"required":["city"]}}}}"#)
        for input in ["{}", #"{"at":{}}"#] {
            let field = s.get("a").withInput(try value(input)).field("at.city")
            XCTAssertTrue(field.validate(nil as AnyValue?).isValid, input)
        }
    }

    func testARequiredKeyOfAnOpenObjectHoldingAnEmptyObjectIsNotMissing() throws {
        let s = try schemas(#"{"c":{"hash":"c","type":"object","properties":{"o":{"type":"object","additionalProperties":{"type":"object"},"required":["nl"]}}}}"#)
        XCTAssertEqual(s.get("c").withInput(try value(#"{"o":{"nl":{}}}"#)).progress.missing, [])
    }

    func testAFieldsHandleFollowsTheContextEachValidationIsGiven() throws {
        let field = try schemas(#"{"f":{"hash":"c","type":"object","properties":{"a":{"type":"string"}},"mutations":[{"key":"short","conditions":[{"attribute":"plan","operator":"equals","value":"free"}],"operations":[{"op":"set","path":["properties","a","maxLength"],"value":2}]}]}}"#).get("f").field("a")
        for (plan, valid) in [("paid", true), ("free", false), ("paid", true)] {
            XCTAssertEqual(field.validate(AnyValue.string("abc"), context: ["plan": .string(plan)]).isValid, valid, plan)
        }
    }
}
