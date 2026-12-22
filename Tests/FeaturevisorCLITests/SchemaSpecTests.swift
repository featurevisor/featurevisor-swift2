import Featurevisor
import XCTest
@testable import FeaturevisorCLI

/// What a schema spec's expected constraints and excluded fields say of the value.
final class SchemaSpecTests: XCTestCase {
    private func run(_ schema: String, _ value: Any, _ expected: [String: Any]) throws -> [String] {
        let datafile = try DatafileContent.fromJSON(#"{"schemaVersion":"4","revision":"1","segments":{},"features":{},"variables":{},"schemas":{"s":"# + schema + "}}")
        var assertion = expected
        assertion["value"] = value
        let result = TestCommand().runSchemaTest(schemaKey: "s", test: ["assertions": [assertion]], options: CLIParser.parse(["test"]),
                                                 datafileCache: [#"[null,null]"#: datafile])
        return result.reports.flatMap(\.messages)
    }

    func testAPathThatNamesNoFieldFails() throws {
        let order = #"{"hash":"o","type":"object","properties":{"name":{"type":"string"},"#
            + #""items":{"type":"array","items":{"type":"object","properties":{"note":{"type":"string"}}}},"#
            + #""labels":{"type":"object","additionalProperties":{"type":"string"}},"extras":{"type":"object","additionalProperties":true}}}"#
        let value: [String: Any] = ["name": "Ada", "extras": ["colour": "red"]]
        for path in [["name"], ["items", 7, "note"], ["labels", "any"], ["extras", "colour"]] as [[Any]] {
            XCTAssertEqual(try run(order, value, ["expectedConstraints": [["path": path, "required": false]]]), [], "\(path)")
        }
        for path in [["nmae"], ["items", 7, "nte"], ["name", 0], ["name", "first"], ["items", "note"], ["extras", "size"]] as [[Any]] {
            let messages = try run(order, value, ["expectedConstraints": [["path": path, "required": false]]])
            XCTAssertEqual(messages.count, 1, "\(path)")
            XCTAssertTrue(messages.first?.hasSuffix(" names no field") ?? false, "\(path) \(messages)")
        }
    }

    func testExcludedFieldsAreFoundInTheRowsOfASchemaThatIsAList() throws {
        let guests = #"{"hash":"g","type":"array","items":{"type":"object","properties":{"kind":{"type":"string"},"age":{"type":"integer","excluded":true}},"#
            + #""mutations":[{"key":"child","conditions":[{"input":"kind","operator":"equals","value":"child"}],"operations":[{"op":"set","path":["properties","age","excluded"],"value":false}]}]}}"#
        XCTAssertEqual(try run(guests, [["kind": "child", "age": 7], ["kind": "adult"]], ["expectedExcluded": [[1, "age"]]]), [])
    }
}
