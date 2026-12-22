import Featurevisor
@testable import FeaturevisorSchemas
import Foundation
import XCTest

private final class Held: Sendable {
    let value: AnyValue
    init(_ value: AnyValue) { self.value = value }
}

/// What a request can make a validation do, what is kept between calls, and who hears of a change first.
final class LimitsTests: XCTestCase {
    private func value(_ text: String) -> AnyValue {
        try! JSONDecoder().decode(AnyValue.self, from: Data(text.replacingOccurrences(of: "'", with: "\"").utf8))
    }

    private func datafile(_ schemas: String, revision: String = "1") -> String {
        #"{"schemaVersion":"4","revision":""# + revision + #"","segments":{},"variables":{},"#
            + #""features":{"beta":{"key":"beta","bucketBy":"userId","traffic":[{"key":"all","segments":"*","percentage":0,"allocation":[]}]}},"#
            + #""schemas":"# + schemas.replacingOccurrences(of: "'", with: "\"") + "}"
    }

    private func instance(_ schemas: String) -> Featurevisor {
        createFeaturevisor(FeaturevisorOptions(datafile: try! DatafileContent.fromJSON(datafile(schemas)), logLevel: .fatal))
    }

    private let tree = "{'tree':{'hash':'t','type':'object','properties':{'name':{'type':'string'},'children':{'type':'array','items':{'schema':'tree'}}}}}"

    /// Runs on a thread with the stack a secondary thread has.
    private func onSmallThread(_ body: @escaping @Sendable () -> Void) {
        let done = DispatchSemaphore(value: 0)
        let thread = Thread {
            body()
            done.signal()
        }
        thread.stackSize = 512 << 10
        thread.start()
        done.wait()
    }

    private func within(_ seconds: Double, file: StaticString = #filePath, line: UInt = #line, _ body: () -> Void) {
        let start = Date()
        body()
        XCTAssertLessThan(Date().timeIntervalSince(start), seconds, file: file, line: line)
    }

    // MARK: The shared fixture

    func testAnswersTheSharedLimitsInTheTimeATestHas() throws {
        let data = try Data(contentsOf: URL(fileURLWithPath: "conformance/schemas-datafile.json"))
        let limits = try XCTUnwrap(try XCTUnwrap(try JSONDecoder().decode(AnyValue.self, from: data).asObject())["limits"]?.asObject())
        let file = try DatafileContent.fromData(JSONEncoder().encode(try XCTUnwrap(limits["datafile"])))
        let s = Schemas(createFeaturevisor(FeaturevisorOptions(datafile: file, logLevel: .fatal)))
        // An object's fields have no order here, so neither do their issues.
        func texts(_ issues: AnyValue?) throws -> [String] {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            return try (issues?.asArray() ?? []).map { String(decoding: try encoder.encode($0), as: UTF8.self) }.sorted()
        }
        func plain(_ issues: [SchemaIssue]) throws -> [String] {
            try texts(JSONDecoder().decode(AnyValue.self, from: JSONEncoder().encode(issues)))
        }
        func list(_ key: String) -> [[String: AnyValue]] { (limits[key]?.asArray() ?? []).compactMap { $0.asObject() } }
        func path(_ each: [String: AnyValue]) -> String {
            String(repeating: each["repeat"]!.asString()!, count: each["times"]!.asInt()!) + each["last"]!.asString()!
        }
        let start = Date()
        for each in list("values") {
            var value = each["value"]!
            for _ in 0..<each["levels"]!.asInt()! { value = .object([each["under"]!.asString()!: value]) }
            let result = s.validate(each["schema"]!.asString()!, value)
            XCTAssertEqual(try plain(result.issues), try texts(each["issues"]))
        }
        for each in list("names") {
            var read: AnyValue? = s.get(each["schema"]!.asString()!).fromFormData([(path(each), "x")])
            var depth = 0
            while let next = read?.asObject()?[each["under"]!.asString()!] {
                read = next
                depth += 1
            }
            XCTAssertEqual(depth, each["depth"]!.asInt(), "a name of \(each["times"]!) steps")
        }
        for each in list("fields") {
            let view = s.get(each["schema"]!.asString()!).withInput(each["input"]!)
            let result = view.field(path(each)).validate(each["value"]!)
            XCTAssertEqual(try plain(result.issues), try texts(each["issues"]), "a field \(each["times"]!) deep")
            if let dependents = each["dependents"] {
                XCTAssertEqual(view.dependents(path(each)), dependents.asArray()?.compactMap { $0.asString() })
            }
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 20)
    }

    func testAMergeThatKeepsItsRevisionReachesAHandleKeptFromBefore() throws {
        let data = try Data(contentsOf: URL(fileURLWithPath: "conformance/schemas-datafile.json"))
        let merged = try XCTUnwrap(try XCTUnwrap(try JSONDecoder().decode(AnyValue.self, from: data).asObject())["keptRevisionMerged"]?.asObject())
        func datafile(_ key: String) throws -> DatafileContent {
            try DatafileContent.fromData(JSONEncoder().encode(try XCTUnwrap(merged[key])))
        }
        func coded<T: Encodable>(_ value: T) throws -> AnyValue {
            try JSONDecoder().decode(AnyValue.self, from: JSONEncoder().encode(value))
        }
        let f = createFeaturevisor(FeaturevisorOptions(datafile: try datafile("first"), logLevel: .fatal))
        let handle = Schemas(f).get(merged["schema"]!.asString()!)
        func answers(_ when: String) throws {
            let expected = try XCTUnwrap(merged[when]?.asObject())
            for (field, constraints) in expected["constraints"]!.asObject()! {
                XCTAssertEqual(try coded(handle.field(field).constraints), constraints, when)
            }
            for (value, answer) in zip(merged["values"]!.asArray()!, expected["results"]!.asArray()!) {
                let result = handle.validate(value)
                let answer = answer.asObject()!
                XCTAssertEqual(try coded(result.issues), answer["issues"], when)
                if result.issues.isEmpty { XCTAssertEqual(result.value, answer["value"], when) }
            }
        }
        try answers("before")
        _ = f.setDatafile(try datafile("merge"))
        try answers("after")
    }

    func testAListOfChoicesStopsBeingOneWhenAReferencedSchemaStopsBeingAConstant() throws {
        let f = instance("{'g':{'hash':'g1','type':'object','properties':{'pick':{'oneOf':[{'schema':'k'},{'const':'b'}]}}},'k':{'hash':'k1','const':'a'}}")
        let handle = Schemas(f).get("g")
        XCTAssertEqual(handle.validate(.object(["pick": .int(5)])).issues.map(\.code), [.enum])
        _ = f.setDatafile(try DatafileContent.fromJSON(#"{"schemaVersion":"4","revision":"1","segments":{},"features":{},"schemas":{"k":{"hash":"k2","type":"integer"}}}"#))
        XCTAssertEqual(handle.validate(.object(["pick": .int(5)])).issues, [])
    }

    // MARK: Cost

    private let rows = "{'r':{'hash':'r','type':'object','properties':{'rows':{'type':'array','items':{'type':'object','required':['email'],'properties':"
        + "{'email':{'type':'string'},'note':{'type':'string'}}}}}}}"

    func testACheckInCodeBesideManyFailingRowsLooksAtEachIssueOnce() {
        let s = Schemas(instance(rows))
        let handle = s.get("r", options: HandleOptions(refine: [Refinement("free", path: "rows[].email", check: { _, _ in false })]))
        // Every row fails a rule beside the field its check reads.
        let row = AnyValue.object(["email": .string("x"), "note": .int(1)])
        let value = AnyValue.object(["rows": .array((0..<4000).map { _ in row })])
        within(3) { XCTAssertEqual(handle.validate(value).issues.count, 8000) }
    }

    func testBranchesThatLeadToTheSameSchemaTryEachValueOnce() {
        let branch = { (key: String) in "{'type':'object','properties':{'c':{'schema':'n'},'\(key)':{'type':'string'}}}" }
        let s = Schemas(instance("{'n':{'hash':'n','oneOf':[\(branch("a")),\(branch("b"))]}}"))
        var value = AnyValue.object(["a": .int(1), "b": .int(1)])
        for _ in 0..<40 { value = .object(["c": value]) }
        let built = value
        within(3) { XCTAssertEqual(s.validate("n", built).issues.map(\.code), [.oneOf]) }
    }

    func testABranchTriedAgainBesideAnotherValueReadsWhatIsBesideItThere() {
        let limit = "{'lookup':{'table':{'small':1,'large':2}},'key':{'input':'size'}}"
        let branch = "{'type':'array','items':{'type':'string','maxLength':\(limit)}}"
        let list = "{'type':'array','items':{'type':'object','properties':{'size':{'type':'string'},'tags':{'oneOf':[\(branch),{'type':'array','items':{'type':'string'},'minItems':9}]}}}}"
        let s = Schemas(instance("{'rows':{'hash':'r','oneOf':[\(list),{'type':'array','minItems':9,'items':{'type':'string'}}]}}"))
        let tags = AnyValue.array([.string("ab")])
        let row = { (size: String) in AnyValue.object(["size": .string(size), "tags": tags]) }
        XCTAssertEqual(s.validate("rows", .array([row("large"), row("small")])).issues.map(\.code), [.oneOf])
        XCTAssertTrue(s.validate("rows", .array([row("large"), row("large")])).isValid)
    }

    func testANodeKeepsABoundedNumberOfCombinationsAndStillJudgesEach() {
        let names = (0..<9).map { "f\($0)" }
        let properties = names.map { "'\($0)':{'type':'boolean'},'\($0)Why':{'type':'string'}" }.joined(separator: ",")
        let mutations = names.map { "{'key':'\($0)','conditions':{'input':'\($0)','operator':'equals','value':true},'operations':[{'op':'set','path':['required'],'value':['\($0)Why']}]}" }.joined(separator: ",")
        let handle = Schemas(instance("{'form':{'hash':'f','type':'object','properties':{\(properties)},'mutations':[\(mutations)]}}")).get("form")
        for bits in Array(0..<512) + Array(0..<20) {
            var value: [String: AnyValue] = [:]
            for (index, name) in names.enumerated() where bits & (1 << index) != 0 { value[name] = .bool(true) }
            let last = value.keys.sorted().last
            XCTAssertEqual(handle.validate(.object(value)).issues.map(\.field), last.map { ["\($0)Why"] } ?? [])
        }
    }

    func testEveryObjectPastTheHopIsJudgedOnOneThread() {
        let s = Schemas(instance(tree))
        var value = AnyValue.object(["children": .array(Array(repeating: .object(["children": .array([])]), count: 4000))])
        for _ in 1..<16 { value = .object(["children": .array([value])]) }
        let built = value
        // The threads are counted as they end, since the time they take depends on the machine and a sanitizer.
        let ended = DispatchSemaphore(value: 0)
        let observer = NotificationCenter.default.addObserver(forName: .NSThreadWillExit, object: nil, queue: nil) { note in
            if (note.object as? Thread)?.stackSize == 32 << 20 { ended.signal() }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        onSmallThread { XCTAssertTrue(s.validate("tree", built).isValid) }
        XCTAssertEqual(ended.wait(timeout: .now() + 10), .success)
        XCTAssertEqual(ended.wait(timeout: .now() + 0.2), .timedOut)
    }

    func testARecordSavedAHundredLevelsDeepStartsAFormOnASmallThread() {
        let s = Schemas(instance("{'t':{'hash':'t','type':'object','properties':{'name':{'type':'string'},'child':{'schema':'t'},"
            + "'extra':{'type':'string','annotations':{'default':'a'}}}}}"))
        var saved = AnyValue.object(["name": .string("deepest")])
        for _ in 0..<120 { saved = .object(["child": saved]) }
        // Held for good, since letting a value this deep go takes more stack than the small thread has.
        _ = Unmanaged.passRetained(Held(saved))
        let built = saved
        onSmallThread {
            var found = s.get("t").startingValues(built)
            for _ in 0..<120 { found = found?.asObject()?["child"] }
            XCTAssertEqual(found?.asObject()?["extra"], .string("a"))
        }
    }

    func testAValueNestedDeeperThanTheStackIsComparedWithoutIt() {
        let s = Schemas(instance("{'f':{'hash':'f','type':'object','properties':{'name':{'type':'string'}}}}"))
        var value = AnyValue.string("x")
        for _ in 0..<2500 { value = .array([.object(["a": value])]) }
        let built = value
        // Held for good, since letting a value this deep go takes more stack than the small thread has.
        _ = Unmanaged.passRetained(Held(built))
        // An assertion would print the value, which takes the stack this is about.
        onSmallThread { _ = s.get("f").startingValues(.object(["name": built])) }
    }

    func testAFieldsPathAsLongAsARequestLikesHasNoDependentsAndAWideGroupListsEachOnce() {
        let s = Schemas(instance(tree))
        within(1) { XCTAssertEqual(s.get("tree").dependents(String(repeating: "children.0.", count: 4000) + "name"), []) }
        let fields = (0..<600).map { "'f\($0)':{'type':'string'}" }.joined(separator: ",")
        let form = Schemas(instance("{'form':{'hash':'f','type':'object','properties':{'group':{'type':'object','properties':{\(fields)}}}}}"))
        XCTAssertEqual(form.get("form").dependents("group.f0").count, 599)
    }

    // MARK: A view's fields

    func testAModulesContextIsAskedForEveryTime() {
        final class Countries: @unchecked Sendable { var list: [AnyValue] = [.string("nl")] }
        let countries = Countries()
        let f = instance("{'form':{'hash':'f','type':'object','properties':{'a':{'type':'string'},'b':{'type':'string'}},"
            + "'issues':[{'key':'closed','path':'b','message':'Closed','conditions':{'attribute':'countries','operator':'includes','value':'be'}}]}}")
        _ = f.addModule(FeaturevisorModule(name: "country", beforeEvaluation: { options in
            var options = options
            options.dependencies.context["countries"] = .array(countries.list)
            return options
        }))
        let view = Schemas(f).get("form").withInput(value("{'a':'x','b':'x'}"))
        XCTAssertTrue(view.field("b").validate(.string("x")).isValid)
        countries.list.append(.string("be"))
        XCTAssertFalse(view.field("b").validate(.string("x")).isValid)
        countries.list.removeLast()
        XCTAssertTrue(view.field("b").validate(.string("x")).isValid)
    }

    func testAViewsFieldsAnswerForTheirOwnValueAmongTheOthers() {
        let s = Schemas(instance("{'form':{'hash':'f','type':'object','properties':{'a':{'type':'string'},'b':{'type':'string'},'c':{'type':'string','excluded':true}},"
            + "'issues':[{'key':'same','path':'b','message':'Not the same','conditions':{'input':'a','operator':'equals','valueFrom':{'input':'b'}}}]}}"))
        let view = s.get("form").withInput(value("{'a':'x','b':'x','c':'secret'}"))
        XCTAssertFalse(view.field("b").validate(.string("x")).isValid)
        XCTAssertTrue(view.field("b").validate(.string("y")).isValid)
        XCTAssertTrue(view.field("a").validate(.string("y")).isValid)
        XCTAssertFalse(view.field("b").validate(.string("x")).isValid)
    }

    func testAFieldIsOneHandleHoweverItsPathIsWrittenOrWalked() {
        let s = Schemas(instance(tree))
        for handle in [s.get("tree"), s.get("tree").withInput(value("{'children':[{},{}]}"))] {
            let field = handle.field("children.1.name")
            XCTAssertTrue(field === handle.field("children[1].name"))
            XCTAssertTrue(field === handle.field("children").field(1).field("name"))
            XCTAssertTrue(field === handle.field("children.1").fields.first { $0.name == "name" })
            XCTAssertFalse(field === handle.field("children.1").withInput(value("{}")).field("name"))
            XCTAssertEqual(field.path, "children.1.name")
        }
    }

    // MARK: Listeners registered before the schemas instance

    private let form = "{'hash':'one','type':'object','properties':{'vat':{'type':'string'},'admin':{'type':'boolean'}},'required':[],'mutations':["
        + "{'key':'nl','conditions':{'attribute':'country','operator':'equals','value':'nl'},'operations':[{'op':'append','path':['required'],'value':'vat'}]},"
        + "{'key':'beta','conditions':{'feature':'beta'},'operations':[{'op':'set','path':['properties','admin','excluded'],'value':true}]}]}"

    /// What a listener registered ahead of the package's hears from a kept handle, a kept view and `validate`.
    private func heard(_ event: EventName, schema: String? = nil, _ change: (Featurevisor) -> Void) -> (before: [String], after: [String]) {
        final class Said: @unchecked Sendable {
            var say: () -> [String] = { [] }
            var heard: [String] = []
        }
        let said = Said()
        let f = instance("{'form':\(schema ?? form)}")
        f.setContext(["userId": .string("user-1")])
        _ = f.on(event) { _ in said.heard = said.say() }
        let s = Schemas(f)
        let handle = s.get("form")
        let view = handle.withInput(.object([:]))
        said.say = {
            [handle, view].flatMap { [String($0.fieldConstraints["vat"]?.required ?? false), String($0.field("admin").excluded)] }
                + s.validate("form", .object(["admin": .int(1)])).issues.map(\.code.rawValue)
        }
        let before = said.say()
        let version = handle.version
        change(f)
        XCTAssertNotEqual(handle.version, version)
        return (before, said.heard)
    }

    private func said(_ required: Bool, _ excluded: Bool, _ codes: String...) -> [String] {
        [String(required), String(excluded), String(required), String(excluded)] + codes
    }

    func testAListenerRegisteredBeforeReadsAChangeOfTheContext() {
        let result = heard(.contextSet) { $0.setContext(["country": .string("nl")]) }
        XCTAssertEqual(result.before, said(false, false, "type"))
        XCTAssertEqual(result.after, said(true, false, "required", "type"))
    }

    func testAListenerRegisteredBeforeReadsAChangeOfAStickyFeature() {
        let result = heard(.stickyFeaturesSet) { $0.setStickyFeatures(["beta": EvaluatedFeature(enabled: true)]) }
        XCTAssertEqual(result.after, said(false, true))
    }

    func testAListenerRegisteredBeforeReadsANewDatafile() {
        let changed = form.replacingOccurrences(of: "'required':[]", with: "'required':['vat']")
        for (schema, revision) in [(changed.replacingOccurrences(of: "'one'", with: "'two'"), "2"), (changed.replacingOccurrences(of: "'one'", with: "'two'"), "1")] {
            let result = heard(.datafileSet) { $0.setDatafile(json: datafile("{'form':\(schema)}", revision: revision)) }
            XCTAssertEqual(result.after, said(true, false, "required", "type"), revision)
        }
    }
}
