import Featurevisor
import FeaturevisorSchemas
import Foundation
import XCTest

/// A validation answers through the SDK's evaluation contract: modules see it as a `schema`
/// evaluation, and the result is built from what comes back. These hold what no fixture does.
final class SchemaEvaluationTests: XCTestCase {
    private static func datafile(cyclic: Bool) -> String {
        let loops = cyclic
            ? #",{"key":"loops","conditions":[{"feature":"loop"}],"operations":[{"op":"set","path":["required"],"value":["email","country"]}]}"#
            : ""
        return #"""
        {"schemaVersion":"4","revision":"1","segments":{},"variables":{},
         "features":{"loop":{"hash":"f1","bucketBy":"userId","traffic":[{"key":"self","conditions":[{"feature":"loop"}],"percentage":100000}]}},
         "schemas":{"signUp":{"hash":"s1","type":"object",
           "properties":{"email":{"type":"string","minLength":3},"country":{"type":"string"},"state":{"type":"string"}},
           "required":["email"],
           "messages":{"email":{"minLength":"At least {minLength} characters"}},
           "mutations":[{"key":"unitedStates","conditions":[{"input":"country","operator":"equals","value":"US"}],"operations":[{"op":"set","path":["required"],"value":["email","state"]}]}
        """# + loops + "]}}}"
    }

    private struct Made {
        let f: Featurevisor
        let s: Schemas
        let diagnostics: Box<[String]>
    }

    private func make(_ modules: [FeaturevisorModule] = [], cyclic: Bool = false, options: SchemasOptions = SchemasOptions()) throws -> Made {
        let diagnostics = Box<[String]>([])
        let f = createFeaturevisor(FeaturevisorOptions(
            datafile: try DatafileContent.fromJSON(Self.datafile(cyclic: cyclic)),
            context: ["userId": .string("user-1")],
            logLevel: .error,
            onDiagnostic: { diagnostic in diagnostics.mutate { $0.append(diagnostic.code) } },
            modules: modules
        ))
        return Made(f: f, s: Schemas(f, options: options), diagnostics: diagnostics)
    }

    private func schemaObserver(_ seen: Box<[Evaluation]>) -> FeaturevisorModule {
        FeaturevisorModule(name: "audit", observeEvaluation: { evaluation, _ in
            if evaluation.typeName == "schema" { seen.mutate { $0.append(evaluation) } }
        })
    }

    private func json(_ text: String) throws -> AnyValue {
        try JSONDecoder().decode(AnyValue.self, from: Data(text.utf8))
    }

    func testModulesObserveValidationsWithTheirReasonAndDetailsNeverValuesOrMessages() throws {
        let seen = Box<[Evaluation]>([])
        let made = try make([schemaObserver(seen)])
        defer { made.f.close() }

        XCTAssertTrue(made.s.validate("signUp", try json(#"{"email":"ada@example.com"}"#)).isValid)
        XCTAssertEqual(made.s.validate("signUp", try json(#"{"email":"a","country":"US"}"#)).issues.count, 2)
        _ = made.s.validate("missing", .object([:]))

        let observed = seen.value
        XCTAssertEqual(observed.map(\.key), ["signUp", "signUp", "missing"])
        XCTAssertEqual(observed.map(\.reason), [.package("valid"), .package("invalid"), .package("schema_not_found")])
        XCTAssertEqual(observed[0].details, try json(#"{"valid":true,"hash":"s1","issues":[]}"#))
        let invalid = try XCTUnwrap(observed[1].details?.asObject())
        XCTAssertEqual(invalid["valid"], .bool(false))
        XCTAssertEqual(invalid["hash"], .string("s1"))
        XCTAssertEqual(Set((invalid["issues"]?.asArray() ?? []).map(canonical)), Set([
            try json(#"{"path":["state"],"code":"required","mutation":"unitedStates"}"#),
            try json(#"{"path":["email"],"code":"minLength"}"#),
        ].map(canonical)))
        XCTAssertEqual(observed[2].details, try json(#"{"valid":false,"issues":[{"path":[],"code":"schemaNotFound"}]}"#))
        let text = String(decoding: try JSONEncoder().encode(observed), as: UTF8.self)
        XCTAssertFalse(text.contains("ada@example.com"))
        XCTAssertFalse(text.contains("At least"))
    }

    func testDescribingAFieldIsAReadNotAnAnswerSoNothingIsObserved() throws {
        let seen = Box<[Evaluation]>([])
        let made = try make([FeaturevisorModule(name: "audit", observeEvaluation: { evaluation, _ in seen.mutate { $0.append(evaluation) } })])
        defer { made.f.close() }

        XCTAssertTrue(made.s.get("signUp").withInput(try json(#"{"country":"US"}"#)).field("state").constraints.required)

        XCTAssertEqual(seen.value.count, 0)
    }

    func testAnswersFromWhatAfterEvaluationReturnsValidDropsTheIssuesInvalidWithNoneFailsClosed() throws {
        let turn = Box<String?>(nil)
        let made = try make([FeaturevisorModule(name: "override", afterEvaluation: { evaluation, _ in
            guard evaluation.typeName == "schema", let reason = turn.value else { return evaluation }
            var changed = evaluation
            changed.reason = .package(reason)
            return changed
        })])
        defer { made.f.close() }

        turn.mutate { $0 = "valid" }
        XCTAssertTrue(made.s.validate("signUp", try json(#"{"email":"a"}"#)).isValid)

        turn.mutate { $0 = "invalid" }
        let failed = made.s.validate("signUp", try json(#"{"email":"ada@example.com"}"#))
        XCTAssertEqual(failed.issues.map(\.code), [.refineError])
        XCTAssertEqual(failed.issues.first?.path, [])
    }

    /// A module that returns a new evaluation copied field by field, as the contract asks a module
    /// to replace one rather than change it, keeps a validation's reason text, its entry and its
    /// details, so the result is what it would have been. The Dart port lost the reason this way.
    func testAModuleThatCopiesAValidationIntoANewEvaluationKeepsItsAnswer() throws {
        let seen = Box<[Evaluation]>([])
        let made = try make([
            FeaturevisorModule(name: "copier", afterEvaluation: { evaluation, _ in
                var copy = Evaluation(type: evaluation.type, featureKey: evaluation.featureKey, reason: evaluation.reason)
                copy.entry = evaluation.entry
                copy.details = evaluation.details
                copy.error = evaluation.error
                return copy
            }),
            schemaObserver(seen),
        ])
        defer { made.f.close() }

        XCTAssertTrue(made.s.validate("signUp", try json(#"{"email":"ada@example.com"}"#)).isValid)
        let invalid = made.s.validate("signUp", try json(#"{"email":"a","country":"US"}"#))
        XCTAssertEqual(Set(invalid.issues.map(\.code)), [.minLength, .required])

        XCTAssertEqual(seen.value.map(\.reason.rawValue), ["valid", "invalid"])
        XCTAssertEqual(seen.value.map(\.key), ["signUp", "signUp"])
        XCTAssertEqual(made.diagnostics.value, [])
    }

    func testAMutationWhoseConditionFailsFailsTheValueClosedReportedOnce() throws {
        let seen = Box<[Evaluation]>([])
        let made = try make([schemaObserver(seen)], cyclic: true)
        defer { made.f.close() }

        let result = made.s.validate("signUp", try json(#"{"email":"ada@example.com"}"#))

        XCTAssertEqual(result.issues.map(\.code), [.refineError])
        XCTAssertEqual(result.issues.first?.path, [])
        XCTAssertEqual(made.diagnostics.value.filter { $0 == "evaluation_error" }.count, 1)
        XCTAssertEqual(seen.value.map(\.reason), [.error])
        XCTAssertEqual(seen.value.first?.error, "Circular evaluation requirement")
    }

    func testWordsTheIssueOfAValueFailedClosedThroughTheApplicationsTranslator() throws {
        let made = try make(cyclic: true, options: SchemasOptions(translator: { issue, _ in "translated \(issue.code.rawValue)" }))
        defer { made.f.close() }

        let result = made.s.validate("signUp", try json(#"{"email":"ada@example.com"}"#))

        XCTAssertEqual(result.issues.map(\.message), ["translated refineError"])
    }

    func testWordsNothingTheCallerNeverGetsOnceAConditionFailedInAViewToo() throws {
        let worded = Box<[String]>([])
        let made = try make(cyclic: true, options: SchemasOptions(
            messages: [.minLength: .custom { _, _ in
                worded.mutate { $0.append("message minLength") }
                return "too short"
            }],
            translator: { issue, _ in
                worded.mutate { $0.append("translate \(issue.code.rawValue)") }
                return nil
            }
        ))
        defer { made.f.close() }

        // The field's own issue is not worded once the cycle failed the evaluation, in a view where a
        // mutation's condition is matched while the field is located.
        let field = made.s.get("signUp").withInput(try json(#"{"country":"NL"}"#)).field("email").validate(.string("a"))
        XCTAssertEqual(field.issues.map(\.code), [.refineError])
        let root = made.s.validate("signUp", try json(#"{"email":"a","country":"US"}"#))
        XCTAssertEqual(root.issues.map(\.code), [.refineError])

        XCTAssertEqual(worded.value, ["translate refineError", "translate refineError"])
    }

    func testAFieldInARootViewWithACheckIsObservedOnce() throws {
        let seen = Box<[Evaluation]>([])
        let checked = Box(0)
        let made = try make([schemaObserver(seen)])
        defer { made.f.close() }
        let handle = made.s.get("signUp", options: HandleOptions(refinements: [
            Refinement("known", path: "email", reads: ["country"]) { _, _ in
                checked.mutate { $0 += 1 }
                return true
            },
        ]))

        let result = handle.withInput(try json(#"{"email":"x","country":"nl"}"#)).field("email").validate(.string("ada@example.com"))

        XCTAssertTrue(result.isValid)
        XCTAssertEqual(checked.value, 1)
        XCTAssertEqual(seen.value.map(\.reason), [.package("valid")])
    }

    func testChecksInCodeRunAfterTheEvaluationSoAFailedCheckIsNotInIt() throws {
        let seen = Box<[Evaluation]>([])
        let made = try make([schemaObserver(seen)])
        defer { made.f.close() }
        let handle = made.s.get("signUp", options: HandleOptions(refinements: [
            Refinement("broken", path: "email") { _, _ in throw CocoaError(.featureUnsupported) },
        ]))

        let result = handle.validate(try json(#"{"email":"ada@example.com"}"#))

        XCTAssertEqual(result.issues.map(\.code), [.refineError])
        XCTAssertEqual(seen.value.map(\.reason), [.package("valid")])
        XCTAssertEqual(made.diagnostics.value, ["schema_check_error"])
    }

    func testValidationsFromManyThreadsAreEachObservedOnce() throws {
        let seen = Box<[Evaluation]>([])
        let made = try make([schemaObserver(seen)])
        defer { made.f.close() }
        let valid = try json(#"{"email":"ada@example.com"}"#)
        let invalid = try json(#"{"email":"a","country":"US"}"#)
        let s = made.s

        DispatchQueue.concurrentPerform(iterations: 100) { index in
            let result = s.validate("signUp", index.isMultiple(of: 2) ? valid : invalid)
            XCTAssertEqual(result.isValid, index.isMultiple(of: 2))
        }

        XCTAssertEqual(seen.value.filter { $0.reason == .package("valid") }.count, 50)
        XCTAssertEqual(seen.value.filter { $0.reason == .package("invalid") }.count, 50)
    }
}
