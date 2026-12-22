import Featurevisor
import FeaturevisorSchemas
import Foundation
import XCTest

/// What is kept of a `oneOf`'s variants goes with the datafile it was made from, though the schema that
/// holds the `oneOf` is as it was.
final class VariantsTests: XCTestCase {
    /// The form stays as it is in every datafile. Only the schemas its branches and fields lead to change.
    private func datafile(_ revision: String, tag: String = "card", least: Int = 4, card: Bool = true) -> String {
        var schemas = [
            #""form":{"hash":"f","type":"object","properties":{"pay":{"oneOf":[{"schema":"card"},{"schema":"bank"}]}}}"#,
            #""bank":{"hash":"b","type":"object","properties":{"kind":{"const":"bank"},"iban":{"type":"string"}},"required":["kind"]}"#,
        ]
        if card {
            schemas.append(#""card":{"hash":"\#(tag)\#(least)","type":"object","properties":{"kind":{"const":"\#(tag)"},"number":{"type":"string","minLength":\#(least)}},"required":["kind","number"]}"#)
        }
        return #"{"schemaVersion":"4","revision":"\#(revision)","segments":{},"features":{},"variables":{},"schemas":{\#(schemas.joined(separator: ","))}}"#
    }

    private func pay(_ kind: String, _ number: String) -> AnyValue {
        .object(["pay": .object(["kind": .string(kind), "number": .string(number)])])
    }

    private func instance() throws -> Featurevisor {
        createFeaturevisor(FeaturevisorOptions(datafile: try DatafileContent.fromJSON(datafile("1")), logLevel: .fatal))
    }

    private func sorted(_ value: AnyValue) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return String(decoding: try! encoder.encode(value), as: UTF8.self)
    }

    /// What one handle, its fields and its views answer for a card of five digits.
    private func answers(_ form: SchemaHandle, _ kind: String) -> [String] {
        let value = pay(kind, "12345")
        let view = form.withInput(value)
        return [
            "\(form.validate(value).isValid)",
            "\(form.field("pay.number").validate(.string("12345")).isValid)",
            "\(view.field("pay.number").validate(.string("12345")).isValid)",
            "\(view.field("pay.number").constraints.minLength ?? 0)",
            "\(view.field("pay").validate(.object(["kind": .string(kind), "number": .string("12345")])).isValid)",
            sorted(form.fromFormData("pay.kind=\(kind)&pay.number=12345")),
        ]
    }

    /// What a handle that has answered nothing yet gives for a datafile, which one that has must give too.
    private func fresh(_ datafile: String, _ kind: String) throws -> [String] {
        let f = createFeaturevisor(FeaturevisorOptions(datafile: try DatafileContent.fromJSON(datafile), logLevel: .fatal))
        return answers(Schemas(f).get("form"), kind)
    }

    func testAReferencedVariantThatChangesIsReadAtOnce() throws {
        let f = try instance()
        let form = Schemas(f).get("form")
        XCTAssertTrue(form.validate(pay("card", "12345")).isValid)
        XCTAssertEqual(answers(form, "card"), try fresh(datafile("1"), "card"))

        // Its fields.
        f.setDatafile(json: datafile("2", least: 6), replace: true)
        XCTAssertFalse(form.validate(pay("card", "12345")).isValid)
        XCTAssertEqual(answers(form, "card"), try fresh(datafile("2", least: 6), "card"))

        // The constant that tells it apart.
        f.setDatafile(json: datafile("3", tag: "credit"), replace: true)
        XCTAssertTrue(form.validate(pay("credit", "12345")).isValid)
        XCTAssertFalse(form.validate(pay("card", "12345")).isValid)
        XCTAssertEqual(answers(form, "credit"), try fresh(datafile("3", tag: "credit"), "credit"))
        XCTAssertEqual(answers(form, "card"), try fresh(datafile("3", tag: "credit"), "card"))
    }

    func testAReferencedVariantThatGoesAwayAndComesBack() throws {
        let f = try instance()
        let form = Schemas(f).get("form")
        XCTAssertEqual(answers(form, "card"), try fresh(datafile("1"), "card"))

        f.setDatafile(json: datafile("2", card: false), replace: true)
        XCTAssertFalse(form.validate(pay("card", "12345")).isValid)
        XCTAssertEqual(answers(form, "card"), try fresh(datafile("2", card: false), "card"))

        f.setDatafile(json: datafile("3", least: 5), replace: true)
        XCTAssertTrue(form.validate(pay("card", "12345")).isValid)
        XCTAssertEqual(answers(form, "card"), try fresh(datafile("3", least: 5), "card"))
    }

    func testThreadsValidateWhileTheDatafileChanges() throws {
        let f = try instance()
        let form = Schemas(f).get("form")
        let wrong = Box<Int>(0)
        let datafiles = [datafile("even", least: 6), datafile("odd")]
        let valid = pay("card", "12345678"), short = pay("card", "1")
        DispatchQueue.concurrentPerform(iterations: 8) { thread in
            for round in 0..<300 {
                if thread == 0 {
                    f.setDatafile(json: datafiles[round % 2], replace: true)
                    continue
                }
                // Right under either datafile.
                let view = form.withInput(valid)
                let right = form.validate(valid).isValid && !form.validate(short).isValid
                    && view.field("pay.number").validate(.string("12345678")).isValid
                    && !view.field("pay.number").validate(.string("1")).isValid
                if !right { wrong.mutate { $0 += 1 } }
            }
        }
        XCTAssertEqual(wrong.value, 0)

        f.setDatafile(json: datafile("last", least: 6), replace: true)
        XCTAssertEqual(answers(form, "card"), try fresh(datafile("last", least: 6), "card"))
    }

    func testVariantsCanBeToldApartBySchemasThatHoldTheirConstants() throws {
        func branch(_ method: String, _ field: String) -> String {
            #"{"type":"object","properties":{"method":\#(method),"\#(field)":{"type":"string"}},"required":["method","\#(field)"]}"#
        }
        let datafile = #"{"schemaVersion":"4","revision":"1","segments":{},"features":{},"variables":{},"schemas":{"#
            + #""order":{"hash":"o","type":"object","properties":{"pay":{"oneOf":["#
            + branch(#"{"schema":"card","messages":{"enum":"Pay by card or bank."}}"#, "token") + ","
            + branch(#"{"schema":"bank"}"#, "iban") + "]}}},"
            + #""card":{"hash":"k1","type":"string","const":"card"},"bank":{"hash":"k2","type":"string","const":"bank","messages":{"required":"Choose."}}}}"#
        let s = Schemas(createFeaturevisor(FeaturevisorOptions(datafile: try DatafileContent.fromJSON(datafile), logLevel: .fatal)))
        func said(_ pay: [String: AnyValue]) -> [String] {
            s.validate("order", AnyValue.object(["pay": .object(pay)])).issues.map { "\($0.field): \($0.message)" }
        }

        XCTAssertEqual(said(["method": .string("card"), "token": .string("t")]), [])
        XCTAssertEqual(said(["method": .string("bank"), "iban": .string("i")]), [])
        XCTAssertEqual(said(["method": .string("bank")]), [#"pay.iban: Value at "pay.iban" is required."#])
        XCTAssertEqual(said(["method": .string("cash")]), ["pay.method: Pay by card or bank."])
        XCTAssertEqual(s.get("order").field("pay.method").options.map(\.value), [.string("card"), .string("bank")])
    }
}
