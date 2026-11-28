import Foundation

func getParamsForStickyFeaturesSetEvent(
    previousStickyFeatures: StickyFeatures = [:],
    newStickyFeatures: StickyFeatures = [:],
    replace: Bool
) -> [String: AnyValue] {
    let keysBefore = Set(previousStickyFeatures.keys)
    let keysAfter = Set(newStickyFeatures.keys)
    let allKeys = keysBefore.union(keysAfter)

    return [
        "features": .array(allKeys.sorted().map { .string($0) }),
        "replaced": .bool(replace),
    ]
}

func getParamsForStickyVariablesSetEvent(
    previousStickyVariables: StickyVariables = [:],
    newStickyVariables: StickyVariables = [:],
    replace: Bool
) -> [String: AnyValue] {
    let keys = Set(previousStickyVariables.keys).union(newStickyVariables.keys)
    return [
        "variables": .array(keys.sorted().map { .string($0) }),
        "replaced": .bool(replace),
    ]
}

func getParamsForDatafileSetEvent(
    previousInstanceEvaluationDataProvider: InstanceEvaluationDataProvider,
    newInstanceEvaluationDataProvider: InstanceEvaluationDataProvider,
    replace: Bool
) -> [String: AnyValue] {
    let previousRevision = previousInstanceEvaluationDataProvider.getRevision()
    let previousFeatureKeys = Set(previousInstanceEvaluationDataProvider.getFeatureKeys())

    let newRevision = newInstanceEvaluationDataProvider.getRevision()
    let newFeatureKeys = Set(newInstanceEvaluationDataProvider.getFeatureKeys())
    let previousVariableKeys = Set(previousInstanceEvaluationDataProvider.getGlobalVariableKeys())
    let newVariableKeys = Set(newInstanceEvaluationDataProvider.getGlobalVariableKeys())
    let previousSegmentKeys = Set(previousInstanceEvaluationDataProvider.getSegmentKeys())

    if previousFeatureKeys.isEmpty && previousVariableKeys.isEmpty && previousSegmentKeys.isEmpty {
        return [
            "revision": .string(newRevision),
            "previousRevision": .string(previousRevision),
            "revisionChanged": .bool(previousRevision != newRevision),
            "features": .array(newFeatureKeys.sorted().map { .string($0) }),
            "variables": .array(newVariableKeys.sorted().map { .string($0) }),
            "segments": .array(newInstanceEvaluationDataProvider.getSegmentKeys().sorted().map { .string($0) }),
            "replaced": .bool(replace),
        ]
    }

    var changed = previousFeatureKeys.symmetricDifference(newFeatureKeys)
    for key in previousFeatureKeys.intersection(newFeatureKeys) {
        let previousHash = previousInstanceEvaluationDataProvider.getRawFeature(key)?.hash
        let newHash = newInstanceEvaluationDataProvider.getRawFeature(key)?.hash
        if previousHash?.isEmpty != false || newHash?.isEmpty != false || previousHash != newHash {
            changed.insert(key)
        }
    }

    let newSegmentKeys = Set(newInstanceEvaluationDataProvider.getSegmentKeys())
    var changedSegments = previousSegmentKeys.symmetricDifference(newSegmentKeys)
    for key in previousSegmentKeys.intersection(newSegmentKeys) {
        if !newInstanceEvaluationDataProvider.retainsSegment(key),
           previousInstanceEvaluationDataProvider.getRawSegment(key) != newInstanceEvaluationDataProvider.getRawSegment(key) { changedSegments.insert(key) }
    }
    var changedVariables = previousVariableKeys.symmetricDifference(newVariableKeys)
    for key in previousVariableKeys.intersection(newVariableKeys) {
        let previousHash = previousInstanceEvaluationDataProvider.getRawGlobalVariable(key)?.hash
        let newHash = newInstanceEvaluationDataProvider.getRawGlobalVariable(key)?.hash
        if previousHash?.isEmpty != false || newHash?.isEmpty != false || previousHash != newHash {
            changedVariables.insert(key)
        }
    }
    addDatafileDependencyChanges(
        features: &changed,
        variables: &changedVariables,
        changedSegments: changedSegments,
        index: previousInstanceEvaluationDataProvider.getDependencyIndex()
    )
    addDatafileDependencyChanges(
        features: &changed,
        variables: &changedVariables,
        changedSegments: changedSegments,
        index: newInstanceEvaluationDataProvider.deriveDependencyIndex(previous: previousInstanceEvaluationDataProvider)
    )

    return [
        "revision": .string(newRevision),
        "previousRevision": .string(previousRevision),
        "revisionChanged": .bool(previousRevision != newRevision),
        "features": .array(changed.sorted().map { .string($0) }),
        "variables": .array(changedVariables.sorted().map { .string($0) }),
        // The dependency changes add features and variables only, so these are the changed definitions.
        "segments": .array(changedSegments.sorted().map { .string($0) }),
        "replaced": .bool(replace),
    ]
}

/// How deep two context values are compared. A value nested deeper counts as changed.
private let attributeValueDepth = 64

/// The top level keys whose values differ between two contexts, compared by value and sorted.
/// A merge can change only the keys it carries, given as `incoming`, and a replace any key of
/// either context. `.null` is a value, so a key set to null where it was absent has changed.
func getChangedContextKeys(previous: Context, next: Context, incoming: Context?) -> [String] {
    if let incoming {
        return incoming.keys.filter { key in
            guard let before = previous[key], let after = next[key] else { return true }
            return !sameAttributeValue(before, after, depth: 0)
        }.sorted()
    }
    var keys = previous.compactMap { key, before -> String? in
        guard let after = next[key] else { return key }
        return sameAttributeValue(before, after, depth: 0) ? nil : key
    }
    keys += next.keys.filter { previous[$0] == nil }
    return keys.sorted()
}

/// Whether an attribute keeps its value. Numbers compare by numeric value, so `.int(30)` and
/// `.double(30.0)` are the same, objects key by key and arrays item by item.
func sameAttributeValue(_ before: AnyValue, _ after: AnyValue, depth: Int) -> Bool {
    if depth > attributeValueDepth { return false }
    switch (before, after) {
    case let (.int(left), .double(right)), let (.double(right), .int(left)):
        return Double(left) == right
    case let (.array(left), .array(right)):
        return left.count == right.count
            && zip(left, right).allSatisfy { sameAttributeValue($0, $1, depth: depth + 1) }
    case let (.object(left), .object(right)):
        return left.count == right.count && left.allSatisfy { key, value in
            guard let other = right[key] else { return false }
            return sameAttributeValue(value, other, depth: depth + 1)
        }
    default:
        return before == after
    }
}
