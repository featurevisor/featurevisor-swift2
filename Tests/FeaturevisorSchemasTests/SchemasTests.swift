import Featurevisor
import FeaturevisorSchemas
import Foundation
import XCTest

final class SchemasTests: XCTestCase {
    private static let schemas = #"""
    {
      "signUp": {"hash": "s1", "type": "object",
        "properties": {
          "username": {"type": "string", "minLength": 3, "annotations": {"title": "Username"}},
          "password": {"type": "string", "minLength": 8},
          "confirm": {"type": "string"},
          "city": {"type": "string"},
          "country": {"type": "string", "enum": ["nl", "de"]},
          "code": {"type": "string", "pattern": "^[A-Z]{2}$"},
          "tags": {"type": "array", "items": {"type": "string"}}
        },
        "required": ["username", "password"]},
      "spaced": {"hash": "p1", "type": "string", "pattern": "^a\\sb$"},
      "braces": {"hash": "b1", "type": "string", "pattern": "^a{$"},
      "dots": {"hash": "d1", "type": "string", "pattern": "^a.b$"},
      "broken": {"hash": "x1", "type": "string", "pattern": "("}
    }
    """#

    private static func datafile(_ revision: String, _ schemas: String) -> String {
        #"{"schemaVersion":"4","revision":""# + revision + #"","segments":{},"features":{},"variables":{},"schemas":"# + schemas + "}"
    }

    private let diagnostics = Box<[String]>([])

    private func instance(_ schemas: String = SchemasTests.schemas) throws -> Featurevisor {
        let diagnostics = self.diagnostics
        return createFeaturevisor(FeaturevisorOptions(
            datafile: try DatafileContent.fromJSON(Self.datafile("1", schemas)),
            logLevel: .warn,
            onDiagnostic: { diagnostic in diagnostics.mutate { $0.append(diagnostic.code) } }
        ))
    }

    private let valid: AnyValue = .object(["username": .string("ada"), "password": .string("long enough"), "confirm": .string("long enough")])

    private struct Request: Codable {
        var username: String
        var password: String
        var city: String?
    }

    func testContextAModuleAddsReachesMutationsIssueEntriesAndViewsAsItReachesFlags() throws {
        let schemas = #"{"signUp":{"hash":"s1","type":"object","properties":{"taxId":{"type":"string"},"name":{"type":"string"}},"required":[],"mutations":[{"key":"dutch","conditions":[{"attribute":"country","operator":"equals","value":"nl"}],"operations":[{"op":"appendUnique","path":["required"],"value":"taxId"}]}],"issues":[{"key":"noAda","conditions":["dutch",{"input":"name","operator":"equals","value":"Ada"}],"path":"name","message":"Pick another name"}]}}"#
        let datafile = #"{"schemaVersion":"4","revision":"1","features":{},"variables":{},"segments":{"dutch":{"conditions":[{"attribute":"country","operator":"equals","value":"nl"}]}},"schemas":"# + schemas + "}"
        let seen = Box<[String]>([])
        let geo = FeaturevisorModule(name: "geo", beforeEvaluation: { options in
            seen.mutate { $0.append("\(options.type.rawValue) \(options.entry?.type ?? "") \(options.entry?.key ?? "")") }
            var updated = options
            updated.dependencies.context["country"] = .string("nl")
            return updated
        })
        let f = createFeaturevisor(FeaturevisorOptions(
            datafile: try DatafileContent.fromJSON(datafile),
            logLevel: .fatal,
            modules: [geo]
        ))
        let s = Schemas(f)
        let codes = { (result: SchemaResult) in result.issues.map { "\($0.code.rawValue) \($0.path.map(\.description).joined(separator: "."))" } }

        // The entry about the name reads no field, so a missing VAT number does not hold it back.
        XCTAssertEqual(codes(s.validate("signUp", .object(["name": .string("Ada")]))), ["required taxId", "refine name"])
        XCTAssertEqual(codes(s.validate("signUp", .object(["name": .string("Ada"), "taxId": .string("x")]))), ["refine name"])
        XCTAssertTrue(s.get("signUp").withInput(.object([:])).field("taxId").constraints.required)
        // One evaluation per validation and per view, each the schema's own.
        XCTAssertFalse(seen.value.isEmpty)
        XCTAssertEqual(Set(seen.value), ["entry schema signUp"])
    }

    func testValidatesAnyValueAndEncodableValues() throws {
        let schemas = Schemas(try instance())
        XCTAssertTrue(schemas.validate("signUp", valid).isValid)
        let result = schemas.validate("signUp", Request(username: "ad", password: "short"))
        XCTAssertEqual(result.issues.map(\.code), [.minLength, .minLength])
        XCTAssertEqual(Set(result.issues.map(\.field)), ["username", "password"])
        // A nil optional is left out, so it counts as absent.
        XCTAssertTrue(schemas.isValid("signUp", Request(username: "ada", password: "long enough", city: nil)))
        XCTAssertEqual(schemas.validate("signUp", .object(["username": .int(5), "password": .string("long enough")])).issues.first?.params["received"], .string("number"))
    }

    func testParseThrowsWithTheIssuesAndFlattensThem() throws {
        let schemas = Schemas(try instance())
        let request = Request(username: "ada", password: "long enough")
        XCTAssertEqual(try schemas.parse("signUp", request).asObject()?["username"], .string("ada"))
        XCTAssertThrowsError(try schemas.parse("signUp", Request(username: "ada", password: "x"))) { error in
            let failure = error as? SchemaError
            XCTAssertEqual(failure?.schema, "signUp")
            XCTAssertEqual(failure?.description, #"signUp: 1 issue. Value at "password" must be at least 8 characters long (got 1)."#)
            XCTAssertEqual(failure?.flattened.fieldErrors["password"], [#"Value at "password" must be at least 8 characters long (got 1)."#])
        }
    }

    func testWordsIssuesFromTheFormTheApplicationAndTheTranslator() throws {
        let schemas = Schemas(try instance(), options: SchemasOptions(messages: [
            .required: "{title} is needed",
            .minLength: .custom { params, _ in "At least \(params["minLength"].map { "\($0.asInt() ?? 0)" } ?? "")" },
        ]))
        let password: AnyValue = .object(["password": .string("x")])
        XCTAssertEqual(schemas.validate("signUp", password).issues.map(\.message).sorted(), ["At least 8", "Username is needed"])

        let form = HandleOptions(messages: ["password": [.minLength: "Use {minLength} characters or more"]])
        XCTAssertEqual(schemas.get("signUp", options: form).validate(password).issues.map(\.message).sorted(),
                       ["Use 8 characters or more", "Username is needed"])

        let translated = Schemas(try instance(), options: SchemasOptions(translate: { issue, _ in issue.code == .required ? "Vereist" : nil }))
        XCTAssertEqual(translated.validate("signUp", .object(["password": .string("long enough")])).issues.first?.message, "Vereist")
    }

    func testRefinementsRunAfterTheRulesWhereTheyFoundNothing() async throws {
        let match = Refinement("passwordsMatch", path: "confirm", reads: ["password"], message: "Passwords must match") { value, info in
            value == info.read("password")
        }
        let taken = Refinement("usernameFree", path: "username", asyncCheck: { value, _ in
            try await Task.sleep(nanoseconds: 1_000_000)
            return value != .string("taken")
        })
        struct Down: Error {}
        let broken = Refinement("broken", path: "city") { _, _ in throw Down() }
        let signUp = Schemas(try instance()).get("signUp", options: HandleOptions(refine: [match, taken, broken]))

        let passing = try await signUp.validate(valid)
        XCTAssertTrue(passing.isValid)
        let wrong: AnyValue = .object(["username": .string("taken"), "password": .string("long enough"), "confirm": .string("other"), "city": .string("Utrecht")])
        let result = try await signUp.validate(wrong)
        XCTAssertEqual(result.issues.map(\.code), [.refine, .refine, .refineError])
        XCTAssertEqual(result.issues[0].message, "Passwords must match")
        XCTAssertEqual(result.issues[1].params, ["refine": .string("usernameFree"), "title": .string("Username")])
        XCTAssertEqual(result.issues[2].message, #"Value at "city" could not be checked."#)

        // A rule's issue at the field, or in a field a check reads, holds the check back.
        let held = try await signUp.validate(.object(["username": .string("ab"), "password": .string("short"), "confirm": .string("other")]))
        XCTAssertEqual(held.issues.map(\.code), [.minLength, .minLength])
    }

    func testValidatingWithoutWaitingCannotPassACheckThatAnswersLater() throws {
        let taken = Refinement("usernameFree", path: "username", asyncCheck: { _, _ in true })
        let signUp = Schemas(try instance()).get("signUp", options: HandleOptions(refine: [taken]))
        // Outside an async context, `validate` answers at once.
        XCTAssertEqual(signUp.validate(valid).issues.map(\.code), [.refineError])
    }

    func testOptionSourcesLookUpValuesAndSuggestChoices() async throws {
        let cities = ["utrecht": "Utrecht", "rotterdam": "Rotterdam", "amsterdam": "Amsterdam"]
        let source = OptionSource("cities", path: "city", search: { query, _ in
            cities.filter { $0.value.lowercased().hasPrefix(query.lowercased()) }
                .map { .object(["value": .string($0.key), "title": .string($0.value)]) }
        }, lookup: { value, _ in
            value.asString().flatMap { cities[$0] }.map { .object(["title": .string($0)]) }
        })
        let signUp = Schemas(try instance()).get("signUp", options: HandleOptions(optionSources: [source]))
        let city = signUp.field("city")

        XCTAssertTrue(city.canSearch)
        XCTAssertFalse(signUp.field("username").canSearch)
        let suggestions = try await city.search("ut")
        XCTAssertEqual(suggestions.map(\.value), [.string("utrecht")])
        XCTAssertEqual(suggestions.first?.title, "Utrecht")
        let rotterdam = try await city.lookup(.string("rotterdam"))
        XCTAssertEqual(rotterdam?.title, "Rotterdam")
        let missing = try await city.lookup(.string("amstelveen"))
        XCTAssertNil(missing)
        // The schema's own choices come first.
        let dutch = try await signUp.field("country").lookup(.string("nl"))
        XCTAssertEqual(dutch?.value, .string("nl"))

        let value: AnyValue = .object(["username": .string("ada"), "password": .string("long enough"), "city": .string("amstelveen")])
        let result = try await signUp.validate(value)
        XCTAssertEqual(result.issues.map(\.code), [.enum])
        XCTAssertEqual(result.issues.first?.params, ["optionSource": .string("cities")])
        XCTAssertEqual(result.issues.first?.message, #"Value at "city" is not one of its choices."#)

        let asyncSource = OptionSource("cities", path: "city", asyncLookup: { _, _ in .bool(false) })
        let async = Schemas(try instance()).get("signUp", options: HandleOptions(optionSources: [asyncSource]))
        let awaited = try await async.validate(value)
        XCTAssertEqual(awaited.issues.map(\.code), [.enum])
    }

    func testPatternsMeanWhatTheyMeanInJavaScript() throws {
        let schemas = Schemas(try instance())
        func code(_ text: String) -> AnyValue {
            .object(["username": .string("ada"), "password": .string("long enough"), "code": .string(text)])
        }
        // A dollar sign is the end of the value, never a final line break.
        XCTAssertTrue(schemas.isValid("signUp", code("DE")))
        XCTAssertFalse(schemas.isValid("signUp", code("DE\n")))
        // A whitespace class takes JavaScript's whitespace, the BOM included.
        XCTAssertTrue(schemas.isValid("spaced", .string("a\u{A0}b")))
        XCTAssertTrue(schemas.isValid("spaced", .string("a\u{FEFF}b")))
        // A brace that starts no quantifier does not compile with the u flag, so it fails every value, as in JavaScript.
        XCTAssertFalse(schemas.isValid("braces", .string("a{")))
        // The u flag reads code points, so a dot takes an emoji whole.
        XCTAssertTrue(schemas.isValid("dots", .string("a\u{1F600}b")))
        // A dot takes U+000B and U+0085, as JavaScript's does, and no line break.
        XCTAssertTrue(schemas.isValid("dots", .string("a\u{0B}b")))
        XCTAssertTrue(schemas.isValid("dots", .string("a\u{85}b")))
        XCTAssertFalse(schemas.isValid("dots", .string("a\nb")))
        // A pattern ICU cannot compile fails every value, and says so once.
        XCTAssertEqual(schemas.validate("broken", .string("x")).issues.map(\.code), [.pattern])
        _ = schemas.validate("broken", .string("y"))
        XCTAssertEqual(diagnostics.value.filter { $0 == "schema_pattern_unsupported" }.count, 2)
    }

    func testAMissingSchemaOrFieldIsAnIssueReportedOnce() throws {
        let schemas = Schemas(try instance())
        let missing = schemas.validate("nothing", .object([:]))
        XCTAssertEqual(missing.issues.map(\.code), [.schemaNotFound])
        XCTAssertEqual(missing.issues.first?.message, #"Schema "nothing" was not found."#)
        _ = schemas.validate("nothing", .object([:]))
        XCTAssertEqual(diagnostics.value.filter { $0 == "schema_not_found" }.count, 1)
        XCTAssertEqual(schemas.get("signUp").field("address.city").validate(.string("x")).issues.first?.params,
                       ["schema": .string("signUp"), "field": .string("address.city")])
        XCTAssertEqual(schemas.keys, ["braces", "broken", "dots", "signUp", "spaced"])
        XCTAssertTrue(schemas.has("signUp"))
        XCTAssertFalse(schemas.has("nothing"))
    }

    func testAFieldKeyThatStartsWithADigitButIsNoIndexGivesTheHandleAtGives() throws {
        let schemas = Schemas(try instance(#"{"account": {"hash": "a1", "type": "object", "properties": {"2fa": {"type": "boolean"}, "2": {"type": "string"}, "name": {"type": "string"}}}}"#))
        let account = schemas.get("account")
        XCTAssertEqual(account.fields.map(\.name), ["2", "2fa", "name"])
        XCTAssertTrue(account.fields[1] === account.field("2fa"))
        XCTAssertTrue(account.fields[2] === account.field("name"))
        // A key that a path would read as an index keeps its own handle.
        XCTAssertFalse(account.fields[0] === account.field("2"))
        XCTAssertEqual(account.fields[0].path, #"["2"]"#)
    }

    func testHandlesReadTheCurrentDatafileAndTellWhenTheirSchemaChanges() throws {
        let f = try instance()
        let schemas = Schemas(f)
        let signUp = schemas.get("signUp")
        XCTAssertTrue(signUp === schemas.get("signUp"))
        XCTAssertTrue(signUp.field("username") === signUp.field("username"))
        let changes = Box(0)
        let stop = signUp.subscribe { changes.mutate { $0 += 1 } }
        XCTAssertEqual(signUp.field("username").constraints.minLength, 3)

        // A datafile that leaves the schema alone changes nothing.
        f.setDatafile(json: Self.datafile("2", "{}"))
        XCTAssertEqual(changes.value, 0)
        f.setDatafile(json: Self.datafile("3", #"{"signUp":{"hash":"s2","type":"object","properties":{"username":{"type":"string","minLength":5}}}}"#))
        XCTAssertEqual(changes.value, 1)
        XCTAssertEqual(signUp.field("username").constraints.minLength, 5)
        XCTAssertEqual(signUp.validate(.object(["username": .string("ada")])).issues.map(\.code), [.minLength])
        stop()
        f.setDatafile(json: Self.datafile("4", #"{"signUp":{"hash":"s3","type":"object"}}"#))
        XCTAssertEqual(changes.value, 1)
    }

    func testASchemaThatReferencesItselfFollowsTheValueAndFailsALoopClosed() throws {
        let schemas = Schemas(try instance(#"""
            {"list": {"hash": "l1", "type": "array", "items": {"oneOf": [{"schema": "list"}, {"type": "string"}]}},
             "tree": {"hash": "t1", "oneOf": [{"schema": "tree"}, {"type": "string"}]}}
            """#))
        XCTAssertTrue(schemas.isValid("list", .array([.string("a"), .array([.string("b"), .array([.string("c")])])])))
        XCTAssertEqual(schemas.validate("list", .array([.int(1)])).issues.map(\.code), [.oneOf])
        // A branch that is the schema itself, at the same value, fails closed at once, so both branches take a text.
        XCTAssertEqual(schemas.validate("tree", .string("a")).issues.map(\.code), [.oneOf])
        XCTAssertEqual(schemas.validate("tree", .int(1)).issues.map(\.code), [.oneOf])
        XCTAssertEqual(diagnostics.value.filter { $0 == "schema_reference_depth" }.count, 1)
    }

    func testInstancesShareAFeaturevisorInstanceAndCloseCleanly() throws {
        let f = try instance()
        let first = Schemas(f)
        let second = Schemas(f)
        XCTAssertTrue(first.isValid("signUp", valid))
        XCTAssertTrue(second.isValid("signUp", valid))
        first.close()
        XCTAssertTrue(second.isValid("signUp", valid))
        let third = Schemas(f)
        XCTAssertTrue(third.isValid("signUp", valid))
        third.close()
        XCTAssertFalse(diagnostics.value.contains("duplicate_module"))
    }

    func testValidatesFromManyTasksAtOnce() async throws {
        let signUp = Schemas(try instance()).get("signUp")
        let valid = self.valid
        let results = await withTaskGroup(of: Bool.self) { group -> [Bool] in
            for index in 0..<400 {
                group.addTask {
                    index % 2 == 0
                        ? signUp.isValid(valid)
                        : !signUp.isValid(.object(["username": .string("a"), "password": .string("b")]))
                }
            }
            var results: [Bool] = []
            for await result in group { results.append(result) }
            return results
        }
        XCTAssertEqual(results.count, 400)
        XCTAssertTrue(results.allSatisfy { $0 })
    }

    // MARK: Release review

    private func make(_ schemas: String, context: Context = [:], revision: String = "1") throws -> (Featurevisor, Box<[FeaturevisorDiagnostic]>) {
        let seen = Box<[FeaturevisorDiagnostic]>([])
        let f = createFeaturevisor(FeaturevisorOptions(
            datafile: try DatafileContent.fromJSON(Self.datafile(revision, schemas)),
            context: context,
            logLevel: .debug,
            onDiagnostic: { d in seen.mutate { $0.append(d) } }
        ))
        return (f, seen)
    }

    func testStringsCompareByScalars() throws {
        let (f, _) = try make(#"{"s":{"hash":"1","const":"\u00e9"},"e":{"hash":"2","enum":["\u00e9"]},"u":{"hash":"3","type":"array","uniqueItems":true,"items":{"type":"string"}}}"#)
        let s = Schemas(f)
        XCTAssertTrue(s.isValid("s", .string("\u{E9}")))
        XCTAssertFalse(s.isValid("s", .string("e\u{301}")))
        XCTAssertFalse(s.isValid("e", .string("e\u{301}")))
        XCTAssertTrue(s.isValid("u", .array([.string("\u{E9}"), .string("e\u{301}")])))
    }

    func testHugeLengthsDoNotAbort() throws {
        let (f, _) = try make(#"{"o":{"hash":"1","type":"object","properties":{"a":{"type":"string","minLength":1e30,"maxLength":-1e30}}}}"#)
        let constraints = Schemas(f).get("o").field("a").constraints
        XCTAssertEqual(constraints.minLength, Int.max)
        XCTAssertEqual(constraints.maxLength, Int.min)
        XCTAssertFalse(Schemas(f).isValid("o", .object(["a": .string("x")])))
    }

    func testSubscribeWorksAfterSchemasIsGone() throws {
        let (f, _) = try make(#"{"a":{"hash":"1","type":"string"}}"#)
        var schemas: Schemas? = Schemas(f)
        let handle = schemas!.get("a")
        schemas = nil
        let changes = Box(0)
        let stop = handle.subscribe { changes.mutate { $0 += 1 } }
        f.setDatafile(json: Self.datafile("2", #"{"a":{"hash":"2","type":"number"}}"#))
        XCTAssertEqual(changes.value, 1)
        XCTAssertTrue(handle.isValid(.int(1)))
        stop()
    }

    func testViewFollowsContext() throws {
        let schema = #"{"o":{"hash":"1","type":"object","properties":{"tax":{"type":"string"}},"required":[],"mutations":[{"key":"nl","conditions":[{"attribute":"country","operator":"equals","value":"nl"}],"operations":[{"op":"appendUnique","path":["required"],"value":"tax"}]}]}}"#
        let (f, _) = try make(schema)
        let view = Schemas(f).get("o").withInput(.object([:])).field("tax")
        XCTAssertFalse(view.constraints.required)
        f.setContext(["country": .string("nl")])
        XCTAssertTrue(view.constraints.required)
        f.setContext(["country": .string("de")])
        XCTAssertFalse(view.constraints.required)
    }

    func testHugeIndexInAViewAllocatesNothing() throws {
        let (f, _) = try make(#"{"o":{"hash":"1","type":"object","properties":{"items":{"type":"array","items":{"type":"string"}}}}}"#)
        let handle = Schemas(f).get("o").field("items.999999999").withInput(.object([:]))
        XCTAssertEqual(handle.renderAs, .text)
        // Ten digits or more are a key, as in every SDK, and a list has no keys.
        XCTAssertEqual(Schemas(f).get("o").field("items.1000000000").validate(.string("x")).issues.map(\.code), [.schemaNotFound])
    }

    func testCheckErrorsReportOncePerRevision() throws {
        struct Boom: Error {}
        let (f, seen) = try make(#"{"a":{"hash":"1","type":"string"}}"#)
        let s = Schemas(f)
        let handle = s.get("a", options: HandleOptions(refine: [Refinement("boom", path: "", check: { _, _ in throw Boom() })]))
        for _ in 0..<2 {
            let result = handle.validate(.string("x"))
            XCTAssertEqual(result.issues.map(\.code), [.refineError])
        }
        func errors() -> [FeaturevisorDiagnostic] { seen.value.filter { $0.code == "schema_check_error" } }
        XCTAssertEqual(errors().count, 1)
        XCTAssertEqual(errors()[0].message, #"Check "boom" of schema "a" threw or rejected, so the value it checks fails closed."#)
        XCTAssertEqual(errors()[0].details, ["schemaKey": .string("a"), "check": .string("boom"), "path": .string("")])
        XCTAssertNotNil(errors()[0].originalError)
        f.setDatafile(json: Self.datafile("2", #"{"a":{"hash":"1","type":"string"}}"#))
        _ = handle.validate(.string("x"))
        XCTAssertEqual(errors().count, 2)
    }

    func testMissingFieldIsNotAMissingSchema() throws {
        let (f, seen) = try make(#"{"o":{"hash":"1","type":"object","properties":{}}}"#)
        let s = Schemas(f)
        let result = s.get("o").field("nope").validate(.string("x"))
        XCTAssertEqual(result.issues.map(\.code), [.schemaNotFound])
        XCTAssertEqual(result.issues[0].params["field"], .string("nope"))
        XCTAssertTrue(seen.value.filter { $0.code == "schema_not_found" }.isEmpty)
        XCTAssertEqual(s.get("gone").validate(.null).issues.map(\.code), [.schemaNotFound])
        XCTAssertEqual(seen.value.filter { $0.code == "schema_not_found" }.count, 1)
    }

    func testTranslatorSeesMutationAndUnknownTypeFails() throws {
        let schema = #"{"o":{"hash":"1","type":"object","properties":{"a":{"type":"string"}},"required":[],"mutations":[{"key":"m","conditions":[{"attribute":"x","operator":"exists"}],"operations":[{"op":"appendUnique","path":["required"],"value":"a"}]}]},"t":{"hash":"2","type":"null"}}"#
        let (f, _) = try make(schema, context: ["x": .string("1")])
        let seenMutation = Box<[String?]>([])
        let s = Schemas(f, options: SchemasOptions(translate: { issue, _ in seenMutation.mutate { $0.append(issue.mutation) }; return nil }))
        XCTAssertEqual(s.validate("o", .object([:])).issues.count, 1)
        XCTAssertEqual(seenMutation.value, ["m"])
        XCTAssertEqual(s.validate("t", .null).issues.map(\.code), [.type])
    }

    func testRepeatedAndSelfReferencesWalkOncePerUse() throws {
        let schema = #"{"address":{"hash":"1","type":"object","properties":{"zip":{"type":"string","minLength":5},"next":{"schema":"address"}},"required":["zip"]},"checkout":{"hash":"2","type":"object","properties":{"billing":{"schema":"address"},"shipping":{"schema":"address"}}},"tree":{"hash":"3","type":"array","items":{"schema":"tree"}}}"#
        let (f, _) = try make(schema)
        let checkout = Schemas(f).get("checkout")
        let constraints = checkout.fieldConstraints
        XCTAssertEqual(constraints["billing.zip"]?.minLength, 5)
        XCTAssertEqual(constraints["shipping.zip"]?.minLength, 5)
        XCTAssertNil(constraints["shipping.next.zip"])
        XCTAssertEqual(Schemas(f).get("tree").renderAs, .list)
        XCTAssertEqual(RenderAs(rawValue: "future").rawValue, "future")
    }

    func testPatternCacheStaysBounded() throws {
        let (f, _) = try make(#"{"p":{"hash":"1","type":"string","pattern":"^a$"}}"#)
        for index in 0..<4200 {
            let schema = #"{"p":{"hash":"\#(index)","type":"string","pattern":"^a\#(index)$"}}"#
            f.setDatafile(json: Self.datafile("r\(index)", schema))
            XCTAssertTrue(Schemas(f).isValid("p", .string("a\(index)")))
        }
        XCTAssertFalse(Schemas(f).isValid("p", .string("b")))
    }
}

final class Box<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: T
    init(_ value: T) { stored = value }
    var value: T {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
    func mutate(_ body: (inout T) -> Void) {
        lock.lock()
        body(&stored)
        lock.unlock()
    }
}
