import Foundation
import XCTest
@testable import Featurevisor

/// Conditions written for a newer release than this SDK fail closed, block by block, and say so
/// once, beyond what conditions-value-from.json pins.
final class UnsupportedConditionsTests: XCTestCase {
    private func json(_ text: String) throws -> AnyValue {
        try JSONDecoder().decode(AnyValue.self, from: Data(text.utf8))
    }

    private func instance(_ datafile: String) -> (Featurevisor, ConcurrencyBox<[FeaturevisorDiagnostic]>) {
        let diagnostics = ConcurrencyBox<[FeaturevisorDiagnostic]>([])
        let f = createFeaturevisor(FeaturevisorOptions(
            logLevel: .warn,
            onDiagnostic: { diagnostic in diagnostics.mutate { $0.append(diagnostic) } }
        ))
        XCTAssertTrue(f.setDatafile(json: datafile))
        return (f, diagnostics)
    }

    private func unsupported(_ diagnostics: ConcurrencyBox<[FeaturevisorDiagnostic]>) -> [FeaturevisorDiagnostic] {
        diagnostics.value.filter { $0.code == "condition_unsupported" }
    }

    func testTheCheckNamesTheFirstConstructItDoesNotKnow() throws {
        let cases: [(String, String?)] = [
            (#"{"attribute":"country","operator":"equals","value":"nl"}"#, nil),
            (#"{"attribute":"country","operator":"equalsIgnoringCase","value":"nl"}"#, "operator equalsIgnoringCase"),
            (#"{"attribute":"country","operator":"equals","value":"nl","caseInsensitive":true}"#, "key caseInsensitive"),
            (#"{"session":"pages","operator":"greaterThan","value":3}"#, "comparison operator, session, value"),
            (#"{"and":[{"attribute":"country","operator":"equals","value":"nl"}],"label":"Dutch"}"#, "key label"),
            (#"{"or":[{"not":[{"attribute":"a","operator":"in","value":[],"z":1,"y":2}]}]}"#, "key y"),
            (#"{"feature":"paid","enabledIn":"production"}"#, "key enabledIn"),
            // `{ feature, variable }` is a variable comparison, which takes both.
            (#"{"feature":"paid","variable":"limit","path":["a"],"operator":"equals","value":1}"#, nil),
            (#"{"attribute":"a","operator":"equals","valueFrom":{"attribute":"b"}}"#, nil),
            (#"{"attribute":"a","operator":"equals","valueFrom":{"variable":"b","path":["c",0]}}"#, nil),
            (#"{"attribute":"a","operator":"equals","valueFrom":{"feature":"f","variable":"v"}}"#, nil),
            (#"{"attribute":"a","operator":"equals","valueFrom":{"feature":"f"}}"#, "valueFrom feature"),
            (#"{"attribute":"a","operator":"equals","valueFrom":{"attribute":"b","path":["c"]}}"#, "valueFrom attribute, path"),
            (#"{"attribute":"a","operator":"equals","valueFrom":{"session":"b"}}"#, "valueFrom session"),
            (#"{"attribute":"a","operator":"equals","valueFrom":{"attribute":1}}"#, "valueFrom attribute"),
            (#"{"attribute":"a","operator":"equals","valueFrom":"b"}"#, "valueFrom "),
            // Values that are not objects keep the answers they have always had.
            (#"["dutch","*",null]"#, nil),
        ]
        for (conditions, expected) in cases {
            XCTAssertEqual(findUnsupportedCondition(try json(conditions), readers: nil), expected, conditions)
            // Decoding keeps what it does not know, and finds the same construct.
            let decoded = try JSONDecoder().decode(Condition.self, from: Data(conditions.utf8))
            XCTAssertEqual(findUnsupportedCondition(decoded), expected, conditions)
        }
        // A package's reader is a kind and a source of its own.
        let readers: [String: ConditionReader] = ["input": { _ in nil }]
        XCTAssertNil(findUnsupportedCondition(try json(#"{"input":"a","operator":"equals","valueFrom":{"input":"b"}}"#), readers: readers))
        XCTAssertNil(findUnsupportedCondition(try json(#"{"attribute":"a","operator":"equals","valueFrom":{"input":"b"}}"#), readers: readers))
        XCTAssertEqual(findUnsupportedCondition(try json(#"{"input":"a","operator":"equals","path":["b"]}"#), readers: readers), "key path")
        XCTAssertEqual(findUnsupportedCondition(try json(#"{"input":"a","operator":"equals","valueFrom":{"input":"b","path":["c"]}}"#), readers: readers), "valueFrom input, path")
        XCTAssertEqual(findUnsupportedCondition(try json(#"{"input":"a","operator":"equals"}"#), readers: nil), "comparison input, operator")
    }

    func testADatafileKeepsWhatItDoesNotKnowWhenDecodedAndWritten() throws {
        let datafile = try DatafileContent.fromJSON("""
        {"schemaVersion":"4","revision":"1","segments":{"future":{"conditions":{"session":"pages","operator":"greaterThan","value":3}}},
         "features":{"subject":{"bucketBy":"userId","traffic":[
           {"key":"subject","conditions":{"attribute":"country","operator":"equals","value":"nl","caseInsensitive":true},"percentage":100000}]}}}
        """)
        let written = try datafile.toJSON()
        XCTAssertTrue(written.contains(#""caseInsensitive":true"#), written)
        XCTAssertTrue(written.contains(#""session":"pages""#), written)
        XCTAssertEqual(try DatafileContent.fromJSON(written), datafile)
    }

    func testSchemaFourReportsOnFirstReadOncePerLoad() throws {
        let datafile = """
        {"schemaVersion":"4","revision":"1","featurevisorVersion":"4.99.0","segments":{},
         "features":{
           "subject":{"bucketBy":"userId","traffic":[
             {"key":"subject","conditions":"[{\\"attribute\\":\\"country\\",\\"operator\\":\\"equalsIgnoringCase\\",\\"value\\":\\"NL\\"}]","percentage":100000},
             {"key":"fallback","conditions":"*","percentage":0}]},
           "other":{"bucketBy":"userId","traffic":[{"key":"all","conditions":"*","percentage":100000}]}}}
        """
        let (f, diagnostics) = instance(datafile)
        defer { f.close() }
        XCTAssertEqual(unsupported(diagnostics).count, 0)
        XCTAssertFalse(f.isEnabled("subject", ["country": .string("nl")]))
        XCTAssertFalse(f.isEnabled("subject", ["country": .string("nl")]))
        XCTAssertTrue(f.isEnabled("other"))
        let reported = unsupported(diagnostics)
        XCTAssertEqual(reported.count, 1)
        XCTAssertEqual(reported.first?.level, .warn)
        XCTAssertEqual(reported.first?.details, [
            "entityType": .string("feature"),
            "entityKey": .string("subject"),
            "construct": .string("operator equalsIgnoringCase"),
            "featurevisorVersion": .string("4.99.0"),
        ])
        // A retained definition does not report again, a replaced one does.
        XCTAssertTrue(f.setDatafile(json: #"{"schemaVersion":"4","revision":"2","segments":{},"features":{}}"#))
        XCTAssertFalse(f.isEnabled("subject", ["country": .string("nl")]))
        XCTAssertEqual(unsupported(diagnostics).count, 1)
        XCTAssertTrue(f.setDatafile(json: datafile))
        XCTAssertFalse(f.isEnabled("subject", ["country": .string("nl")]))
        XCTAssertEqual(unsupported(diagnostics).count, 2)
        XCTAssertFalse(diagnostics.value.contains { $0.code == "conditions_parse_error" })
    }

    func testSchemaTwoReportsOnLoadingAndSegmentsFailClosedThroughNot() throws {
        let (f, diagnostics) = instance("""
        {"schemaVersion":"2","revision":"1","segments":{
           "future":{"key":"future","conditions":"[{\\"attribute\\":\\"country\\",\\"operator\\":\\"equalsIgnoringCase\\",\\"value\\":\\"NL\\"}]"}},
         "features":{"subject":{"key":"subject","bucketBy":"userId","traffic":[
           {"key":"subject","segments":{"not":["future"]},"percentage":100000,"allocation":[]}]}}}
        """)
        defer { f.close() }
        // Reported while loading, with no featurevisorVersion to name.
        XCTAssertEqual(unsupported(diagnostics).map(\.details), [[
            "entityType": .string("segment"),
            "entityKey": .string("future"),
            "construct": .string("operator equalsIgnoringCase"),
        ]])
        XCTAssertFalse(f.isEnabled("subject", ["country": .string("de")]))
        XCTAssertEqual(unsupported(diagnostics).count, 1)
    }

    func testSchemaTwoNamesTheDatafilesRelease() throws {
        let (f, diagnostics) = instance("""
        {"schemaVersion":"2","revision":"1","featurevisorVersion":"4.99.0","segments":{},
         "features":{"subject":{"key":"subject","bucketBy":"userId","traffic":[
           {"key":"subject","segments":"*","percentage":100000,"allocation":[]}],
           "force":[{"conditions":[{"attribute":"country","operator":"equalsIgnoringCase","value":"NL"}],"enabled":false}]}}}
        """)
        defer { f.close() }
        XCTAssertEqual(unsupported(diagnostics).map(\.details), [[
            "entityType": .string("feature"),
            "entityKey": .string("subject"),
            "construct": .string("operator equalsIgnoringCase"),
            "featurevisorVersion": .string("4.99.0"),
        ]])
        XCTAssertTrue(f.isEnabled("subject", ["country": .string("nl")]))
    }

    func testAReaderSourceInADatafileIsUnsupported() throws {
        let raw = #"{"attribute":"confirm","operator":"equals","valueFrom":{"input":"password"}}"#
        let decoded = try JSONDecoder().decode(Condition.self, from: Data(raw.utf8))
        XCTAssertEqual(decoded, .unsupported(try json(raw)))
        XCTAssertEqual(findUnsupportedCondition(decoded), "valueFrom input")
    }

    func testAKnownComparisonWrittenWronglyStillLoads() throws {
        // A comparison written wrongly does not match, so `not` around it matches, as
        // conditions-value-from.json pins. An uncompiled path is the exception: as in JavaScript,
        // and as sdk-v4-cases.json pins for a variable leaf, the evaluation that reaches one
        // fails. Other flags keep working.
        let datafile = """
        {"schemaVersion":"4","revision":"1","segments":{},
         "features":{
           "path":{"bucketBy":"userId","traffic":[
             {"key":"path","conditions":{"not":[{"attribute":"cartTotal","operator":"lessThan","valueFrom":{"variable":"threshold","path":"a.b"}}]},"percentage":100000}]},
           "operator":{"bucketBy":"userId","traffic":[
             {"key":"operator","conditions":[{"not":[{"attribute":"country","operator":5,"value":"nl"}]}],"percentage":100000}]},
           "text":{"bucketBy":"userId","traffic":[
             {"key":"text","conditions":"{\\"not\\":[{\\"feature\\":\\"healthy\\",\\"enabled\\":\\"yes\\"}]}","percentage":100000}]},
           "healthy":{"bucketBy":"userId","traffic":[{"key":"all","conditions":"*","percentage":100000}]}},
         "variables":{"threshold":{"type":"object","defaultValue":{"a":{"b":10}}}}}
        """
        let (f, diagnostics) = instance(datafile)
        defer { f.close() }
        let context: Context = ["cartTotal": .int(5), "country": .string("de")]
        XCTAssertEqual(f.evaluateFlag("path", context: context).reason, .error)
        for key in ["operator", "text"] {
            let evaluation = f.evaluateFlag(key, context: context)
            XCTAssertEqual(evaluation.reason, .rule, key)
            XCTAssertEqual(evaluation.enabled, true, key)
        }
        XCTAssertTrue(f.isEnabled("healthy", context))
        XCTAssertEqual(unsupported(diagnostics).count, 0)
        XCTAssertFalse(diagnostics.value.contains { $0.code == "conditions_parse_error" })
        // Written back as it was read.
        let loaded = try DatafileContent.fromJSON(datafile)
        let written = try loaded.toJSON()
        XCTAssertTrue(written.contains(#""operator":5"#), written)
        XCTAssertTrue(written.contains(#""path":"a.b""#), written)
        XCTAssertEqual(try DatafileContent.fromJSON(written), loaded)
    }

    func testThePublicMatcherFailsClosedToo() throws {
        let conditions = try JSONDecoder().decode(
            Condition.self,
            from: Data(#"{"not":[{"attribute":"country","operator":"equalsIgnoringCase","value":"NL"}]}"#.utf8)
        )
        XCTAssertFalse(allConditionsAreMatched(conditions, context: ["country": .string("nl")]))
        XCTAssertFalse(allConditionsAreMatched(conditions, context: ["country": .string("de")]))
        let built = Condition.not([.predicate(ConditionPredicate(attribute: "country", operator: "equalsIgnoringCase", value: .string("NL")))])
        XCTAssertFalse(allConditionsAreMatched(built, context: ["country": .string("de")]))
        XCTAssertTrue(allConditionsAreMatched(.not([.predicate(ConditionPredicate(attribute: "country", operator: "equals", value: .string("nl")))]), context: ["country": .string("de")]))
    }

    func testConditionsBuiltInCodeAreCheckedToo() throws {
        var datafile = DatafileContent(schemaVersion: "4", revision: "1", segments: [:], features: [:])
        datafile.features["subject"] = try JSONDecoder().decode(Feature.self, from: Data(#"""
        {"bucketBy":"userId","traffic":[{"key":"all","conditions":"*","percentage":100000}]}
        """#.utf8))
        datafile.features["subject"]?.traffic[0].conditions = .not([
            .predicate(ConditionPredicate(attribute: "country", operator: "equalsIgnoringCase", value: .string("NL"))),
        ])
        let diagnostics = ConcurrencyBox<[FeaturevisorDiagnostic]>([])
        let f = createFeaturevisor(FeaturevisorOptions(
            datafile: datafile, logLevel: .warn,
            onDiagnostic: { diagnostic in diagnostics.mutate { $0.append(diagnostic) } }
        ))
        defer { f.close() }
        XCTAssertFalse(f.isEnabled("subject", ["country": .string("de")]))
        XCTAssertEqual(unsupported(diagnostics).first?.details["construct"], .string("operator equalsIgnoringCase"))
    }

    // MARK: Package conditions

    /// The instance is kept for the test, since a module API holds it weakly.
    private var kept: Featurevisor?

    private func package() throws -> (FeaturevisorModuleApi, ConcurrencyBox<[FeaturevisorDiagnostic]>) {
        let diagnostics = ConcurrencyBox<[FeaturevisorDiagnostic]>([])
        let f = createFeaturevisor(FeaturevisorOptions(
            datafile: try DatafileContent.fromJSON(#"""
            {"schemaVersion":"4","revision":"1","featurevisorVersion":"4.99.0",
             "segments":{"future":{"conditions":"{\"attribute\":\"country\",\"operator\":\"equalsIgnoringCase\",\"value\":\"NL\"}"}},
             "features":{},"variables":{}}
            """#),
            context: ["country": .string("nl")],
            logLevel: .warn,
            onDiagnostic: { diagnostic in diagnostics.mutate { $0.append(diagnostic) } }
        ))
        kept = f
        let api = ConcurrencyBox<FeaturevisorModuleApi?>(nil)
        f.addModule(FeaturevisorModule(name: "package", setup: { api.value = $0 }))
        return (try XCTUnwrap(api.value), diagnostics)
    }

    func testAPackagesConditionsReportOnceForEachSetOfReaders() throws {
        let (api, diagnostics) = try package()
        let conditions = try json(#"{"not":[{"input":"confirm","operator":"equals","valueFrom":{"session":"country"}}]}"#)
        let input: ConditionReader = { _ in .string("a") }
        let session: ConditionReader = { _ in .string("a") }
        for _ in 0..<3 {
            XCTAssertFalse(api.matchConditions(conditions, options: MatchConditionsOptions(type: "schema", key: "signUp", readers: ["input": input])))
            XCTAssertFalse(api.matchConditions(conditions, options: MatchConditionsOptions(type: "schema", readers: ["input": input, "other": input])))
            XCTAssertFalse(api.matchConditions(conditions, options: MatchConditionsOptions(type: "schema", readers: ["other": input, "input": input])))
        }
        let reported = unsupported(diagnostics)
        XCTAssertEqual(reported.map(\.details), [
            ["entityType": .string("schema"), "entityKey": .string("signUp"), "construct": .string("valueFrom session"), "featurevisorVersion": .string("4.99.0")],
            // With no key, entityKey is left out rather than null.
            ["entityType": .string("schema"), "construct": .string("valueFrom session"), "featurevisorVersion": .string("4.99.0")],
        ])
        // A reader that answers the source makes the same conditions known.
        XCTAssertTrue(api.matchConditions(conditions, options: MatchConditionsOptions(readers: ["input": input, "session": { _ in .string("b") }])))
        _ = session
        XCTAssertEqual(unsupported(diagnostics).count, 2)
    }

    func testEachPackageEntryReportsUnderItsOwnKey() throws {
        let (api, diagnostics) = try package()
        let conditions = try json(#"{"attribute":"country","operator":"equalsIgnoringCase","value":"NL"}"#)
        for _ in 0..<2 {
            for key in ["signUp", "checkout"] {
                XCTAssertFalse(api.matchConditions(conditions, options: MatchConditionsOptions(type: "schema", key: key)))
            }
        }
        XCTAssertEqual(unsupported(diagnostics).map { $0.details["entityKey"] }, [.string("signUp"), .string("checkout")])
    }

    func testAnEntryReportsEachConstructOnceWhateverConditionsHoldIt() throws {
        let (api, diagnostics) = try package()
        let options = MatchConditionsOptions(type: "schema", key: "signUp", readers: ["input": { _ in .string("a") }])
        // Two conditions with the same construct, then one with another, then the first again.
        for text in [
            #"{"input":"email","operator":"equalsIgnoringCase","value":"a"}"#,
            #"[{"input":"email","operator":"equalsIgnoringCase","value":"b"}]"#,
            #"{"input":"email","operator":"equals","valueFrom":{"session":"email"}}"#,
            #"{"input":"email","operator":"equalsIgnoringCase","value":"a"}"#,
        ] {
            XCTAssertFalse(api.matchConditions(.string(text), options: options), text)
            XCTAssertFalse(api.matchConditions(try json(text), options: options), text)
        }
        XCTAssertEqual(unsupported(diagnostics).map { $0.details["construct"] }, [
            .string("operator equalsIgnoringCase"), .string("valueFrom session"),
        ])
    }

    func testAPackageStartsOverWhatItReportedAtTheBound() throws {
        let (api, diagnostics) = try package()
        let readers = MatchConditionsOptions(readers: ["input": { _ in .string("a") }])
        for index in 0..<1_500 {
            XCTAssertFalse(api.matchConditions(try json(#"{"input":"a","operator":"equals","value":"a","note\#(index)":1}"#), options: readers))
        }
        // Every construct not seen before reports, past the bound too.
        XCTAssertEqual(unsupported(diagnostics).count, 1_500)
        // The memory started over at 1,000, so the first construct reports once more, and only once.
        for _ in 0..<3 {
            XCTAssertFalse(api.matchConditions(try json(#"{"input":"a","operator":"equals","value":"a","note0":1}"#), options: readers))
        }
        XCTAssertEqual(unsupported(diagnostics).count, 1_501)
    }

    func testReportsStartOverAtTheirBoundAndRepeatAtMostOncePerCycle() throws {
        let reported = ConcurrencyBox<[String]>([])
        let provider = InstanceEvaluationDataProvider(
            datafile: DatafileContent(schemaVersion: "4", revision: "1", segments: [:], features: [:]),
            reportDiagnostic: { diagnostic in reported.mutate { $0.append(diagnostic.details["construct"]?.asString() ?? "") } }
        )
        let bound = InstanceEvaluationDataProvider.unsupportedPackageConditionsBound
        XCTAssertEqual(bound, 1_000)
        func report(_ construct: String) {
            provider.reportUnsupportedPackageConditions(readers: ["input": { _ in nil }], construct: construct, type: "schema", key: "signUp")
        }
        for _ in 0..<3 { report("operator repeated") }
        for index in 1..<bound {
            report("operator \(index)")
            report("operator repeated")
        }
        XCTAssertEqual(reported.value.count, bound)
        XCTAssertEqual(provider.getUnsupportedPackageConditionsCount(), bound)
        // At the bound a construct not seen before still reports, and the memory starts over.
        report("operator new")
        XCTAssertEqual(reported.value.last, "operator new")
        XCTAssertEqual(provider.getUnsupportedPackageConditionsCount(), 1)
        // So the repeated construct reports once in this cycle, never on every call.
        for _ in 0..<5 { report("operator repeated") }
        XCTAssertEqual(reported.value.filter { $0 == "operator repeated" }.count, 2)
        // Cycle after cycle, more constructs than the bound each report once, repeats inside a
        // cycle never do, and the memory never holds more than the bound.
        for index in 0..<(bound * 3) {
            let before = reported.value.count
            report("cycle \(index % (bound + 7))")
            report("cycle \(index % (bound + 7))")
            XCTAssertEqual(reported.value.count - before, 1)
            XCTAssertLessThanOrEqual(provider.getUnsupportedPackageConditionsCount(), bound)
        }
    }

    func testTheTextCacheStartsOverAtItsBound() throws {
        let (api, diagnostics) = try package()
        let bound = parsedConditionsBound
        XCTAssertEqual(bound, 1_024)
        let input: ConditionReader = { _ in .string("a") }
        // Texts a package makes up at run time.
        for index in 0..<(bound * 2 + 10) {
            XCTAssertTrue(api.matchConditions(.string(#"{"attribute":"country","operator":"notEquals","value":"\#(index)"}"#)))
            XCTAssertLessThanOrEqual(parsedConditionsCount(), bound)
        }
        // One text with readers of many names.
        let text = AnyValue.string(#"{"input":"a","operator":"equals","value":"a"}"#)
        for index in 0..<(bound + 10) {
            XCTAssertFalse(api.matchConditions(text, options: MatchConditionsOptions(readers: ["r\(index)": input])))
            XCTAssertTrue(api.matchConditions(text, options: MatchConditionsOptions(readers: ["input": input, "r\(index)": input])))
            XCTAssertLessThanOrEqual(parsedConditionsCount(), bound)
        }
        // A text the cache let go of is checked again, and still reports once per set of readers.
        let future = AnyValue.string(#"{"attribute":"country","operator":"equalsIgnoringCase","value":"NL"}"#)
        let before = unsupported(diagnostics).count
        XCTAssertFalse(api.matchConditions(future, options: MatchConditionsOptions(type: "schema", key: "again")))
        for index in 0..<(bound + 10) {
            _ = api.matchConditions(.string(#"{"attribute":"country","operator":"notEquals","value":"\#(index)"}"#))
        }
        XCTAssertFalse(api.matchConditions(future, options: MatchConditionsOptions(type: "schema", key: "again")))
        XCTAssertEqual(unsupported(diagnostics).count - before, 1)
    }

    func testAPackageReportsOnceFromManyThreads() throws {
        let (api, diagnostics) = try package()
        let conditions = try json(#"[{"attribute":"country","operator":"equalsIgnoringCase","value":"NL"}]"#)
        DispatchQueue.concurrentPerform(iterations: 1_000) { _ in
            XCTAssertFalse(api.matchConditions(conditions))
        }
        XCTAssertEqual(unsupported(diagnostics).count, 1)
    }

    func testASegmentAPackageReferencesFailsClosedThroughNot() throws {
        let (api, diagnostics) = try package()
        XCTAssertFalse(api.matchConditions(try json(#"{"not":["future"]}"#)))
        XCTAssertFalse(api.matchConditions(.string("future")))
        XCTAssertEqual(unsupported(diagnostics).map { $0.details["entityKey"] }, [.string("future")])
    }

    func testAPackageMayReportAgainAfterTheDatafileChanges() throws {
        let (api, diagnostics) = try package()
        let conditions = try json(#"{"attribute":"country","operator":"equalsIgnoringCase","value":"NL"}"#)
        XCTAssertFalse(api.matchConditions(conditions))
        XCTAssertFalse(api.matchConditions(conditions))
        XCTAssertTrue(try XCTUnwrap(kept).setDatafile(json: #"{"schemaVersion":"4","revision":"2","segments":{},"features":{}}"#))
        XCTAssertFalse(api.matchConditions(conditions))
        XCTAssertEqual(unsupported(diagnostics).count, 2)
    }
}
