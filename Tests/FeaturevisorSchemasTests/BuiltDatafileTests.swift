import Featurevisor
import FeaturevisorSchemas
import Foundation
import XCTest

/// conformance/schemas-datafile.json: a datafile the CLI built, with conditions
/// as JSON text, against what the JavaScript package answers for it, messages
/// and handle members included.
final class BuiltDatafileTests: XCTestCase {
    private func fixture() throws -> [String: AnyValue] {
        let data = try Data(contentsOf: URL(fileURLWithPath: "conformance/schemas-datafile.json"))
        return try JSONDecoder().decode([String: AnyValue].self, from: data)
    }

    private func instance(_ context: Context) throws -> Featurevisor {
        let datafile = try XCTUnwrap(fixture()["datafile"])
        return createFeaturevisor(FeaturevisorOptions(
            datafile: try DatafileContent.fromData(JSONEncoder().encode(datafile)),
            context: context,
            logLevel: .fatal
        ))
    }

    private func expected() throws -> [String: AnyValue] {
        try fixture()
    }

    func testIsTheVersionThisRunnerKnows() throws {
        let fixture = try fixture()
        XCTAssertEqual(fixture["kind"], .string("featurevisor.schemas-datafile"))
        XCTAssertEqual(fixture["schemaVersion"], .int(1))
    }

    private final class Asked: @unchecked Sendable {
        private let lock = NSLock()
        private var list: [AnyValue] = []
        func add(_ key: String, _ value: AnyValue) {
            lock.lock()
            list.append(.array([.string(key), value]))
            lock.unlock()
        }
        var sorted: [String] {
            lock.lock()
            defer { lock.unlock() }
            return list.map(canonical).sorted()
        }
    }

    /// Issues in the order they came, but for those of an open object's values, which are put in the
    /// order of their keys: a Swift object keeps none, so checks run over its keys in name order.
    private func byOpenKey(_ issues: [AnyValue]) -> [String] {
        func key(_ issue: AnyValue) -> String { issue.asObject()?["params"]?.asObject()?["key"]?.asString() ?? "" }
        return issues.enumerated()
            .sorted { key($0.element) == key($1.element) ? $0.offset < $1.offset : key($0.element) < key($1.element) }
            .map { canonical($0.element) }
    }

    func testAsksChecksAndLookupsAsJavaScriptDoes() throws {
        let checks = try XCTUnwrap(fixture()["checks"]?.asObject())
        let datafile = try DatafileContent.fromData(JSONEncoder().encode(try XCTUnwrap(checks["datafile"])))
        for (index, testCase) in try XCTUnwrap(checks["cases"]?.asArray()).enumerated() {
            let object = try XCTUnwrap(testCase.asObject())
            let asked = Asked()
            func text(_ check: [String: AnyValue], _ name: String) -> String? { check[name]?.asString() }
            func list(_ name: String) -> [[String: AnyValue]] { (object[name]?.asArray() ?? []).compactMap { $0.asObject() } }
            let refine = list("refine").map { check -> Refinement in
                let key = text(check, "key") ?? ""
                let answer: CheckAnswer
                switch check["answer"] {
                case .bool(let pass)?: answer = CheckAnswer(booleanLiteral: pass)
                default: answer = .fail(params: check["answer"]?.asObject()?["params"]?.asObject() ?? [:])
                }
                return .answering(key, path: text(check, "path") ?? "", reads: check["reads"]?.asArray()?.compactMap { $0.asString() } ?? [], message: text(check, "message")) { value, _ in
                    asked.add(key, value)
                    return answer
                }
            }
            let sources = list("optionSources").map { source -> OptionSource in
                let key = text(source, "key") ?? ""
                let reads = source["reads"]?.asArray()?.compactMap { $0.asString() } ?? []
                // One that says nothing of finding only searches.
                guard let answer = source["finds"] else {
                    return OptionSource(key, path: text(source, "path") ?? "", reads: reads, search: { _, _ in [] })
                }
                let finds = answer == .bool(true)
                return OptionSource(key, path: text(source, "path") ?? "", reads: reads, message: text(source, "message"), lookup: { value, _ in
                    asked.add(key, value)
                    return finds ? .object([:]) : nil
                })
            }
            let schemas = Schemas(createFeaturevisor(FeaturevisorOptions(datafile: datafile, logLevel: .fatal)))
            let form = schemas.get(text(object, "schema") ?? "", options: HandleOptions(refine: refine, optionSources: sources))
            var handle = object["input"].map { form.withInput($0) } ?? form
            if let field = text(object, "field") { handle = handle.field(field) }
            let label = "check case \(index): \(canonical(testCase))"
            let issues = try handle.validate(object["value"] ?? .null).issues.map { try json($0) }
            XCTAssertEqual(byOpenKey(issues), byOpenKey(object["issues"]?.asArray() ?? []), label)
            XCTAssertEqual(asked.sorted, (object["asked"]?.asArray() ?? []).map(canonical).sorted(), label)
            XCTAssertEqual(form.reads.sorted(), (object["reads"]?.asArray() ?? []).compactMap { $0.asString() }.sorted(), label)
            for (path, wanted) in object["dependents"]?.asObject() ?? [:] {
                XCTAssertEqual(form.dependents(path), wanted.asArray()?.compactMap { $0.asString() } ?? [], "\(label) dependents of \(path)")
            }
        }
    }

    private final class Told: @unchecked Sendable {
        private let lock = NSLock()
        private var list: [AnyValue] = []
        func add(_ diagnostic: FeaturevisorDiagnostic) {
            guard diagnostic.code.hasPrefix("schema_") else { return }
            lock.lock()
            list.append(.object(["level": .string(String(describing: diagnostic.level)), "code": .string(diagnostic.code), "details": .object(diagnostic.details)]))
            lock.unlock()
        }
        /// What was told since the last call, sorted.
        func take() -> [String] {
            lock.lock()
            defer { lock.unlock() }
            defer { list = [] }
            return list.map(canonical).sorted()
        }
    }

    func testTellsTheSameDiagnosticsAsJavaScript() throws {
        let diagnostics = try XCTUnwrap(expected()["diagnostics"]?.asObject())
        let first = try DatafileContent.fromData(JSONEncoder().encode(try XCTUnwrap(diagnostics["first"])))
        let second = try DatafileContent.fromData(JSONEncoder().encode(try XCTUnwrap(diagnostics["second"])))
        for testCase in try XCTUnwrap(diagnostics["cases"]?.asArray()) {
            let object = try XCTUnwrap(testCase.asObject())
            let told = Told()
            let f = createFeaturevisor(FeaturevisorOptions(
                datafile: first,
                context: diagnostics["context"]?.asObject() ?? [:],
                logLevel: .debug,
                onDiagnostic: { told.add($0) }
            ))
            let schemas = Schemas(f)
            let schema = object["schema"]?.asString() ?? ""
            func wanted(_ name: String) -> [String] { (object[name]?.asArray() ?? []).map(canonical).sorted() }
            func validate() -> (told: [String], issues: [SchemaIssue]) {
                _ = told.take()
                let issues = schemas.validate(schema, object["value"] ?? .null).issues
                return (told.take(), issues)
            }
            let initial = validate()
            XCTAssertEqual(initial.told, wanted("first"), "\(schema), first")
            XCTAssertEqual(try initial.issues.map { canonical(try json($0)) }.sorted(), wanted("issues"), schema)
            XCTAssertEqual(validate().told, wanted("again"), "\(schema), again")
            f.setDatafile(second)
            XCTAssertEqual(validate().told, wanted("renewed"), "\(schema), renewed")
        }
    }

    func testValidatesAsJavaScriptDoes() throws {
        for testCase in try XCTUnwrap(expected()["cases"]?.asArray()) {
            let object = try XCTUnwrap(testCase.asObject())
            let schemas = Schemas(try instance(object["context"]?.asObject() ?? [:]))
            let result = schemas.validate(object["schema"]?.asString() ?? "", object["value"] ?? .null)
            let actual = result.issues.map { issue -> String in
                var plain: [String: AnyValue] = [
                    "message": .string(issue.message),
                    "path": .array(issue.path.map { part in
                        switch part {
                        case .key(let key): return .string(key)
                        case .index(let index): return .int(index)
                        }
                    }),
                    "code": .string(issue.code.rawValue),
                    "params": .object(issue.params),
                    "schema": .string(issue.schema),
                ]
                if let mutation = issue.mutation { plain["mutation"] = .string(mutation) }
                return canonical(.object(plain))
            }.sorted()
            let wanted = (object["issues"]?.asArray() ?? []).map(canonical).sorted()
            XCTAssertEqual(actual, wanted, "\(object["schema"] ?? .null) \(object["value"] ?? .null)")
            // The JSON an issue serialises to is the same, and so is what flattening them gives.
            XCTAssertEqual(try result.issues.map { canonical(try json($0)) }.sorted(), wanted, "\(object["schema"] ?? .null) issue JSON")
            if let flattened = object["flattened"] {
                XCTAssertEqual(canonical(try json(result.flattened)), canonical(flattened), "\(object["schema"] ?? .null) flattened")
            }
        }
    }

    private func json<T: Encodable>(_ value: T) throws -> AnyValue {
        try JSONDecoder().decode(AnyValue.self, from: JSONEncoder().encode(value))
    }

    private func path(_ value: AnyValue?) -> [PathKey] {
        (value?.asArray() ?? []).map { step in step.asString().map { PathKey.key($0) } ?? .index(step.asInt() ?? 0) }
    }

    func testReadsARawBodyAsJavaScriptDoes() throws {
        for testCase in try XCTUnwrap(expected()["forms"]?.asArray()) {
            let object = try XCTUnwrap(testCase.asObject())
            guard let body = object["body"]?.asString() else { continue }
            let schemas = Schemas(try instance([:]))
            let handle = schemas.get(object["schema"]?.asString() ?? "")
            XCTAssertEqual(canonical(handle.fromFormData(body)), canonical(object["value"] ?? .null), "\(body)")
            let pairs = (object["data"]?.asArray() ?? []).map { ($0.asArray()?[0].asString() ?? "", $0.asArray()?[1].asString() ?? "") }
            XCTAssertEqual(canonical(handle.fromFormData(pairs)), canonical(object["value"] ?? .null), "\(body) as pairs")
        }
    }

    func testMergesAServersIssuesAsJavaScriptDoes() throws {
        for testCase in try XCTUnwrap(expected()["merged"]?.asArray()) {
            let object = try XCTUnwrap(testCase.asObject())
            let schemas = Schemas(try instance([:]))
            let handle = schemas.get(object["schema"]?.asString() ?? "")
            let extra = (object["extra"]?.asArray() ?? []).compactMap { $0.asObject() }.map {
                SchemaIssue(path: path($0["path"]), code: IssueCode(rawValue: $0["code"]?.asString() ?? ""), message: $0["message"]?.asString() ?? "")
            }
            let all = extra + handle.validate(object["value"] ?? .null).issues
            let ordered = orderIssues(all, handle: handle)
            let pairs = ordered.map { AnyValue.array([try! json($0.path), .string($0.code.rawValue)]) }
            XCTAssertEqual(canonical(.array(pairs)), canonical(object["ordered"] ?? .null), "\(object["schema"] ?? .null) order")
            XCTAssertEqual(canonical(try json(flattenIssues(ordered))), canonical(object["flattened"] ?? .null), "\(object["schema"] ?? .null) flattened")
        }
    }

    func testJudgesAFieldFarPastTheEndOfAListAlone() throws {
        for testCase in try XCTUnwrap(expected()["farIndexes"]?.asArray()) {
            let object = try XCTUnwrap(testCase.asObject())
            let schemas = Schemas(try instance([:]))
            let view = schemas.get(object["schema"]?.asString() ?? "").withInput(object["input"] ?? .null)
            let start = Date()
            let result = view.field(object["field"]?.asString() ?? "").validate(object["value"] ?? .null)
            XCTAssertLessThan(Date().timeIntervalSince(start), 1)
            let actual = try result.issues.map { canonical(try json($0)) }.sorted()
            XCTAssertEqual(actual, (object["issues"]?.asArray() ?? []).map(canonical).sorted(), "\(object["field"] ?? .null)")
        }
    }

    func testTranslatesTheLastStep() throws {
        for testCase in try XCTUnwrap(expected()["translations"]?.asArray()) {
            let object = try XCTUnwrap(testCase.asObject())
            let datafile = try XCTUnwrap(fixture()["datafile"])
            let f = createFeaturevisor(FeaturevisorOptions(datafile: try DatafileContent.fromData(JSONEncoder().encode(datafile)), logLevel: .fatal))
            let schemas = Schemas(f, options: SchemasOptions(translate: { issue, _ in issue.code == .required ? nil : "\(issue.code.rawValue)|\(issue.message)" }))
            let result = schemas.validate(object["schema"]?.asString() ?? "", object["value"] ?? .null)
            XCTAssertEqual(result.issues.map(\.message), (object["messages"]?.asArray() ?? []).compactMap { $0.asString() })
        }
    }

    func testAHandleKeptFromTheStartReadsEachDatafileSetWithTheSameRevision() throws {
        let updates = try XCTUnwrap(expected()["updates"]?.asArray())
        let first = try XCTUnwrap(updates.first?.asObject())
        let f = createFeaturevisor(FeaturevisorOptions(datafile: try DatafileContent.fromData(JSONEncoder().encode(try XCTUnwrap(first["datafile"]))), logLevel: .fatal))
        let schemas = Schemas(f)
        let handle = schemas.get(first["schema"]?.asString() ?? "")
        for (index, update) in updates.enumerated() {
            let object = try XCTUnwrap(update.asObject())
            if index > 0 { XCTAssertTrue(f.setDatafile(try DatafileContent.fromData(JSONEncoder().encode(try XCTUnwrap(object["datafile"]))))) }
            let result = handle.validate(object["value"] ?? .null)
            XCTAssertEqual(try result.issues.map { canonical(try json($0)) }.sorted(), (object["issues"]?.asArray() ?? []).map(canonical).sorted(), "update \(index)")
        }
    }

    private func schemas(of datafile: AnyValue?, context: Context? = nil) throws -> Schemas {
        Schemas(createFeaturevisor(FeaturevisorOptions(
            datafile: try DatafileContent.fromData(JSONEncoder().encode(try XCTUnwrap(datafile))), context: context ?? [:], logLevel: .fatal
        )))
    }

    private func issuesJSON(_ result: SchemaResult) throws -> [String] {
        try result.issues.map { canonical(try json($0)) }.sorted()
    }

    func testAFieldInAViewRunsTheEntriesAroundIt() throws {
        for testCase in try XCTUnwrap(expected()["viewFields"]?.asArray()) {
            let object = try XCTUnwrap(testCase.asObject())
            let schemas = Schemas(try instance([:]))
            var handle = schemas.get(object["schema"]?.asString() ?? "")
            if let input = object["input"] { handle = handle.withInput(input) }
            let result = handle.field(object["field"]?.asString() ?? "").validate(object["value"])
            XCTAssertEqual(try issuesJSON(result), (object["issues"]?.asArray() ?? []).map(canonical).sorted(), "\(object["field"] ?? .null) \(object["value"] ?? .null)")
        }
    }

    func testReadsFormDataUnderMutations() throws {
        let section = try XCTUnwrap(expected()["formsUnderMutations"]?.asObject())
        for testCase in try XCTUnwrap(section["cases"]?.asArray()) {
            let object = try XCTUnwrap(testCase.asObject())
            let schemas = try schemas(of: section["datafile"])
            let handle = schemas.get(object["schema"]?.asString() ?? "")
            let value = handle.fromFormData(object["body"]?.asString() ?? "", context: object["context"]?.asObject())
            XCTAssertEqual(canonical(value), canonical(object["value"] ?? .null), "\(object["body"] ?? .null) \(object["context"] ?? .null)")
        }
    }

    func testWordsAnOpenObjectsKeysByTheirOwnKey() throws {
        let section = try XCTUnwrap(expected()["openKeys"]?.asObject())
        for testCase in try XCTUnwrap(section["cases"]?.asArray()) {
            let object = try XCTUnwrap(testCase.asObject())
            let schemas = try schemas(of: section["datafile"])
            var handle = schemas.get(object["schema"]?.asString() ?? "")
            if let input = object["input"] { handle = handle.withInput(input) }
            let result: SchemaResult
            if let field = object["field"]?.asString() { result = handle.field(field).validate(object["value"]) } else { result = handle.validate(object["value"] ?? .null) }
            XCTAssertEqual(try issuesJSON(result), (object["issues"]?.asArray() ?? []).map(canonical).sorted(), "\(object["field"] ?? .null) \(object["value"] ?? .null)")
        }
    }

    func testReadsAndDescribesByTheValue() throws {
        let section = try XCTUnwrap(expected()["byValue"]?.asObject())
        for testCase in try XCTUnwrap(section["forms"]?.asArray()) {
            let object = try XCTUnwrap(testCase.asObject())
            let schemas = try schemas(of: section["datafile"])
            var handle = schemas.get(object["schema"]?.asString() ?? "")
            if let input = object["input"] { handle = handle.withInput(input) }
            let value = handle.fromFormData(object["body"]?.asString() ?? "")
            XCTAssertEqual(canonical(value), canonical(object["value"] ?? .null), "\(object["body"] ?? .null)")
            let result = schemas.get(object["schema"]?.asString() ?? "").validate(value)
            XCTAssertEqual(try issuesJSON(result), (object["issues"]?.asArray() ?? []).map(canonical).sorted(), "issues of \(object["body"] ?? .null)")
        }
        for testCase in try XCTUnwrap(section["fields"]?.asArray()) {
            let object = try XCTUnwrap(testCase.asObject())
            let schemas = try schemas(of: section["datafile"], context: object["context"]?.asObject())
            var handle = schemas.get(object["schema"]?.asString() ?? "")
            if let input = object["input"] { handle = handle.withInput(input) }
            let name = object["field"]?.asString() ?? ""
            let field = name.isEmpty ? handle : handle.field(name)
            let label = "\(object["schema"] ?? .null) \(name)"
            XCTAssertEqual(field.path, object["path"]?.asString(), "\(label) path")
            XCTAssertEqual(field.renderAs?.rawValue, object["renderAs"]?.asString(), "\(label) renderAs")
            let constraints: AnyValue = field.renderAs == .object ? .object(field.fieldConstraints.mapValues(Self.constraints)) : Self.constraints(field.constraints)
            XCTAssertEqual(canonical(constraints), canonical(object["constraints"] ?? .null), "\(label) constraints")
            XCTAssertEqual(canonical(.object(field.annotations)), canonical(object["annotations"] ?? .object([:])), "\(label) annotations")
            // A Swift object keeps no order, so fields are read in name order.
            XCTAssertEqual(field.reads.sorted(), (object["reads"]?.asArray() ?? []).compactMap { $0.asString() }.sorted(), "\(label) reads")
            var dependents: [String: AnyValue] = [:]
            for read in field.reads { dependents[read] = .array(field.dependents(read).sorted().map { .string($0) }) }
            let wanted = (object["dependents"]?.asObject() ?? [:]).mapValues { AnyValue.array(($0.asArray() ?? []).compactMap { $0.asString() }.sorted().map { .string($0) }) }
            XCTAssertEqual(canonical(.object(dependents)), canonical(.object(wanted)), "\(label) dependents")
            XCTAssertEqual(
                canonical(.object(["required": .array(field.progress.required.map { .string($0) }), "missing": .array(field.progress.missing.map { .string($0) })])),
                canonical(object["progress"] ?? .null), "\(label) progress")
            if let value = object["value"] {
                XCTAssertEqual(try issuesJSON(field.validate(value)), (object["issues"]?.asArray() ?? []).map(canonical).sorted(), "\(label) issues")
            }
        }
        for testCase in try XCTUnwrap(section["dependents"]?.asArray()) {
            let object = try XCTUnwrap(testCase.asObject())
            let schemas = try schemas(of: section["datafile"])
            let path = object["path"]?.asString() ?? ""
            let wanted = (object["dependents"]?.asArray() ?? []).compactMap { $0.asString() }.sorted()
            XCTAssertEqual(schemas.get(object["schema"]?.asString() ?? "").dependents(path).sorted(), wanted, "\(object["schema"] ?? .null) \(path) dependents")
        }
        for testCase in try XCTUnwrap(section["starts"]?.asArray()) {
            let object = try XCTUnwrap(testCase.asObject())
            let schemas = try schemas(of: section["datafile"])
            let actual = schemas.get(object["schema"]?.asString() ?? "").startingValues(object["saved"])
            XCTAssertEqual(canonical(actual ?? .null), canonical(object["startingValues"] ?? .null), "\(object["saved"] ?? .null)")
        }
    }

    func testAVersionFollowsADatafileThatKeepsItsRevision() throws {
        let section = try XCTUnwrap(expected()["keptRevision"]?.asObject())
        let steps = try XCTUnwrap(section["steps"]?.asArray())
        let first = try XCTUnwrap(steps.first?.asObject())
        let f = createFeaturevisor(FeaturevisorOptions(
            datafile: try DatafileContent.fromData(JSONEncoder().encode(try XCTUnwrap(first["datafile"]))),
            context: section["context"]?.asObject() ?? [:], logLevel: .fatal))
        let handle = Schemas(f).get(section["schema"]?.asString() ?? "")
        var before = handle.version
        for (index, step) in steps.enumerated() {
            let object = try XCTUnwrap(step.asObject())
            if index > 0 { XCTAssertTrue(f.setDatafile(try DatafileContent.fromData(JSONEncoder().encode(try XCTUnwrap(object["datafile"]))))) }
            XCTAssertEqual(handle.version != before, object["versionChanged"] == .bool(true), "step \(index) version")
            before = handle.version
            XCTAssertEqual(canonical(.object(handle.fieldConstraints.mapValues(Self.constraints))), canonical(object["constraints"] ?? .null), "step \(index) constraints")
            XCTAssertEqual(try issuesJSON(handle.validate(section["value"] ?? .null)), (object["issues"]?.asArray() ?? []).map(canonical).sorted(), "step \(index) issues")
        }
    }

    func testNamesTheCodesAndKindsTheFixtureNames() throws {
        let codes = try XCTUnwrap(expected()["codes"]?.asObject())
        XCTAssertEqual(IssueCode.all.map(\.rawValue).sorted(), (codes["issues"]?.asArray() ?? []).compactMap { $0.asString() }.sorted())
        XCTAssertEqual(RenderAs.all.map(\.rawValue).sorted(), (codes["renderAs"]?.asArray() ?? []).compactMap { $0.asString() }.sorted())
    }

    private func json(_ text: String) throws -> AnyValue {
        try JSONDecoder().decode(AnyValue.self, from: Data(text.utf8))
    }

    func testDescribesFieldsAsJavaScriptDoes() throws {
        let members = try XCTUnwrap(expected()["members"]?.asObject())
        let schemas = Schemas(try instance([:]))
        let signUp = schemas.get("signUp")
        let business = signUp.withInput(try json(#"{"accountType":"business"}"#))
        let bank = schemas.get("payment").withInput(try json(#"{"method":"bank","amount":5000,"cardToken":"a"}"#))
        let moving = schemas.get("household").withInput(try json(#"{"moving":true}"#))
        let membership = schemas.get("membership").withInput(try json(#"""
        {"accountType":"personal","companyName":"Acme","nickname":"","seats":null,"password":"","billing":{"city":5},"guests":[{"email":" "}]}
        """#))
        let memberBusiness = schemas.get("membership").withInput(try json(#"""
        {"accountType":"business","companyName":" Acme ","nickname":"  ","billing":{"country":"nl"},"guests":[{"email":" "}]}
        """#))
        let booking = schemas.get("booking")
        let bookingStreet = booking.withInput(try json(#"{"street":"Markt","guests":[{"idType":"passport"},{}]}"#))
        let order = schemas.get("order")
        let dutchOrder = order.withInput(try json(#"{"country":"nl","payment":"giftCard"}"#), context: ["country": .string("nl"), "depositLimit": .int(500)])
        let handles: [String: SchemaHandle] = [
            "signUp": signUp, "accountType": signUp.field("accountType"), "displayName": signUp.field("displayName"),
            "taxId": signUp.field("taxId"), "businessTaxId": business.field("taxId"), "business": business,
            "newsletter": signUp.field("newsletter"), "businessNewsletter": business.field("newsletter"),
            "checkout": schemas.get("checkout"), "register": schemas.get("register"), "profile": schemas.get("profile"),
            "delivery": schemas.get("delivery"),
            "deliveryExpress": schemas.get("delivery").withInput(try json(#"{"country":"nl","express":true}"#)),
            "payment": schemas.get("payment"), "paymentIban": schemas.get("payment").field("iban"), "paymentBank": bank,
            "paymentBankMethod": bank.field("method"), "household": schemas.get("household"),
            "householdHoliday": schemas.get("household").field("holiday"), "householdMoving": moving,
            "membership": membership, "membershipCompany": membership.field("companyName"), "membershipBusiness": memberBusiness,
            "membershipBusinessCompany": memberBusiness.field("companyName"), "membershipGuest": memberBusiness.field("guests.0"),
            "booking": booking, "bookingCheckIn": booking.field("checkIn"), "bookingStreet": bookingStreet,
            "bookingStreetCity": bookingStreet.field("city"), "bookingStreetGuest": bookingStreet.field("guests.0"),
            "subscription": schemas.get("subscription"), "subscriptionReader": schemas.get("subscription").field("readers[]"),
            "subscriptionNotify": schemas.get("subscription").field("notify"),
            "order": order, "dutchOrder": dutchOrder, "dutchOrderKind": dutchOrder.field("documentKind"),
            "membershipBusinessBilling": memberBusiness.field("billing").withInput(try json(#"{"country":"nl","city":5}"#)),
            "membershipBilling": schemas.get("membership").field("billing").withInput(try json(#"{"city":5}"#)),
            "orderInNl": Schemas(try instance(["country": .string("nl")])).get("order"),
        ]
        XCTAssertEqual(handles.count, members.count, "the fixture describes as many handles as the test builds")
        for (name, handle) in handles {
            let wanted = try XCTUnwrap(members[name]?.asObject(), name)
            XCTAssertEqual(handle.path, wanted["path"]?.asString(), name)
            let keys = (wanted["fieldKeys"]?.asArray() ?? []).compactMap { $0.asString() }
            // Fields an order leaves out come in name order by code point, in every SDK.
            XCTAssertEqual(handle.fields.map(\.name), keys, "\(name) fieldKeys")
            XCTAssertEqual(handle.renderAs?.rawValue, wanted["renderAs"]?.asString(), "\(name) renderAs")
            XCTAssertEqual(handle.reads, (wanted["reads"]?.asArray() ?? []).compactMap { $0.asString() }, "\(name) reads")
            XCTAssertEqual(canonical(.object(handle.annotations)), canonical(wanted["annotations"] ?? .object([:])), "\(name) annotations")
            let constraints: AnyValue
            let options: AnyValue
            if handle.renderAs == .object {
                constraints = .object(handle.fieldConstraints.mapValues(Self.constraints))
                options = .object(handle.fieldOptions.mapValues { .array($0.map { .object($0.fields) }) })
            } else {
                constraints = Self.constraints(handle.constraints)
                options = .array(handle.options.map { .object($0.fields) })
            }
            XCTAssertEqual(canonical(constraints), canonical(wanted["constraints"] ?? .null), "\(name) constraints")
            XCTAssertEqual(canonical(options), canonical(wanted["options"] ?? .null), "\(name) options")
            XCTAssertEqual(handle.hash.map { AnyValue.string($0) }, wanted["hash"], "\(name) hash")
            var dependents: [String: AnyValue] = [:]
            for read in handle.reads { dependents[read] = .array(handle.dependents(read).sorted().map { .string($0) }) }
            let wantedDependents = (wanted["dependents"]?.asObject() ?? [:]).mapValues { list in
                AnyValue.array((list.asArray() ?? []).compactMap { $0.asString() }.sorted().map { .string($0) })
            }
            XCTAssertEqual(canonical(.object(dependents)), canonical(.object(wantedDependents)), "\(name) dependents")
            // Compared in order, which every SDK keeps without the order a datafile was written in.
            XCTAssertEqual(
                canonical(.object(["required": .array(handle.progress.required.map { .string($0) }), "missing": .array(handle.progress.missing.map { .string($0) })])),
                canonical(wanted["progress"] ?? .null), "\(name) progress"
            )
            XCTAssertEqual(handle.excluded, wanted["excluded"]?.asBool(), "\(name) excluded")
            // Nothing is `null` in a fixture, which JSON has no other way to write.
            XCTAssertEqual(canonical(handle.startingValues() ?? .null), canonical(wanted["startingValues"] ?? .null), "\(name) starting values")
            XCTAssertEqual(canonical(handle.payload ?? .null), canonical(wanted["payload"] ?? .null), "\(name) payload")
        }
    }

    func testReadsFieldPathsAsJavaScriptDoes() throws {
        let schemas = Schemas(try instance([:]))
        for testCase in try XCTUnwrap(expected()["paths"]?.asArray()) {
            let object = try XCTUnwrap(testCase.asObject())
            let field = schemas.get(object["schema"]?.asString() ?? "").field(object["field"]?.asString() ?? "")
            XCTAssertEqual(field.path, object["path"]?.asString(), "\(object["field"] ?? .null)")
            XCTAssertEqual(field.name, object["name"]?.asString(), "\(object["field"] ?? .null)")
        }
    }

    func testStartsAsJavaScriptDoes() throws {
        for testCase in try XCTUnwrap(expected()["starts"]?.asArray()) {
            let object = try XCTUnwrap(testCase.asObject())
            let schemas = Schemas(try instance([:]))
            let saved = object["saved"]
            let actual = schemas.get(object["schema"]?.asString() ?? "").startingValues(saved, context: object["context"]?.asObject())
            XCTAssertEqual(canonical(actual ?? .null), canonical(object["startingValues"] ?? .null), "\(object["schema"] ?? .null) \(saved ?? .null)")
        }
    }

    func testReadsFormDataAsJavaScriptDoes() throws {
        for testCase in try XCTUnwrap(expected()["forms"]?.asArray()) {
            let object = try XCTUnwrap(testCase.asObject())
            let schemas = Schemas(try instance([:]))
            let data = (object["data"]?.asArray() ?? []).map { pair -> URLQueryItem in
                let pair = pair.asArray() ?? []
                return URLQueryItem(name: pair[0].asString() ?? "", value: pair[1].asString())
            }
            let actual = schemas.get(object["schema"]?.asString() ?? "").fromFormData(data)
            XCTAssertEqual(canonical(actual), canonical(object["value"] ?? .null), "\(object["schema"] ?? .null) \(object["data"] ?? .null)")
        }
    }

    private static func constraints(_ constraints: FieldConstraints) -> AnyValue {
        var map: [String: AnyValue] = [:]
        if constraints.required { map["required"] = .bool(true) }
        if let value = constraints.minLength { map["minLength"] = .int(value) }
        if let value = constraints.maxLength { map["maxLength"] = .int(value) }
        if let value = constraints.min { map["min"] = .double(value) }
        if let value = constraints.max { map["max"] = .double(value) }
        if let value = constraints.step { map["step"] = .double(value) }
        if constraints.multiple { map["multiple"] = .bool(true) }
        if let value = constraints.minItems { map["minItems"] = .int(value) }
        if let value = constraints.maxItems { map["maxItems"] = .int(value) }
        return .object(map)
    }
}
