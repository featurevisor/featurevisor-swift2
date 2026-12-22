import Featurevisor
import FeaturevisorSchemas
import Foundation
import XCTest

/// What forms need of a schemas package, beyond what the shared fixtures say.
final class FormsTests: XCTestCase {
    private func schemas(_ json: String) throws -> Schemas {
        let datafile = #"{"schemaVersion":"4","revision":"1","segments":{},"features":{},"variables":{},"schemas":"# + json + "}"
        return Schemas(createFeaturevisor(FeaturevisorOptions(datafile: try DatafileContent.fromJSON(datafile), logLevel: .fatal)))
    }

    private func value(_ json: String) throws -> AnyValue {
        try JSONDecoder().decode(AnyValue.self, from: Data(json.utf8))
    }

    private let person = #"{"person":{"hash":"p","type":"object","required":["name","email"],"properties":{"name":{"type":"string","trim":true,"minLength":2,"annotations":{"title":"Name"}},"email":{"type":"string","blank":"absent","annotations":{"title":"Email"}},"note":{"type":"string","excluded":true}}}}"#

    func testAnswersWithTheValueAsTheRulesReadIt() throws {
        let s = try schemas(person)
        let given = try value(#"{"name":"  Ada ","email":"a@b.co","note":"x"}"#)
        let result = s.validate("person", given)
        XCTAssertTrue(result.isValid)
        XCTAssertEqual(result.value, try value(#"{"name":"Ada","email":"a@b.co"}"#))
        XCTAssertEqual(try s.parse("person", given), result.value)
        // A blank required field is missing, in the form's words.
        let blank = s.validate("person", try value(#"{"name":"Ada","email":"  "}"#))
        XCTAssertEqual(blank.issues.map(\.message), ["Email is required."])
    }

    func testAFieldWithNoValueIsAbsent() throws {
        let s = try schemas(person)
        let absent: AnyValue? = nil
        XCTAssertEqual(s.get("person").field("email").validate(absent).issues.map(\.code), [.required])
        XCTAssertTrue(s.get("person").field("note").validate(absent).isValid)
    }

    func testTrimsTheWhiteSpaceJavaScriptDoes() throws {
        let s = try schemas(person)
        // U+FEFF and U+00A0 are white space to JavaScript, and U+0085 is not.
        let result = s.validate("person", try value(#"{"name":"﻿ Ada ﻿","email":"a"}"#))
        XCTAssertEqual(result.value?.asObject()?["name"], .string("Ada"))
        let kept = s.validate("person", try value(#"{"name":"\u0085Ada\u0085","email":"a"}"#))
        XCTAssertEqual(kept.value?.asObject()?["name"], .string("\u{85}Ada\u{85}"))
    }

    func testStartingValuesTellNoRecordFromARecordSavedAsNull() throws {
        let s = try schemas(#"{"a":{"hash":"a","type":"object","properties":{"x":{"type":"string","annotations":{"default":"d"}}}}}"#)
        let a = s.get("a")
        XCTAssertEqual(a.startingValues(), try value(#"{"x":"d"}"#))
        XCTAssertEqual(a.startingValues(try value(#"{"x":null}"#)), .object([:]))
        // A record saved as null is no record.
        XCTAssertEqual(a.startingValues(.null), try value(#"{"x":"d"}"#))
    }

    func testOrdersIssuesAsTheFormReads() throws {
        let s = try schemas(#"{"f":{"hash":"f","type":"object","properties":{"b":{"type":"string","minLength":2},"a":{"type":"string","minLength":2},"rows":{"type":"array","items":{"type":"object","properties":{"z":{"type":"integer","minimum":5}}}}},"annotations":{"order":["b","a","rows"]}}}"#)
        let handle = s.get("f")
        let result = handle.validate(try value(#"{"a":"x","b":"y","rows":[{"z":2},{"z":1}],"extra":1}"#))
        XCTAssertEqual(result.issues.count, 5)
        XCTAssertEqual(orderIssues(result.issues.reversed(), handle: handle).map(\.field), ["b", "a", "rows.0.z", "rows.1.z", "extra"])
    }

    func testChoicesWrittenAsConstantsAndNullableListsAreReadByTheirKind() throws {
        let s = try schemas(#"{"form":{"hash":"f","type":"object","properties":{"level":{"oneOf":[{"const":1},{"const":2}]},"extras":{"oneOf":[{"type":"array","items":{"type":"string"}},{"const":null}]},"loop":{"schema":"loop"}}},"loop":{"hash":"l","oneOf":[{"schema":"loop"},{"const":null}]}}"#)
        // Numbers as constants are numbers, a nullable list by its name twice fills both, and a schema that comes back to itself ends.
        XCTAssertEqual(s.get("form").fromFormData("level=2&extras=a&extras=b&loop=1"), try value(#"{"level":2,"extras":["a","b"],"loop":"1"}"#))
    }

    func testHostileSchemasEndInsteadOfOverflowing() throws {
        let s = try schemas(#"{"x":{"hash":"x","oneOf":[{"schema":"x"}]},"t":{"hash":"t","type":"object","properties":{"next":{"oneOf":[{"schema":"t"},{"const":null}]}}}}"#)
        XCTAssertFalse(s.validate("x", .string("a")).isValid)
        _ = s.get("x").withInput(.string("a")).payload
        var deep: AnyValue = .null
        for _ in 0..<300 { deep = .object(["next": deep]) }
        XCTAssertFalse(s.validate("t", deep).isValid)
        _ = s.get("t").field("next.next.next").startingValues()
        _ = s.get("t").withInput(deep).progress
    }

    func testRepeatsAreFoundWhateverTheDepth() throws {
        let s = try schemas(#"{"u":{"hash":"u","type":"array","uniqueItems":true,"items":{}}}"#)
        var deep: AnyValue = .int(1)
        for _ in 0..<5000 { deep = .array([deep]) }
        XCTAssertTrue(s.validate("u", .array([deep, deep])).issues.map(\.code).contains(.uniqueItems))
    }

    func testATreeOfReferencesValidatesOnTheSmallestStackAThreadGets() throws {
        let s = try schemas(#"{"tree":{"hash":"t","type":"object","properties":{"name":{"type":"string","trim":true},"children":{"type":"array","items":{"schema":"tree"}}}}}"#)
        // The 128th reference fails closed, so 127 levels are the deepest a value can nest.
        var deep: AnyValue = .object(["name": .string(" leaf ")])
        for _ in 0..<126 { deep = .object(["name": .string(" a "), "children": .array([deep])]) }
        let tree = deep
        let outcome = Box<SchemaResult?>(nil)
        let done = DispatchSemaphore(value: 0)
        let thread = Thread {
            outcome.mutate { $0 = s.validate("tree", tree) }
            done.signal()
        }
        thread.stackSize = 512 * 1024
        thread.start()
        done.wait()
        XCTAssertEqual(outcome.value?.issues.count, 0)
        XCTAssertEqual(outcome.value?.value?.asObject()?["name"], .string("a"))
    }

    func testTwoBranchesThatAreTheSchemaItselfFailClosedAtOnce() throws {
        let s = try schemas(#"{"x":{"hash":"x","oneOf":[{"schema":"x"},{"schema":"x"}]}}"#)
        XCTAssertEqual(s.validate("x", .string("a")).issues.map(\.code), [.oneOf])
    }

    func testKeysAreTheSameOnlyByTheirScalars() throws {
        let s = try schemas(#"{"k":{"hash":"k","type":"object","properties":{"\u00e9":{"type":"string"}},"required":["\u00e9"],"additionalProperties":false}}"#)
        XCTAssertTrue(s.validate("k", .object(["\u{E9}": .string("x")])).isValid)
        let issues = s.validate("k", .object(["e\u{301}": .string("x")])).issues
        XCTAssertEqual(Set(issues.map(\.code)), [.required, .additionalProperties])
    }
}
