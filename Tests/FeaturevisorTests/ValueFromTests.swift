import Foundation
import XCTest
@testable import Featurevisor

/// Comparisons whose other side is read through `valueFrom`, beyond what
/// conditions-value-from.json pins: what is read, how often, and when nothing is.
final class ValueFromTests: XCTestCase {
    /// A datafile whose feature `subject` turns on when `conditions` match.
    private func datafile(_ conditions: String, variables: String = "{}", features: String = "") throws -> DatafileContent {
        try DatafileContent.fromJSON("""
        {"schemaVersion":"4","revision":"1","segments":{},
         "features":{\(features)"subject":{"bucketBy":"userId","traffic":[
           {"key":"subject","conditions":\(conditions),"percentage":100000},
           {"key":"fallback","conditions":"*","percentage":0}]}},
         "variables":\(variables)}
        """)
    }

    /// Counts each variable's evaluations as a dependency, and keeps the session the flag `subject` evaluates in.
    private func instance(_ datafile: DatafileContent) -> (Featurevisor, ConcurrencyBox<[String]>, ConcurrencyBox<EvaluationSession?>) {
        let reads = ConcurrencyBox<[String]>([])
        let session = ConcurrencyBox<EvaluationSession?>(nil)
        let module = FeaturevisorModule(name: "reads", beforeEvaluation: { options in
            if options.dependencyOf != nil, let key = options.variableKey { reads.mutate { $0.append(key) } }
            if options.featureKey == "subject", options.type == .flag { session.value = options.dependencies.session }
            return options
        })
        let f = createFeaturevisor(FeaturevisorOptions(datafile: datafile, logLevel: .fatal, modules: [module]))
        return (f, reads, session)
    }

    func testTwoAttributesStayOffTheDependencySession() throws {
        let (f, _, session) = instance(try datafile(#"{"attribute":"shippingCountry","operator":"notEquals","valueFrom":{"attribute":"billing.country"}}"#))
        defer { f.close() }
        XCTAssertTrue(f.isEnabled("subject", ["shippingCountry": .string("nl"), "billing": .object(["country": .string("de")])]))
        XCTAssertFalse(f.isEnabled("subject", ["shippingCountry": .string("nl"), "billing": .object(["country": .string("nl")])]))
        XCTAssertEqual(session.value?.workCounts.keys, 0)
    }

    func testAVariableOnTheOtherSideIsReadThroughTheSession() throws {
        let (f, reads, session) = instance(try datafile(
            #"{"attribute":"cartTotal","operator":"greaterThanOrEquals","valueFrom":{"variable":"threshold"}}"#,
            variables: #"{"threshold":{"type":"integer","defaultValue":4000}}"#
        ))
        defer { f.close() }
        XCTAssertTrue(f.isEnabled("subject", ["cartTotal": .int(4000)]))
        XCTAssertFalse(f.isEnabled("subject", ["cartTotal": .int(3999)]))
        XCTAssertEqual(reads.value, ["threshold", "threshold"])
        XCTAssertEqual(session.value?.workCounts.keys, 1)
    }

    func testTheOtherSideIsNotReadWhenTheLeftSideIsMissing() throws {
        let (f, reads, _) = instance(try datafile(
            #"{"attribute":"cartTotal","operator":"notEquals","valueFrom":{"variable":"threshold"}}"#,
            variables: #"{"threshold":{"type":"integer","defaultValue":4000}}"#
        ))
        defer { f.close() }
        XCTAssertFalse(f.isEnabled("subject", [:]))
        XCTAssertEqual(reads.value, [])
    }

    /// The dependency memo keeps a variable with no value apart from null, and remembers it too.
    func testAVariableWithNoValueIsEvaluatedOnceForTwoComparisons() throws {
        let (f, reads, _) = instance(try datafile(
            #"[{"attribute":"country","operator":"notEquals","valueFrom":{"variable":"missing"}},{"attribute":"currency","operator":"notIn","valueFrom":{"variable":"missing"}}]"#
        ))
        defer { f.close() }
        XCTAssertTrue(f.isEnabled("subject", ["country": .string("nl"), "currency": .string("EUR")]))
        XCTAssertEqual(reads.value, ["missing"])
    }

    func testADisabledFeaturesVariableIsMissingButNullIsAValue() throws {
        let features = """
        "off":{"bucketBy":"userId","variablesSchema":{"limit":{"type":"integer","defaultValue":3}},"traffic":[{"key":"none","conditions":"*","percentage":0}]},
        "nulled":{"bucketBy":"userId","variablesSchema":{"limit":{"type":"integer","defaultValue":null}},"traffic":[{"key":"all","conditions":"*","percentage":100000}]},
        """
        let missing = try datafile(#"{"attribute":"limit","operator":"equals","valueFrom":{"feature":"off","variable":"limit"}}"#, features: features)
        let f = createFeaturevisor(FeaturevisorOptions(datafile: missing, logLevel: .fatal))
        defer { f.close() }
        XCTAssertFalse(f.isEnabled("subject", ["limit": .null]))
        let null = try datafile(#"{"attribute":"limit","operator":"equals","valueFrom":{"feature":"nulled","variable":"limit"}}"#, features: features)
        f.setDatafile(null, replace: true)
        XCTAssertTrue(f.isEnabled("subject", ["limit": .null]))
    }

    func testAVariableWithNoValueStillComparesAsNullWithALiteral() throws {
        let f = createFeaturevisor(FeaturevisorOptions(datafile: try datafile(#"{"variable":"missing","operator":"isNull"}"#), logLevel: .fatal))
        defer { f.close() }
        XCTAssertTrue(f.isEnabled("subject"))
        // Through a path it is missing.
        f.setDatafile(try datafile(#"{"variable":"missing","path":["a"],"operator":"notExists"}"#), replace: true)
        XCTAssertTrue(f.isEnabled("subject"))
        // On the left of a read it is missing, so nothing matches.
        f.setDatafile(try datafile(#"{"variable":"missing","operator":"notEquals","valueFrom":{"attribute":"country"}}"#), replace: true)
        XCTAssertFalse(f.isEnabled("subject", ["country": .string("nl")]))
    }

    func testALiteralVariableLeafWithAnEmptyPathReadsNoValueAsNull() throws {
        // An empty path reads the variable whole, so a literal compares no value as null, as with no path.
        let f = createFeaturevisor(FeaturevisorOptions(datafile: try datafile(#"{"variable":"missing","path":[],"operator":"isNull"}"#), logLevel: .fatal))
        defer { f.close() }
        XCTAssertTrue(f.isEnabled("subject"))
        f.setDatafile(try datafile(#"{"variable":"missing","path":[],"operator":"notExists"}"#), replace: true)
        XCTAssertFalse(f.isEnabled("subject"))
        // On the left of a read it is missing still, so nothing matches.
        f.setDatafile(try datafile(#"{"variable":"missing","path":[],"operator":"notEquals","valueFrom":{"attribute":"country"}}"#), replace: true)
        XCTAssertFalse(f.isEnabled("subject", ["country": .string("nl")]))
    }

    func testOperatorsThatTakeNoValueAndPatternsNeverCompareWithARead() throws {
        let variables = #"{"pattern":{"type":"string","defaultValue":".*"}}"#
        let context: Context = ["left": .string("x"), "other": .string(".*"), "empty": .string("")]
        for op in ["exists", "notExists", "isNull", "notNull", "empty", "notEmpty", "matches", "notMatches"] {
            for left in ["left", "empty", "absent"] {
                for source in [#"{"attribute":"other"}"#, #"{"attribute":"absent"}"#, #"{"variable":"pattern"}"#] {
                    let conditions = #"{"not":[{"not":[{"attribute":"\#(left)","operator":"\#(op)","valueFrom":\#(source)}]}]}"#
                    let f = createFeaturevisor(FeaturevisorOptions(datafile: try datafile(conditions, variables: variables), logLevel: .fatal))
                    XCTAssertFalse(f.isEnabled("subject", context), "\(op) \(left) \(source)")
                    f.close()
                }
            }
        }
    }

    func testAPathIntoAFeaturesVariableOnEitherSide() throws {
        let features = #""plans":{"bucketBy":"userId","variablesSchema":{"limits":{"type":"object","defaultValue":{"seats":[3,5]}}},"traffic":[{"key":"all","conditions":"*","percentage":100000}]},"#
        let f = createFeaturevisor(FeaturevisorOptions(datafile: try datafile(
            #"{"feature":"plans","variable":"limits","path":["seats",1],"operator":"greaterThan","valueFrom":{"feature":"plans","variable":"limits","path":["seats","0"]}}"#,
            features: features
        ), logLevel: .fatal))
        defer { f.close() }
        XCTAssertTrue(f.isEnabled("subject"))
    }

    func testComparisonsReadingTheOtherSideRoundTripThroughJSON() throws {
        let sources: [ConditionSource] = [
            .attribute("billing.country"),
            .variable(variable: "threshold"),
            .variable(variable: "plans", path: [.key("pro"), .index(0)]),
            .variable(feature: "freeShipping", variable: "threshold"),
        ]
        for source in sources {
            let condition = Condition.predicate(ConditionPredicate(attribute: "a", operator: "equals", valueFrom: source))
            let decoded = try JSONDecoder().decode(ConditionPredicate.self, from: JSONEncoder().encode(condition))
            XCTAssertEqual(decoded.valueFrom, source)
        }
        let variable = VariableCondition(variable: "limit", operator: "lessThan", valueFrom: .attribute("guests"))
        XCTAssertEqual(try JSONDecoder().decode(Condition.self, from: JSONEncoder().encode(variable)), .variable(variable))
    }

    func testReadsAreSafeFromManyThreads() throws {
        let f = createFeaturevisor(FeaturevisorOptions(datafile: try datafile(
            #"[{"attribute":"cartTotal","operator":"greaterThanOrEquals","valueFrom":{"variable":"threshold"}},{"attribute":"country","operator":"notEquals","valueFrom":{"attribute":"billingCountry"}}]"#,
            variables: #"{"threshold":{"type":"integer","defaultValue":4000}}"#
        ), logLevel: .fatal))
        defer { f.close() }
        DispatchQueue.concurrentPerform(iterations: 2_000) { index in
            let total = index % 2 == 0 ? 4000 : 3999
            XCTAssertEqual(
                f.isEnabled("subject", ["cartTotal": .int(total), "country": .string("nl"), "billingCountry": .string("de")]),
                index % 2 == 0
            )
        }
    }
}
