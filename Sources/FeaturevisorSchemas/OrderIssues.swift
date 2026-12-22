import Featurevisor
import Foundation

/// Issues in the order a person reads the form, for an error summary or for focusing the first field
/// with an issue: issues about the whole value first, then by the handle's fields in their order, depth
/// first, rows by index, with a key the schema does not describe after those it does. Give it the handle
/// `withInput` makes for the value, when mutations or a choice bring some of the fields. Issues at one
/// place keep the order they came in. Validation itself promises no order, since each platform walks a
/// value in its own.
public func orderIssues(_ issues: [SchemaIssue], handle: SchemaHandle) -> [SchemaIssue] {
    var names: [ObjectIdentifier: [String]] = [:]
    func namesOf(_ at: SchemaHandle) -> [String] {
        if let known = names[ObjectIdentifier(at)] { return known }
        let found = at.fields.map(\.name)
        names[ObjectIdentifier(at)] = found
        return found
    }
    func rank(_ issue: SchemaIssue) -> [Int] {
        var rank: [Int] = []
        var at: SchemaHandle? = handle
        for step in issue.path {
            switch step {
            case .index(let index):
                rank.append(index)
                at = at?.field(String(index))
            case .key(let key):
                guard let current = at, let position = namesOf(current).firstIndex(where: { JSON.sameText($0, key) }) else {
                    // Past every field the schema describes, and nothing below it is ordered.
                    rank.append(Int.max)
                    at = nil
                    continue
                }
                rank.append(position)
                at = current.fields[position]
            }
        }
        return rank
    }
    let ranked = issues.enumerated().map { (index: $0.offset, issue: $0.element, rank: rank($0.element)) }
    return ranked.sorted { first, second in
        for (one, other) in zip(first.rank, second.rank) where one != other { return one < other }
        // A place before the places inside it, and otherwise the order they came in.
        return first.rank.count != second.rank.count ? first.rank.count < second.rank.count : first.index < second.index
    }.map(\.issue)
}
