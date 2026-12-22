# Featurevisor Swift SDK <!-- omit in toc -->

The Featurevisor Swift SDK evaluates flags, variations and variables in Swift applications, from a datafile it holds in memory.

## Table of contents <!-- omit in toc -->

- [Install](#install)
- [Create an instance](#create-an-instance)
  - [Concurrency](#concurrency)
- [Context](#context)
- [Check a flag](#check-a-flag)
- [Get a variation](#get-a-variation)
- [Get a variable](#get-a-variable)
  - [Typed methods](#typed-methods)
  - [Composed variables](#composed-variables)
- [Default values](#default-values)
- [Evaluate everything at once](#evaluate-everything-at-once)
  - [Hand results from server to client](#hand-results-from-server-to-client)
- [Sticky values](#sticky-values)
- [Update the datafile](#update-the-datafile)
  - [Merge or replace](#merge-or-replace)
  - [Refresh on an interval](#refresh-on-an-interval)
- [Child instances](#child-instances)
- [Events](#events)
  - [`datafile_set`](#datafile_set)
  - [`context_set`](#context_set)
  - [`sticky_features_set`](#sticky_features_set)
  - [`sticky_variables_set`](#sticky_variables_set)
  - [`error`](#error)
- [Diagnostics](#diagnostics)
  - [Evaluation errors](#evaluation-errors)
- [Evaluation details](#evaluation-details)
  - [Evaluation reasons](#evaluation-reasons)
- [Modules](#modules)
  - [Dependency evaluations](#dependency-evaluations)
  - [Register a module](#register-a-module)
  - [Read the datafile from a module](#read-the-datafile-from-a-module)
- [Schemas](#schemas)
  - [Create a schemas instance](#create-a-schemas-instance)
  - [Validate a value](#validate-a-value)
  - [Read the issues](#read-the-issues)
  - [Get a handle](#get-a-handle)
  - [Read constraints and choices](#read-constraints-and-choices)
  - [Read annotations](#read-annotations)
  - [Start a form](#start-a-form)
  - [Follow the values typed so far](#follow-the-values-typed-so-far)
  - [Leave out what does not apply](#leave-out-what-does-not-apply)
  - [Show what is left](#show-what-is-left)
  - [Validate again at the right time](#validate-again-at-the-right-time)
  - [Choose the messages](#choose-the-messages)
  - [Check in code](#check-in-code)
  - [Options from your application](#options-from-your-application)
  - [Read form data](#read-form-data)
  - [Validate on the server](#validate-on-the-server)
  - [Listen for changes](#listen-for-changes)
  - [Values in other shapes](#values-in-other-shapes)
  - [Patterns](#patterns)
- [Close](#close)
- [OpenFeature](#openfeature)
- [CLI usage](#cli-usage)
  - [Test](#test)
  - [Benchmark](#benchmark)
  - [Assess distribution](#assess-distribution)
- [GitHub repositories](#github-repositories)
- [Development of this package](#development-of-this-package)
  - [Running tests](#running-tests)
- [License](#license)

<!-- FEATUREVISOR_DOCS_BEGIN -->

## Install

Add the package with Swift Package Manager:

```swift
.package(url: "https://github.com/featurevisor/featurevisor-swift2.git", from: "4.4.0")
```

Then add the product to your target:

```swift
.product(name: "Featurevisor", package: "featurevisor-swift2")
```

The SDK needs Swift 6.1 or later, which Xcode 16.3 and later include, and supports iOS 15, macOS 12, tvOS 15 and watchOS 8 or newer. Upgrading an existing application? Follow the [Swift migration guide](https://featurevisor.com/docs/migrations/v4/swift/).

## Create an instance

Fetch a [datafile](https://featurevisor.com/docs/building-datafiles/) and create an instance with it:

```swift
import Foundation
import Featurevisor

let datafileURL = URL(string: "https://cdn.example.com/featurevisor-all.json")!
let initializationTask = Task {
    let (data, response) = try await URLSession.shared.data(from: datafileURL)
    guard let response = response as? HTTPURLResponse,
          (200..<300).contains(response.statusCode) else {
        throw URLError(.badServerResponse)
    }
    let datafileContent = try DatafileContent.fromData(data)
    try Task.checkCancellation()

    return createFeaturevisor(
        FeaturevisorOptions(datafile: datafileContent)
    )
}

let f = try await initializationTask.value
defer { f.close() }

print(f.isEnabled("checkout", ["userId": .string("user-4")]))
```

This example closes the instance after one evaluation. In an application, keep it until shutdown. Await the task from your application's lifecycle and handle loading errors there, and keep its handle if loading may need to be cancelled with `initializationTask.cancel()`.

Every option is optional, so an instance can start without a datafile and [receive one later](#update-the-datafile). `FeaturevisorOptions` takes them in this order:

| Option                              | Sets                             |
| ----------------------------------- | -------------------------------- |
| `datafile`                          | The datafile to evaluate         |
| `context`                           | The [instance context](#context) |
| `logLevel`, `onDiagnostic`          | [Diagnostics](#diagnostics)      |
| `stickyFeatures`, `stickyVariables` | [Sticky values](#sticky-values)  |
| `modules`                           | [Modules](#modules)              |

Create one instance and reuse it. On a server that handles many users, give each request a [child instance](#child-instances). See the [SwiftUI example application](https://github.com/featurevisor/featurevisor-example-ios) for an application that fetches a datafile and evaluates a flag, a variation and a variable.

### Concurrency

`Featurevisor`, its children and the OpenFeature provider are safe to use from concurrent callers. A package evaluation's scope is the exception: its conditions answer in one dependency session, so call it only from the body it is passed to, one call at a time. It is not `Sendable`, so the Swift 6 language mode keeps it out of other tasks. Module, diagnostic and event callbacks are `@Sendable`, so synchronize any mutable state they capture. Callbacks can call the instance again.

## Context

Context is a dictionary of [attribute](https://featurevisor.com/docs/attributes/) values. The instance keeps a context of its own, and each evaluation can add to it.

Set it when creating the instance:

```swift
let f = createFeaturevisor(
    FeaturevisorOptions(
        datafile: datafileContent,
        context: ["country": .string("nl")]
    )
)
```

Add to it later with `setContext`, or replace it with `replace: true`:

```swift
f.setContext(["userId": .string("user-4")])

f.setContext(
    [
        "userId": .string("user-2"),
        "country": .string("nl"),
    ],
    replace: true
)
```

Context passed to an evaluation is merged over the instance context for that call only:

```swift
let context: Context = [
    "userId": .string("user-4"),
    "country": .string("nl"),
]

f.isEnabled("checkout", context)
```

`getContext()` returns the instance context, and `getContext(["country": .string("de")])` shows it merged with extra values without storing them.

Date conditions take [portable timestamp strings](https://featurevisor.com/docs/operators/#timestamps) with a time and an explicit time zone, not Foundation `Date` values. `before` and `after` are strict, and false for a value that is not a valid timestamp.

## Check a flag

`isEnabled` reads a [flag](https://featurevisor.com/docs/flags/). Dutch users have the new `checkout`:

```swift
let context: Context = [
    "userId": .string("user-4"),
    "country": .string("nl"),
]

if f.isEnabled("checkout", context) {
    // show the new checkout
}
```

## Get a variation

`getVariation` returns the [variation](https://featurevisor.com/docs/variations/) of a feature, or `nil` if the feature is disabled or has none:

```swift
if f.getVariation("pricing", context) == "treatment" {
    // show the new pricing
}
```

For `user-4` it returns `"control"`, and for `user-2` it returns `"treatment"`.

## Get a variable

`getVariable` reads a [feature variable](https://featurevisor.com/docs/variables/#feature-variables) with a feature key and a variable key. For `user-4`, the `netherlands` rule sets the buy button's label to `"Nu kopen"`:

```swift
let label = f.getVariable("buyButton", "label", context)
```

With one key, the same method reads a [global variable](https://featurevisor.com/docs/variables/#global-variables). `supportEmail` returns `"support-nl@example.com"` for `user-4`:

```swift
let email = f.getVariable("supportEmail", context)
```

A value is an `AnyValue`, such as `.string("Nu kopen")`.

### Typed methods

Each typed method returns `nil` when the value has another type, and never parses a string. `getVariableInteger` returns `nil` for the string `"1"`, and `getVariableBoolean` returns `nil` for `"true"`.

| Method               | Returns               |
| -------------------- | --------------------- |
| `getVariableBoolean` | `Bool?`               |
| `getVariableString`  | `String?`             |
| `getVariableInteger` | `Int?`                |
| `getVariableDouble`  | `Double?`             |
| `getVariableArray`   | `[AnyValue]?`         |
| `getVariableObject`  | `[String: AnyValue]?` |
| `getVariableJSON`    | `AnyValue?`           |

Each reads a global variable with one key too:

```swift
let settings = f.getVariableObject("checkoutSettings", context)
// ["currency": .string("EUR"), "paymentMethods": .array([.string("card")])]
```

### Composed variables

Read a [composed global variable](https://featurevisor.com/docs/variables/#compose-values) like any other global variable. For a string `compose` alias, choose the getter for the source's type, such as `getVariableString` for an alias of `supportEmail`. It returns what the source's own getter returns, including decoded JSON and `nil`.

A composition is evaluated in this order:

1. A sticky value for the whole variable, which skips everything after it.
2. Root `conditions`. When they miss, no source is read and no override runs. The result is `disabledValue` when supplied, otherwise `nil`, with reason `.conditionsUnmet`.
3. The sources, with their own sticky values, the context and modules taking part as usual.
4. The [overrides](https://featurevisor.com/docs/variables/#override-composed-values), which run as they do for any global variable.

Compositions have no `defaultValue` or `useDefaultWhenDisabled`. With no override match, the reason is `.variableComposed`, and a match reports `.variableOverrideRule`, with `variableOverridePaths` listing every override that changed the value. Cycles, and chains of more than 256 dependencies, fail the whole evaluation.

Each step down a chain also checks the thread's remaining stack, so a chain too deep for the current thread fails with reason `.error` rather than crashing the app. Dispatch and Swift concurrency threads have 512 KB, enough for about 33 steps in a release build and fewer in a debug build, and lint warns about chains deeper than 32.

## Default values

Pass `defaultVariationValue` or `defaultVariableValue` in `OverrideOptions` for when an evaluation produces no value, such as a feature missing from the datafile:

```swift
let label = f.getVariable(
    "buyButton",
    "label",
    context,
    OverrideOptions(defaultVariableValue: .string("Buy"))
)
```

A default counts as given whenever it is set, so `.string("")`, `.int(0)`, `.bool(false)` and `.null` are all valid defaults. A failed evaluation answers the default too, whatever failed: a [module](#modules)'s `beforeEvaluation` or `afterEvaluation`, the evaluation itself, such as a bucket key hook that throws, or a dependency it reads, such as a cycle. A global variable's included. The detailed evaluation carries the default with reason `.error`, so the getter, the detailed evaluation and observers agree. Without a default, a failed read is `nil`. A failed flag is `false`. A dependency never gets the caller's default.

## Evaluate everything at once

`getFeatureEvaluations` evaluates every loaded feature, or only the keys you pass:

```swift
let evaluations = f.getFeatureEvaluations(context, ["checkout", "pricing", "buyButton"])
// checkout:  enabled
// pricing:   enabled, variation "control"
// buyButton: enabled, variation "treatment", variables ["label": "Nu kopen"]
```

`getVariableEvaluations` does the same for global variables:

```swift
let variables = f.getVariableEvaluations(context, ["supportEmail", "checkoutSettings"])
```

Leave out the keys to evaluate them all. To see what is loaded without evaluating anything:

- `getFeatureKeys()` lists every feature in the datafile, enabled or not.
- `getVariableKeys()` lists global variables, and `getVariableKeys("buyButton")` lists that feature's variables.
- `hasVariations("pricing")` is `true` when a feature has variations, and `false` for an unknown feature.

### Hand results from server to client

Both results encode to the JSON shape [sticky values](#sticky-values) take. A server can evaluate once per request and pass the results to its client, so the first render matches what the server saw. The JavaScript SDK's [sticky values](https://featurevisor.com/docs/sdks/javascript/#hand-results-from-server-to-client) read them in a browser.

## Sticky values

Sticky values take precedence over the datafile. Use them to keep a user's result fixed, to answer before a datafile has loaded, or in unit tests:

```swift
let f = createFeaturevisor(
    FeaturevisorOptions(
        stickyFeatures: [
            "checkout": EvaluatedFeature(enabled: true),
            "pricing": EvaluatedFeature(enabled: true, variation: "treatment"),
        ],
        stickyVariables: ["supportEmail": .string("support@example.com")]
    )
)
```

A sticky feature can also set `variables`. Change sticky values later with `setStickyFeatures` and `setStickyVariables`. Both merge by default, and replace the whole dictionary with `replace: true`:

```swift
f.setStickyFeatures(["checkout": EvaluatedFeature(enabled: false)], replace: true)
```

## Update the datafile

`setDatafile` gives the instance a newer datafile, decoded or as JSON text:

```swift
let accepted = f.setDatafile(datafileContent)
f.setDatafile(json: jsonString)
```

It returns `true` when the datafile is accepted, even if nothing changed, and `false` when it is rejected or the instance is closed. A rejected datafile leaves the previous one in place and is reported through [diagnostics](#diagnostics).

### Merge or replace

By default, the new datafile is merged into the current one:

- Its features, segments and global variables replace those with the same keys.
- Definitions it does not contain are kept.
- Its `revision` and `schemaVersion` are taken.

Pass `replace: true` to replace the current datafile entirely. Do this when refreshing a complete datafile, so definitions removed from it do not linger:

```swift
f.setDatafile(datafileContent, replace: true)
```

Merging is what lets one instance hold datafiles for several [targets](https://featurevisor.com/docs/targets/), loaded as each part of the application needs them. See [Loading datafiles on demand](https://featurevisor.com/docs/use-cases/on-demand-datafiles/).

### Refresh on an interval

The SDK starts no timer of its own. Keep one refresh task per instance, which waits five minutes after each attempt, so slow requests cannot overlap:

```swift
let refreshTask = Task {
    while !Task.isCancelled {
        do {
            let (data, response) = try await URLSession.shared.data(from: datafileURL)
            guard let response = response as? HTTPURLResponse,
                  (200..<300).contains(response.statusCode) else {
                throw URLError(.badServerResponse)
            }
            let datafile = try DatafileContent.fromData(data)
            try Task.checkCancellation()
            f.setDatafile(datafile, replace: true)
        } catch {
            if Task.isCancelled { return }
            print("Could not refresh datafile: \(error)")
        }

        do {
            try await Task.sleep(nanoseconds: 5 * 60 * 1_000_000_000)
        } catch {
            return
        }
    }
}
```

A failed fetch keeps the previous datafile. Before closing the instance, cancel the task and await it with `refreshTask.cancel()` and `await refreshTask.value`. Each accepted update emits [`datafile_set`](#datafile-set).

## Child instances

A server handles many users at once, so give each request a child with its own context:

```swift
let child = f.spawn([
    "userId": .string("user-4"),
    "country": .string("nl"),
])

child.isEnabled("checkout")
```

- The child copies the parent's context keys when it is spawned, and its own values win. Keys the parent adds later still reach it.
- Sticky values are not inherited. Pass them in `SpawnOptions` when the child needs some.
- A child has the parent's evaluation methods, plus `getContext`, `setContext`, `setStickyFeatures`, `setStickyVariables`, `on` and `close`.
- `close()` removes the child's listeners, including the ones it registered on its parent.

## Events

`on` subscribes to an event and returns a function that unsubscribes, safe to call more than once. The callback receives an `EventPayload`, whose `params` hold the details.

### `datafile_set`

Emitted for every accepted datafile:

```swift
let unsubscribe = f.on(.datafileSet) { payload in
    // payload.params["revision"], ["previousRevision"], ["revisionChanged"], ["replaced"],
    // ["features"], ["variables"] and ["segments"]
    // evaluate the listed features and variables again
}

unsubscribe()
```

`replaced` says whether the datafile replaced the previous one or merged into it. `features` and `variables` list the keys whose results may have changed: those added, updated or removed, and those that depend on them through conditions, segments and composition sources, however indirectly. Evaluate those again and you have everything that changed.

`segments` lists the segments whose definitions were added, changed or, on a replace, removed. If a new datafile has the `netherlands` segment take Belgium too, `segments` is `["netherlands"]`, and `features` and `variables` include `checkout` and `supportEmail`, whose conditions read it. The first datafile lists every feature, global variable and segment. `sections` lists the changed entries of each [datafile section](#read-the-datafile-from-a-module), such as `schemas`.

### `context_set`

Emitted by `setContext` as `.contextSet`:

```swift
f.on(.contextSet) { payload in
    // payload.params["context"] is the new instance context
    // payload.params["keys"] lists the top level keys whose values changed
}
```

`keys` compares values, so a key set again to the value it already holds is not listed. Starting from the instance context `["userId": "user-4", "country": "nl"]`:

```swift
f.setContext([
    "country": .string("de"),
])
// keys: ["country"]

f.setContext([
    "country": .string("de"),
    "plan": .string("paid"),
])
// keys: ["plan"]

f.setContext([
    "userId": .string("user-4"),
    "country": .string("de"),
], replace: true)
// keys: ["plan"]
```

A replace also lists the keys it removed, as `plan` above. Objects and arrays compare item by item, and numbers by value, so `.int(30)` and `.double(30)` are the same. `keys` is sorted.

### `sticky_features_set`

Emitted by `setStickyFeatures` as `.stickyFeaturesSet`, with `features`, every feature that had a sticky value before the call or has one after it, and `replaced`.

### `sticky_variables_set`

Emitted by `setStickyVariables` as `.stickyVariablesSet`, with `variables` and `replaced`.

### `error`

Emitted for every diagnostic at `.error`, with the `diagnostic`.

## Diagnostics

The SDK reports what happens during evaluation as diagnostics, at one of five levels: `.fatal`, `.error`, `.warn`, `.info` and `.debug`. By default, those at `.info` and above go to the console with a `[Featurevisor]` prefix.

`.debug` shows how each value was evaluated, which helps when a result surprises you. Set the level when creating the instance, or later with `setLogLevel`. To send diagnostics somewhere other than the console, pass a handler:

```swift
let f = createFeaturevisor(
    FeaturevisorOptions(
        logLevel: .warn,
        onDiagnostic: { diagnostic in
            // send diagnostic.level, code, message and details to your observability system
        }
    )
)

f.setLogLevel(.debug)
```

The Swift SDK does not report `condition_read_missing`, the optional `.debug` diagnostic for a comparison that [reads its other side](https://featurevisor.com/docs/conditions/#compare-with-another-value) and finds nothing on one side.

Every diagnostic has a `level`, a `code`, a `message` and a `details` dictionary. Values about an evaluation, such as `featureKey`, `variableKey`, `reason` and `evaluation`, are in `details`. `module`, `moduleName` and `originalError` say where an error came from, when known.

### Evaluation errors

`conditions_parse_error` is an `.error` diagnostic for malformed stringified conditions. It fires once per selector per datafile load, on first read for v4 datafiles and during `setDatafile` for v3 datafiles. Its `details` contain `conditions` with the raw string, `entityType` and `entityKey`.

Replacing an entity, either in a full replacement or a partial merge, allows its diagnostic to fire again. Retained entities do not repeat it.

The whole malformed selector evaluates to `false`, even under `not`, while other entities keep working and `setDatafile` returns `true` for an otherwise valid datafile. A malformed root gate is unmet and reports `.conditionsUnmet`.

A comparison written wrongly, which lint refuses and Core never writes, does not match and never fails the evaluation: the next rule is tried, and `not` around it matches. Examples are a comparison with no `operator` or one that is not text, a feature leaf whose `enabled` is not true or false or whose `variation` is not text, a group whose value is not a list, a fraction in a variable's path, and a read of a variable that does not exist, which reports `variable_not_found`. A variable path left as text, which no build writes, still fails the evaluation.

`condition_unsupported` is a `.warn` diagnostic for conditions written for a newer release than the SDK, such as an operator or a `valueFrom` source it does not know. Its `details` contain `entityType`, `entityKey`, `construct`, naming what the SDK did not know, and the datafile's `featurevisorVersion`. It fires once per definition and datafile, and a package's conditions, such as a schema's, report it too, once for each entry, set of readers and construct. The SDK remembers up to 1,000 of these reports and then starts over, so a construct can report once more after that, but never on every call. The whole conditions block that holds the construct evaluates to `false`, even under `not`, as a parse failure does, and a datafile holding it still decodes. Upgrade the SDK, or keep the construct out of the datafile with [`engines`](https://featurevisor.com/docs/targets/#applications-on-older-sdks) on its target.

Dependency cycles fail the whole evaluation with reason `.error`. SDK evaluation errors return the ordinary `false` or `nil` result, and other entities keep working.

## Evaluation details

The `evaluate` methods return how a value was reached, not only the value:

```swift
f.evaluateFlag("checkout", context: context)
f.evaluateVariation("pricing", context: context)
f.evaluateVariable("buyButton", "label", context: context)
f.evaluateVariable("supportEmail", context: context)
```

For `user-4`, `evaluateFlag` returns an `Evaluation` with these fields set:

| Field         | Value               |
| ------------- | ------------------- |
| `type`        | `.flag`             |
| `key`         | `"checkout"`        |
| `featureKey`  | `"checkout"`        |
| `reason`      | `.rule`             |
| `bucketKey`   | `"user-4.checkout"` |
| `bucketValue` | `89312`             |
| `ruleKey`     | `"netherlands"`     |
| `enabled`     | `true`              |

Every evaluation has a type, a `key` and a reason. `key` names the datafile entry it read: the feature's key, or the one a module's `beforeEvaluation` redirected to, a global variable's own key, or a package entry's key. The others are `nil` unless they apply:

- `featureKey`, `nil` for global variables and package evaluations
- `bucketKey` and `bucketValue`, from 0 to 100,000, and the `ruleKey` that matched
- `enabled`, `variation` and `variationValue`
- `variableKey`, `variableValue`, `variableSchema` and the `globalVariable` definition
- `variableOverrideKey` and `variableOverrideIndex` when a keyed override matched, and `variableOverridePath` for a nested one
- `variableOverridePaths`, every override path matched in order, for [accumulating overrides](https://featurevisor.com/docs/mutations/#accumulate-overrides). The singular fields describe the last match
- `conditions` when a [root gate](https://featurevisor.com/docs/conditions/) stopped the evaluation
- `error` when evaluation failed
- `entry` and `details` for a package's evaluation, such as a [schema](#schemas) validation's, whose type is `.entry`: the package's type and the entry's key, and the package's answer. `typeName` names every evaluation's type as JavaScript does, `flag`, `variation`, `variable` or a package's own, and JSON writes it as `type`

### Evaluation reasons

[Test specs](https://featurevisor.com/docs/testing/) can assert them, written as JSON writes them, which is each case's raw value.

| Reason                       | Meaning                                                                          |
| ---------------------------- | -------------------------------------------------------------------------------- |
| `.featureNotFound`           | The feature is not in the datafile                                               |
| `.disabled`                  | The feature is disabled                                                          |
| `.noVariations`              | A variation was requested from a feature without variations                      |
| `.variationDisabled`         | A disabled feature returned its `disabledVariationValue`                         |
| `.variableNotFound`          | The feature variable or global variable is not in the datafile                   |
| `.variableDefault`           | The variable returned its default value                                          |
| `.variableComposed`          | A global variable read its composition sources with no override match            |
| `.variableDisabled`          | A disabled feature returned the variable's disabled value                        |
| `.variableOverrideVariation` | A feature variable override matched inside a variation                           |
| `.variableOverrideRule`      | A feature variable override or global variable override matched                  |
| `.conditionsUnmet`           | Root conditions did not match. See `conditions`                                  |
| `.noMatch`                   | No rule, allocation or variation matched, or the bucket fell outside the rollout |
| `.forced`                    | A `force` entry supplied the result                                              |
| `.sticky`                    | A sticky value supplied the result                                               |
| `.rule`                      | A matching rule supplied the result                                              |
| `.allocated`                 | Bucketing allocated the result                                                   |
| `.error`                     | Evaluation failed. See `error`                                                   |

A package's evaluation has its own reasons as `.package` with their text, such as a schema validation's `.package("valid")`, `.package("invalid")` and `.package("schema_not_found")`, and `.error` as every type has it. A package's answer that names one of the SDK's own reasons, and `EvaluationReason(rawValue:)` for any text, give the SDK's own case, so a `switch` matches it, and text that names none of them is a package's. Reasons compare by their text, so `.package("rule")` you build yourself equals `.rule`, but a `switch` or `if case .rule` does not match it, so build reasons from text with `EvaluationReason(rawValue:)`.

## Modules

A module hooks into evaluation. It can change the context before an evaluation, change the result after it, or decide how users are bucketed. Pass the closures you need to `FeaturevisorModule`:

```swift
let audit = FeaturevisorModule(
    name: "audit",
    setup: { api in
        print("Ready for revision \(api.getRevision())")
    },
    beforeEvaluation: { options in
        // options.type, featureKey, variableKey and dependencies.context
        var updated = options
        updated.dependencies.context["plan"] = .string("paid")
        return updated
    },
    // between 0 and 100,000
    bucketValue: { options in
        options.bucketValue
    },
    afterEvaluation: { evaluation, _ in evaluation },
    observeEvaluation: { evaluation, options in
        // options.source is .application, .dependency or .bulk
        print(evaluation.typeName, evaluation.key ?? "", options.source)
    },
    close: {
        // clean up when the instance closes
    }
)
```

`beforeEvaluation` and `afterEvaluation` run for flags, variations and both kinds of variable, every module in registration order, and `globalVariable` on the options says which kind a variable is. `afterEvaluation` runs only for an evaluation that completes, so one that failed skips it. Either may throw, which fails the evaluation with reason `.error` and one `evaluation_error`. The call's default value still applies to it. When a `beforeEvaluation` throws, none of its phase's changes apply, so the failed evaluation is named as asked. `bucketKey` and `bucketValue` may throw too, which fails the evaluation while evaluating: it skips `afterEvaluation`, reports one `evaluation_error` even for a variation or a variable, which read their flag first, and keeps the call's default value. A module without evaluation closures, such as a package's, costs evaluations nothing.

A module changes the options or the evaluation by returning them. What it gets is its own copy, its context included, so a change it does not return reaches no one, and the other evaluations of a call never see it. A new `Evaluation` it returns without a `featureKey`, a global variable's `variableKey` or a package's `entry` gets the one that was evaluated, so its `key` stays.

They run for a package's evaluations too, such as a [schema](#schemas) validation, with type `.entry` and `entry` naming the schema, its `type` `schema` and its `key`, instead of a `featureKey`, so context `beforeEvaluation` adds reaches the schema's conditions too, and the evaluation's `typeName` is `schema`. A module that changes every evaluation in `afterEvaluation` changes the validation's answer too, so check `type` before changing one.

`observeEvaluation` sees every evaluation the caller gets, errors included, once each, after `afterEvaluation` and once the evaluation's dependency session has ended. It gets the evaluation as a value, the caller's own, so changing its copy changes nothing for anyone else. An error it throws is reported once per module and datafile as `module_observer_error`, at `.error`, while the modules after it still observe. `options.source` is `.application` for a getter, a child's or a package's method, `.dependency` for an evaluation another one asked for, observed before the one that asked, and `.bulk` for the reads `getFeatureEvaluations` and `getVariableEvaluations` make. A getter an observer or a module calls meanwhile, or another thread's, is its own read. `options.context` is the context after every `beforeEvaluation`. A dependency that failed is not observed, since its failure reaches the evaluation that asked for it.

The before evaluation and after evaluation phases each use the module membership at the start of that phase, and the bucket key and bucket value phases each use their own. The observe phase reads the membership when it starts too, so a module removed during `afterEvaluation` does not observe that evaluation. Adding or removing a module during a phase does not change the iteration already in progress.

### Dependency evaluations

[Conditions](https://featurevisor.com/docs/conditions/) and [composition members](https://featurevisor.com/docs/variables/#compose-values) are evaluated through modules too. Their options carry `dependencyOf`, naming the requesting evaluation, and `dependencyPurpose`, `"condition"` for an eligibility check and `"composition"` for a consumed member value. Direct calls have neither.

When tracking consumed evaluations, skip eligibility checks, not every read with `dependencyOf`, since a variation read through a composition can be an experiment exposure. Within one call, repeated reads with the same inputs and purpose are memoized, so callbacks can run fewer times than there are reads. Return the same result for the same input during one evaluation, and pass values that change through the context.

### Register a module

Pass modules when creating the instance, or add them later:

```swift
let f = createFeaturevisor(
    FeaturevisorOptions(modules: [audit])
)

let remove = f.addModule(tracking)

// later
remove?()
f.removeModule("audit")
```

`addModule` returns `nil` for a module whose name is already registered, which reports `duplicate_module`.

### Read the datafile from a module

A package, such as [schemas](#schemas), reads the datafile through the `FeaturevisorModuleApi` `setup` receives:

- `getGeneration()` counts what evaluations read: the number grows with every new datafile, context, sticky value and module, before any listener hears of the change. A package that keeps what it worked out keeps this number beside it, and works it out again once the number is another.
- `getEntry(section, key)` returns an entry of a section, a top level key besides Featurevisor's own whose value is an object, such as `schemas`, and `getEntryKeys(section)` lists a section's keys.
- `matchConditions(_:context:options:)` answers the package's own conditions with the instance's engine, segments and feature leaves included. `MatchConditionsOptions.readers` answer leaves only the package knows, such as `input`. [`valueFrom`](https://featurevisor.com/docs/conditions/#compare-with-another-value) reads either side from them, `{ "input": "email" }`, or from the context and variables as any comparison does, so an attribute compares with a field, and a field with a global variable. A condition that cannot be answered does not match and reports `condition_match_error` or `evaluation_error`, and one the SDK does not know reports `condition_unsupported`.
- `evaluate(PackageEvaluationRequest(type:key:context:)) { scope in ... }` answers for the package's own entry as a getter evaluates a flag. Every module's `beforeEvaluation` runs first, with type `.entry` and `entry` naming the package's type and key, and the conditions the closure answers with `try scope.matchConditions(_:readers:)` read the context the modules leave, in one dependency session. The closure returns `PackageAnswer(reason:details:)`, and the evaluation built from it goes through `afterEvaluation` and is observed. Build the package's result from the evaluation that comes back. An error thrown in `beforeEvaluation`, in the closure or in `afterEvaluation`, or a condition that cannot be answered, such as a dependency cycle, answers `.error` with one `evaluation_error`, and `afterEvaluation` never sees it. Once a condition has failed, every later one throws the same error, so the closure cannot answer in part. A closure that answers `error` fails as one that throws, so throw the error instead.
- `read(PackageEvaluationRequest(type:key:context:)) { scope in ... }` reads the entry the same way without answering for it, such as for a field's description, and returns the closure's result as it is. No `afterEvaluation` runs, nothing is observed, and a condition that cannot be answered fails only itself. It was named `evaluate` before.
- `scope.read(_:)`, in either closure, gives what a condition's `valueFrom` reads, in the same session: `{ "attribute": "country" }`, `{ "variable": "limit", "path": ["max"] }` or `{ "feature": "checkout", "variable": "limits", "path": ["rows"] }`. A read with no value gives `nil`, which differs from a JSON `null`. A read that cannot be answered, such as a dependency cycle, fails the whole of `evaluate`, as a condition does, and only itself in `read`, with `evaluation_error`.

Feature and variable leaves reach modules as dependencies, with `dependencyOf.type` `.entry` and `dependencyOf.entry` naming the package's entry. The API holds the instance weakly, so keep the instance for as long as a module uses it.

## Schemas

Schemas validate data against the [schemas](https://featurevisor.com/docs/schemas/#validate-application-data) your datafiles deliver, with the instance you already have, and the same rules, messages and conditions as `@featurevisor/schemas` in JavaScript.

Schemas are experimental, so their API may change in a minor release, as in JavaScript. [What stays the same](https://featurevisor.com/docs/schemas/#what-stays-the-same) lists what only a major release changes.

The examples validate `signUp` as [Test the rules](https://featurevisor.com/docs/schemas/mutations/#test-the-rules) shows it whole. It words a few issues itself and gives no field a title. Where an example reads annotations or choices, it adds those of [Schema annotations](https://featurevisor.com/docs/schemas/annotations/), and says so.

JavaScript also has `formAction`, which answers a form posted to a server action, and generated types per schema. Neither has a counterpart in this SDK. Where this SDK has a convenience JavaScript lacks, such as `CheckInfo.read(_:)`, `SchemaIssue.field` and `SchemaResult.flattened`, the section says so.

### Create a schemas instance

The schemas package is the `FeaturevisorSchemas` library product of this package, released with the same version:

```swift
.product(name: "FeaturevisorSchemas", package: "featurevisor-swift2")
```

Create it from the SDK instance. Call it `s`, as the SDK instance is `f`:

```swift
import Featurevisor
import FeaturevisorSchemas

let s = Schemas(f)
```

It holds no copy of the schemas. Every call reads the datafile `f` has now, so a [new datafile](#update-the-datafile) applies at the next validation. Validate once `f` has its datafile, as you would evaluate flags. Compiled schemas are kept until a datafile changes them. `Schemas` and its handles are safe to share between threads and tasks.

### Validate a value

```swift
struct SignUp: Codable {
    var email: String
    var confirmEmail: String
    var displayName: String
    var country: String?
    var accountType: String
}

let value = SignUp(
    email: "user-1@example.com",
    confirmEmail: "user-1@example.com",
    displayName: "A",
    country: "nl",
    accountType: "personal"
)

let result = s.validate("signUp", value)

if !result.isValid {
    // show result.issues beside the form's fields
} else {
    // send or store result.value
}
```

- `s.validate(key, value, context:)` returns a `SchemaResult` with its `issues`. It never coerces, fills defaults or strips keys the schema allows.
- The rules [read what people enter](https://featurevisor.com/docs/schemas/#read-what-people-enter) first, so an empty field counts as missing. `result.value` is the value as they read it, without what the schema [leaves out](#leave-out-what-does-not-apply) and with text trimmed. A value they read as it is comes back as it was given, and the one given never changes. Where there are issues, it is the one given.
- A value is an `AnyValue`, or anything `Encodable`, such as a `Codable` struct, whose optional properties left `nil` count as absent.
- `s.isValid(key, value)` returns a boolean, where you need no value back.
- `s.parse(key, value)` returns that same value, as an `AnyValue`, or throws a `SchemaError`, for a server or a script that wants a value or a stop. To get a struct, pass the type: `try s.parse("signUp", request, as: SignUp.self)` validates, then decodes the value the rules read, never the one given, into any `Decodable`. It throws the `SchemaError`, or a `DecodingError` when the value does not fit the type.
- `isValid` and `parse` have `async` overloads that wait for [checks in code](#check-in-code), as the asynchronous `validate` does. The synchronous ones report a check that answers later as `refineError`.
- A `SchemaResult` encodes as JSON the way Standard Schema writes it: `{"value": ...}` when it passes and `{"issues": [...]}` when it does not, so `JSONEncoder().encode(result)` is a response body.
- `context` is merged over the instance's, for the [conditions](https://featurevisor.com/docs/schemas/mutations/#read-the-context) a schema's rules read.
- A validation runs as the schema's own evaluation, so a [module](#modules)'s `beforeEvaluation` sees it, with `.entry` naming the schema, and context the module adds reaches every condition, as it does for flags. `afterEvaluation` and `observeEvaluation` see it too, with reason `.package("valid")`, `.package("invalid")` or `.package("schema_not_found")`, and `details` with `valid`, the schema's `hash` and each issue's `path`, `code` and `mutation`, never a value or a message. The result follows what comes back: `valid` passes the value, and `.error`, or `invalid` with no issues, fails it closed with one `refineError` at the root, worded through your translate like any other issue. A mutation whose condition cannot be answered, such as one reading a dependency cycle, fails the value closed. Checks in code run after the evaluation.
- `s.keys` lists the schemas the datafile has, in name order, and `s.has(key)` says whether it has one.

A key the datafile does not have [fails closed](#when-validation-fails-closed): every value fails, with one `schemaNotFound` issue, and a `schema_not_found` [diagnostic](#diagnostics) at `.warn`, once until the next datafile. A target that forgot to deliver a schema is noticed rather than letting everything through.

A `SchemaError` has the schema's key in `schema`, its `issues` and `flattened`, the issues by field, so one handler answers every bad request, as [Validate on the server](#validate-on-the-server) shows.

### Read the issues

Every `SchemaIssue` has a `message`, a `path` of object keys and array indices, the `code` of the rule that failed, its `params` and the `schema` validated. As JSON it is:

```json
{
  "message": "Use at least 2 characters",
  "path": ["displayName"],
  "code": "minLength",
  "params": { "minLength": 2, "length": 1 },
  "schema": "signUp"
}
```

Validation reports every issue it finds, so a form can mark every field at once. This message is the schema's own, from its [messages](https://featurevisor.com/docs/schemas/#word-the-issues). An issue the schema does not word has a default message in English. It names the path and what it found, such as `Value at "displayName" must be at most 40 characters long (got 41).`, or the field's [title](https://featurevisor.com/docs/schemas/annotations/#title-the-fields) where it has one, `Display name must be at most 40 characters long.`, with the title in `params["title"]` too. An issue about a list's item without a title of its own takes its list's, in the default wording and in `params["title"]`. An issue whose rule a [mutation](https://featurevisor.com/docs/schemas/mutations/) set names that in `mutation`. `issue.field` is the path as a name with dots, such as `items.0.name`, which is this SDK's convenience.

| Code                                   | Raised when                                                                          | Params                                                                                                           |
| -------------------------------------- | ------------------------------------------------------------------------------------ | ---------------------------------------------------------------------------------------------------------------- |
| `type`                                 | The value has another type                                                           | `type`, `received`                                                                                               |
| `const`, `enum`                        | The value is not one allowed                                                         | `const`, or `options` and `titles`, or `optionSource`                                                            |
| `minimum`, `maximum`                   | A number is out of range                                                             | The limit and `value`                                                                                            |
| `exclusiveMinimum`, `exclusiveMaximum` | A number is at or past a limit it must stay within                                   | The limit and `value`                                                                                            |
| `multipleOf`                           | An integer is not a whole multiple                                                   | `multipleOf` and `value`                                                                                         |
| `minLength`, `maxLength`               | A string is too short or too long                                                    | The limit and `length`                                                                                           |
| `pattern`, `format`                    | A string has the wrong shape                                                         | `pattern` or `format`                                                                                            |
| `minItems`, `maxItems`                 | An array has too few or too many items                                               | The limit and `count`                                                                                            |
| `uniqueItems`                          | An array repeats an item                                                             | `index` of the first repeat                                                                                      |
| `required`, `additionalProperties`     | A key is missing, or there is one it does not allow                                  | `key`, and `dependentOn`, the key that [brings it](https://featurevisor.com/docs/schemas/#require-keys-together) |
| `oneOf`                                | No branch matches, or more than one does                                             | `matches`                                                                                                        |
| `refine`                               | An `issues` entry matches, or a [check in code](#check-in-code) fails                | `refine`, the entry's key, and the entry's own `params`                                                          |
| `refineError`                          | A check in code throws, a limit has no value, or the schema itself cannot be applied | `refine`, for a check in code                                                                                    |
| `schemaNotFound`                       | The datafile has no such schema or field                                             | `schema`, and `field`                                                                                            |

`IssueCode` has a static constant for each, such as `.minLength`, and `IssueCode.all` lists them. A code of your own, such as `"taken"`, is a string literal.

A `required` issue's path is the missing key's, and an `additionalProperties` issue's is the extra key's, so a form shows both beside the field they are about.

`result.flattened` groups the messages by field, in the shape of Zod's `flattenError`, for showing them without a form library. `flattenIssues(issues)` does the same for any list, such as the package's issues with your own:

```swift
result.flattened
// formErrors: []
// fieldErrors: ["displayName": ["Use at least 2 characters"]]
```

Issues, `FlattenedIssues`, `FieldConstraints`, `SchemaOption` and `SchemaProgress` are `Encodable` with the JavaScript package's names, so a JSON error body is what a JavaScript client reads: `{"formErrors": [...], "fieldErrors": {...}}`, and an issue as `message`, `path`, `code`, `params` and `schema`, with `mutation` when a mutation set the rule. Constraints write `required`, `minLength`, `maxLength`, `min`, `max`, `step` and `multiple`, and leave out what is unset.

```swift
let body = try JSONEncoder().encode(result.flattened)
```

Validation promises no order. `orderIssues(_:handle:)` sorts issues as people read the form, by a handle's fields in their [order](#read-annotations), for a summary at the top or for focusing the first field with one:

```swift
let issues = orderIssues(result.issues, handle: s.get("signUp"))

focus(issues.first?.field)
```

Give it the handle `withInput` makes for the value when mutations or a choice bring some of the fields. Both take any list of `SchemaIssue`, so one your server answers with under a code of its own goes beside its field like the rest:

```swift
let taken = SchemaIssue(path: [.key("email")], code: "taken", message: "That email is registered")

let all = flattenIssues(orderIssues(result.issues + [taken], handle: s.get("signUp")))
```

### Get a handle

A handle is one schema as a value your code holds: it validates, and describes the schema's fields, constraints, choices and annotations for a form. `s.get("signUp")` gives one:

```swift
let signUp = s.get("signUp")
```

A handle is stable, and reads the current datafile whenever it is used, so keep one for the life of the application. `s.get` makes a new handle when it is given options, so a handle per request works but gives up what a handle keeps.

| Member                                  | What it is                                                                                                                |
| --------------------------------------- | ------------------------------------------------------------------------------------------------------------------------- |
| `validate`, `isValid`, `parse`          | As on `s`, without the key                                                                                                |
| `field(_:)`                             | The handle of one field, such as `field("displayName")`                                                                   |
| `fields`                                | An object's fields' handles, in [order](#read-annotations), each with its `name`                                          |
| `constraints`, `fieldConstraints`       | HTML validation attributes, `fieldConstraints` by field path on an object, [below](#read-constraints-and-choices)         |
| `options`, `fieldOptions`, `option(_:)` | Its choices, `fieldOptions` by field path on an object, and one choice by value                                           |
| `renderAs`                              | What its rules say the field renders as, such as `.select`                                                                |
| `annotations`                           | Its [annotations](#read-annotations)                                                                                      |
| `startingValues(_:context:)`            | The values [a form starts with](#start-a-form)                                                                            |
| `fromFormData(_:)`                      | A value read from [form data](#read-form-data)                                                                            |
| `withInput(_:context:)`                 | The same handle with an [input](#follow-the-values-typed-so-far)                                                          |
| `excluded`                              | Whether the field [does not apply](#leave-out-what-does-not-apply) now                                                    |
| `payload`                               | With an input, that input [as the rules read it](#leave-out-what-does-not-apply)                                          |
| `progress`                              | The fields required now, and those [without a value](#show-what-is-left)                                                  |
| `reads`                                 | The fields its rules and checks in code read                                                                              |
| `dependents(_:)`                        | The fields to [validate again](#validate-again-at-the-right-time) when one changes                                        |
| `version`                               | Text that changes when the same value could [validate otherwise](#validate-again-at-the-right-time)                       |
| `hash`                                  | Text the build writes, which changes with the schema or what its conditions read                                          |
| `subscribe(_:)`                         | A call when `version` [changes](#listen-for-changes)                                                                      |
| `key`, `path`, `name`                   | The schema's key, and the field's path and own name                                                                       |

`field` takes a field name as form libraries write it: `address.city`, `items.0.name` or `items[0].name`, and `items[].name` for every item alike. It follows references, and goes into a nullable object and the [branches one field tells apart](https://featurevisor.com/docs/schemas/#tell-objects-apart). It stops at any other `oneOf`. A key a path would read otherwise, such as one with a dot or a bracket, an empty one, `*`, or digits that read as an index, is written quoted in brackets as JSON quotes text, `labels["member.joined"]`, everywhere a path is written: an issue's field, the keys of `flattenIssues`, `reads`, `dependents`, `progress`, a handle's `path` and the keys of `fieldConstraints`. `field` reads such a path back, with an escaped quote or a `]` inside the quotes too, and `field(_:)` of an `Int` gives a row of a list. A field's handle reports issues with paths relative to the field, and a path the schema lacks fails closed with `schemaNotFound` and its `field`, and reports no `schema_not_found` diagnostic, since the schema itself is there.

Form libraries validate an empty field by passing nothing, and a field's handle reads `nil` as a missing field. `signUp.field("taxId").validate(nil as AnyValue?)` passes, and `signUp.field("displayName").validate(nil as AnyValue?)` reports `required`, since `signUp` requires a display name. JSON `null` is a value, which a field that takes it accepts. A key a schema's `required` lists counts as required whether or not `properties` lists it, as `constraints.required` and `required` issues both say, and `required` applies to an object with no `properties` at all.

Before the datafile has arrived, or when its target does not deliver the schema, `hash` is `nil`, so a form can wait for it.

### Read constraints and choices

`constraints` are named after HTML attributes:

```swift
signUp.fieldConstraints
// address.country, address.street, address.postcode, address.city: required
// email: required
// confirmEmail: required
// displayName: required, minLength 2, maxLength 40
// password: minLength 8
// country: required
// accountType: required
// taxId: none
// referredBy: minLength 2
// invites: multiple

signUp.field("displayName").constraints
// required: true, minLength: 2, maxLength: 40
```

- `required`, when the key is required, so an input left empty fails
- `minLength` and `maxLength`, from the same rules on a string
- `min` and `max`, from a number's limits, so an `integer` with `exclusiveMinimum: 0` has `min: 1`
- `step`, for an `integer`: its `multipleOf`, or 1. A `number` has none, and a number input without one refuses `1.2`, so write `step="any"` before the constraints
- `multiple`, for an array, such as a multiple select, with its `minItems` and `maxItems` where it has them, read ones included, so an add button can stop at the limit and a counter say "3 of 20"

An input left empty fails only some fields. A nullable field reads it as `nil`, an unchecked box as `false` and an array with nothing chosen as `[]`, so those leave `required` out. `pattern` is left out too, since browsers compile patterns their own way, and validation still checks it.

`options` lists a field's choices in the order of its rules, each with what its [annotations](https://featurevisor.com/docs/schemas/annotations/#label-the-choices) say, and `option(_:)` finds one, for showing a value saved earlier. With the choices that [Give choices their own fields](https://featurevisor.com/docs/schemas/annotations/#give-choices-their-own-fields) gives `country`:

```swift
let country = signUp.field("country")

country.options
// nl: title Netherlands, flag nl, region benelux
// de: title Germany, flag de, region dach
// be: title Belgium, hidden true

country.option(.string("nl"))?.title     // "Netherlands"
country.option(.string("fr"))            // nil
```

A field without choices has none, so `signUp.fieldOptions["country"] ?? []` is safe, and a schema the datafile lacks has no constraints and no choices, so a form renders before its datafile arrives.

`renderAs` answers the switch every generic form writes, from the field's rules alone:

| `renderAs`           | From                                              |
| -------------------- | ------------------------------------------------- |
| `.text`              | `type: string`, or a nullable one                 |
| `.date`, `.dateTime` | A string with that `format`                       |
| `.version`           | A string with `format: semver`                    |
| `.number`            | `type: integer` or `type: number`                 |
| `.boolean`           | `type: boolean`, or `const: true`                 |
| `.select`            | Any other `enum`, `const` or `oneOf` of constants |
| `.multiselect`       | An array whose items are choices                  |
| `.object`, `.list`   | An object, or any other array                     |

Any other `oneOf` has no `renderAs`, and the handle answers `nil`. `RenderAs` is a struct with static members, as `IssueCode` is, so match it with `switch` and a `default`, since a later release can add a value, and `RenderAs.all` lists them. Your own annotation, such as `input: select`, still wins over it.

### Read annotations

A handle's `annotations` are its node's own, and `fields` gives an object's fields in its `order`. With the annotations of [Schema annotations](https://featurevisor.com/docs/schemas/annotations/):

```swift
signUp.annotations["title"]                       // "Create your account"
signUp.field("email").annotations["placeholder"]  // "user-1@example.com"
signUp.field("country").annotations["default"]    // "nl"

signUp.fields.map(\.path)
// ["displayName", "email", "country", "accountType", "address", ...]
```

The three fields `order` lists come first, and the rest follow in name order by Unicode code point.

Each field from `fields` is the handle `field` gives, with its own `name` and its `path`, the name form libraries, issues and `FlattenedIssues` all use. An object field's `fields` follow its own [`order`](https://featurevisor.com/docs/schemas/annotations/#order-nested-fields), a referenced schema's included, and a handle from `withInput` follows the mutations that [change it](https://featurevisor.com/docs/schemas/annotations/#change-the-order-by-condition). `readOnly` on an object makes its fields read only, as `excluded` reaches its fields. A field or schema the datafile lacks has no annotations, an empty map. [Schema annotations](https://featurevisor.com/docs/schemas/annotations/) writes them.

### Start a form

`startingValues()` gives the values a form starts with, each field's [`default`](https://featurevisor.com/docs/schemas/annotations/#start-a-field-with-a-value), and `startingValues(saved)` puts a saved record's own values over them:

```swift
signUp.startingValues()
// ["country": "nl"]

signUp.startingValues(.object(["id": .int(7), "displayName": .string("Ada"), "accountType": .null]))
// ["displayName": "Ada", "country": "nl"]
```

- A key the schema does not have is left out, such as the record's `id`, since it would fail the whole form.
- A field saved as `.null` starts empty, never from its default, so nobody's cleared answer comes back. A record that is `.null` itself is no record, and starts from the defaults.
- A default follows the [mutations](https://featurevisor.com/docs/schemas/mutations/) that match, in the context and for the values the form starts with. Pass `context:` for another context.
- `signUp.field("invites[]").startingValues()` is what a new row of a list starts with.

An object the object around it does not require, and nothing was saved for, never starts from its defaults alone, and one saved with no value at all, such as `{}` a form keeps for a group nobody opened, starts as one nothing was saved for, while one that holds only an excluded field's value keeps it, so a form can be sent without a co-applicant nobody asked for. It checks nothing and changes nothing you give it. Before the datafile has arrived it gives an empty object. It returns `nil` for a field with neither a default nor a saved value.

### Follow the values typed so far

Without an input, a handle's constraints and choices apply only the mutations whose conditions read none, answered with the instance's context. `withInput(_:)` gives the same handle with an input, such as a form's values, with the [mutations](https://featurevisor.com/docs/schemas/mutations/) that match it applied, so a tax ID shows as required once a business account is chosen:

```swift
let values: [String: AnyValue] = [
    "accountType": .string("business"),
    "country": .string("nl"),
]

signUp.field("taxId").constraints.required                    // false
signUp.withInput(values).field("taxId").constraints.required  // true
```

`withInput` on a field's handle from a view keeps the view's whole input and replaces that field's value, so the mutations of the objects around it still read the rest. On a field's handle with no view around it, the view starts at the field, and nothing around it makes the field excluded, so it is judged rather than let through. A handle outside a view applies the mutations whose conditions read no input, answered with the instance's context.

A field's handle from a view validates its value in its place: its own rules, then the `issues` entries of the objects above it whose `path` is the field or lies inside it, judged on the view's whole input with the value in the field's place, with their paths starting at the field. A field's handle outside a view runs only its own node's entries.

Every member follows the input, at every depth: `constraints`, `options`, `renderAs`, `annotations`, `fields` and `field`. Make one where you render rather than keeping one. A view follows the instance's context too, so after `f.setContext(["plan": .string("paid")])` its `fieldConstraints` give the display name `maxLength: 80`, from the `longerNames` mutation. `reads` lists the fields that the conditions of a handle's mutations and issues read, so a form can render again only when one of them changes. For `signUp`, that is `["accountType", "country", "confirmEmail", "email", "displayName", "invites[].admin"]`.

### Leave out what does not apply

A field the schema [excludes](https://featurevisor.com/docs/schemas/#leave-out-what-does-not-apply) stays in `fields`, so your form chooses whether to hide it or keep its place. `excluded` says which, and `payload` is the input as the rules read it:

```swift
let view = signUp.withInput(.object([
    "email": .string("user-1@example.com"),
    "displayName": .string("Ada"),
    "accountType": .string("personal"),
    "taxId": .string("NL123456789B01"),
]))

view.fields.filter { !$0.excluded }
// every field but taxId

view.payload
// ["email": "user-1@example.com", "displayName": "Ada", "accountType": "personal"]
```

`payload` also leaves out what is empty and trims what the schema trims, and the fields of a variant the input has not chosen. It validates nothing, so it suits a draft, or a form library that submits its own copy of the values.

To send or store a value, use what `validate` or `parse` returns, which leaves out the same and passed every rule, as [Send what was checked](https://featurevisor.com/docs/schemas/#send-what-was-checked) explains. Nothing checks an excluded field, so never store the body of a request itself.

### Show what is left

`progress` lists every field required now, and those of them without a value, for "2 of 6 filled" or a list of what is missing. It follows the values, inside the objects and rows they hold, and validates nothing:

```swift
let progress = signUp.withInput(.object(["accountType": .string("business"), "displayName": .string("Ada")])).progress

progress.required // email, confirmEmail, displayName, country, accountType, taxId
progress.missing  // email, confirmEmail, country, taxId
```

`progress` counts the fields that take a value, never an object: a required object's own required fields count instead, whether it holds a value yet or not. A field is missing when it has no value, when it is a list with nothing in it, or when its value, or every item of a list of choices, is no longer one of its choices. An optional object that holds no value once read is not asked for. The choices are read as validating reads them, a list a lookup gives included, so a choice a lookup took away counts as missing.

The fields of an object come in the order its `required` lists them, then those `dependentRequired` brings, then what its fields hold by name in order of Unicode code points, and rows by index.

### Validate again at the right time

One field's change can make another wrong. `dependents(_:)` gives the fields to validate again when a field changes, whether or not the rules that read it match now, so a form checks those and no others:

```swift
signUp.dependents("accountType") // ["taxId"]
signUp.dependents("email")       // ["confirmEmail", "displayName"]
signUp.dependents("invites.2.admin") // ["invites.2.name"]
```

What a [check in code](#check-in-code) or an [option source](#options-from-your-application) says it reads is in `reads` too, and the field it checks is one of their dependents. So a city looked up by country is looked up again when the country changes.

`dependents(_:)` keeps one promise: validate the field that changed and those it names, and every issue is right again. Some of the names can surprise:

| When this changes                    | This is a dependent                           | Why                                                 |
| ------------------------------------ | --------------------------------------------- | --------------------------------------------------- |
| `lines.0.qty`                        | The field of a check that reads `lines`       | What is inside a list or a group is part of it      |
| `other.city`                         | A field required while `other` exists         | Filling in the city makes the group exist           |
| `address.city`, in an optional group | `address.zip`, which the group requires       | A group nobody filled in requires nothing           |
| `tags.0`                             | `tags`, when its items may not repeat         | The list holds that issue, not the item             |
| `country`, which sets postcode rules | The field of a check that reads the postcode  | A check waits while a field it reads is malformed   |
| `invites.0.email`                    | `invites[].email`, checked for a unique email | A check's field keeps its `[]`, for every other row |
| Any field                            | `""`, when a check has no path                | It judges the whole value                           |

It names what reads the field itself first, then what reads the groups around it, the nearest first, then what reads the fields inside it, and last the fields of checks in code. It leaves out the fields at or inside the one that changed, since validating it covers them.

The rules can change while a form is open too. `version` changes when the same value could validate otherwise: with a datafile that changes the schema, or a segment, a flag or a variable its rules read, and with an attribute or a sticky value they read, such as a limit your application fetched late. It is the schema's hash and a digest of what those reads answer, so a change nothing reads, such as a locale, keeps it, and it never holds the context itself. Validate again when it does, which [`subscribe`](#listen-for-changes) tells you:

```swift
let order = s.get("order")
let before = order.version

f.setContext(["depositLimit": .int(500)])

order.version == before // false
```

### Choose the messages

`SchemasOptions` words every schema's issues, per code, as a template or with `.custom { params, info in ... }`:

```swift
let s = Schemas(f, options: SchemasOptions(
    messages: [.required: "This field is required"]
))
```

A second argument to `s.get` words one form, in `HandleOptions(messages:)` by field and code, or in `HandleOptions(nestedMessages:)` in the shape a schema's [messages](https://featurevisor.com/docs/schemas/#word-the-issues) take:

```swift
let leaderboardSignUp = s.get("signUp", options: HandleOptions(
    nestedMessages: [
        "displayName": ["maxLength": "Names on the leaderboard fit {maxLength} characters"],
    ]
))
```

A key that holds a map is a field's path, as [`field`](#get-a-handle) reads one, so `"address.city": ["required": "Which city?"]` words the same field as `"address": ["city": ["required": "Which city?"]]` and as `messages: ["address.city": [.required: "Which city?"]]`, and an item is `[]` at any index. A key that holds a message is an issue code. An issue about a value of an open object carries the value's key in `params["key"]`, so a message can name it, never over a `key` the issue has of its own. A key an open object requires is worded by its own key, such as `en` in a schema's `messages`, and its value's rules by `"*"`, alike when the whole value is validated and when a field's handle validates the key, and a form's messages in the same shape win over the schema's. Define a form's options once, outside the code that renders it, and keep the handle.

For each issue, the first of these that words it wins:

1. A check in code's own message, then the form's.
2. The schema's own, and then the `message` of its [issues](https://featurevisor.com/docs/schemas/#issues) entry.
3. The application's, from `SchemasOptions`.
4. The default, in English.

A `.custom` message that returns `nil` passes to the next message. `translate` on `SchemasOptions` gets each issue, with the message chosen and the context in its `MessageInfo`, and returns what the issue says, or `nil` to keep it.

With translations, the messages hold keys, such as `errors.required`, and `translate` turns each into text. A project writes every message as text or every one as a key, since the last step hands a key on unchanged:

```swift
let s = Schemas(f, options: SchemasOptions(
    messages: [.required: "errors.required", .pattern: "errors.pattern"],
    translate: { issue, info in
        t(issue.message, issue.params, locale: info.context["locale"]?.asString())
    }
))
```

`t` is your translation function. A key reaches `translate` as written, since the package fills a message's `{placeholders}` and changes nothing else. Titles and choices' titles can be keys too, which your components translate as they render them. An issue's `params["title"]` and `params["titles"]` hold them as written, so translate those keys before a message names them.

### Check in code

Some checks need your application, such as whether a display name is taken. Give them to a handle in `HandleOptions(refine:)`, each a `Refinement` with a key and a check, and the `path` it checks, a `message` and `reads` as it needs them:

```swift
let signUp = s.get("signUp", options: HandleOptions(
    refine: [
        Refinement("nameAvailable", path: "displayName", message: "That display name is taken", asyncCheck: { value, _ in
            try await accounts.isNameAvailable(value.asString() ?? "")
        }),
    ]
))

let result = try await signUp.validate(request)
```

- A check gets the value at its path, and a `CheckInfo` with the whole `input` and the `context`. Both values are as the rules [read them](https://featurevisor.com/docs/schemas/#read-what-people-enter), so a check never sees an empty or excluded field. `info.read("password")` reads another field of the input, which is this SDK's convenience. The check returns `true` when the value passes.
- It runs after the schema's rules, and only when nothing at or inside its path has an issue already, so a name that is too short never reaches your server.
- Without a `path`, the check gets the whole value, and runs only when the value has no issue at all. `reads` names other fields whose issues hold it back too, such as `items` for a check of an order's total.
- A check answers `true`, `false` or `.fail(params:)`, whose params join its issue's and fill its message, such as the slug that is taken, and never replace `refine` or `title`. `Refinement.answering(_:path:reads:message:_:)` and `answeringLater` are the checks that answer with a `CheckAnswer`. Checks that reach one place run in the order given, lookups first, and stop at the first that fails, so a typo the first finds is never sent to the service the second asks. A check's issue on a field only a mutation adds has that field's title. A check and a lookup run only for a field the value's rules have now, so none runs in a variant the context does not offer. A check that reads its own field across rows, such as a unique email, lists the other rows' fields among each row's `dependents`. A field's handle runs a check with `reads` only when every field it reads is inside that field, since the handle holds nothing else. A check of `emergencyContacts` that reads `emergencyContacts[].primary` runs on `signUp.field("emergencyContacts")`. On the handle of one row, `[]` names the other rows, so it does not. A check that reads another field runs on the schema's handle, and on a field's handle from `withInput`, which holds the whole input. Params that are not JSON, such as `NaN`, fail the check closed with `schema_check_error`, and a validation whose task is already cancelled calls no check that can answer later.
- Its issue has code `refine` and the `refine` param `"nameAvailable"`, with the field's title. A check that throws gives `refineError`, validation fails closed, and one `schema_check_error` diagnostic at `.error` says which check of which schema threw, once per schema and check for each datafile revision, with its `schemaKey`, `check` and `path` in `details` and the error as `originalError`. A check cancelled with its task reports nothing. A check in a field's handle gets the field's value as its `input`, not the whole object, unless the handle is a view from the schema's root.
- The synchronous `validate` runs checks in order. The asynchronous one runs them concurrently in a task group and keeps their issues in order. `check:` answers at once, and `asyncCheck:` answers later, such as one asking a server. In an async context `validate` waits for every check, and cancelling the task cancels them. Outside one, `validate` answers at once, and a check that answers later reports `refineError`.

A check runs once for every row or value its path reaches, so a list of 1,000 rows calls it 1,000 times, and an asynchronous validation makes those calls at the same time. A check that calls a service can keep its answers by value, or limit how many calls it makes at once.

### Options from your application

Some lists only your application can answer for, such as cities for a `city` field. Give a handle an `OptionSource` in `HandleOptions(optionSources:)`, with a key, a path and a `search`, a `lookup` or both:

```swift
let cities = OptionSource(
    "cities",
    path: "city",
    reads: ["country"],
    message: "Choose a city from the list",
    search: { query, info in
        try await cityIndex.search(country: info.read("country"), query)
    },
    lookup: { city, info in
        cityIndex.find(country: info.read("country"), city)
    }
)

let city = s.get("signUp", options: HandleOptions(optionSources: [cities]))
    .withInput(["country": AnyValue.string("nl")])
    .field("city")

let suggestions = try await city.search("am")
// Amsterdam and Amersfoort
```

- `search` returns values, or objects with a `value`. A handle's `search` passes it the values given to `withInput`, so the cities follow the country. `canSearch` says whether a field has one.
- `lookup` returns what the source says about a value, an object with its fields when found, or `nil` when there is none. A handle's `lookup(_:)` returns the schema's own choice first, then the source's. Pass `asyncLookup:` for one that answers later.
- Validation runs `lookup` as a [check in code](#check-in-code), after the schema's rules, only for a value that is there, and not while a field `reads` names has an issue. A value it cannot find has code `enum`, worded by its message.

### Read form data

A form posted to a server arrives as text, and a query as text too. Validation never coerces, so read it by the schema's types first. `fromFormData(_:)` reads three shapes: the `[URLQueryItem]` a browser posted, in its order, such as `URLComponents` gives for a query or a form body, a raw body as a `String`, and an ordered list of `(name, value)` pairs:

```swift
var body = URLComponents()
body.percentEncodedQuery = "country=nl&amount=12&newsletter=on&notify.sms=true"

let subscription = s.get("subscription")
let value = subscription.fromFormData(body.queryItems ?? [])
let result = subscription.validate(value)
```

A raw `application/x-www-form-urlencoded` body is read in the order posted, with `+` as a space and `%XX` bytes decoded, and bytes that are not UTF-8 read as replacement characters:

```swift
let value = subscription.fromFormData("country=nl&amount=12&newsletter=on")
let same = subscription.fromFormData([("country", "nl"), ("amount", "12"), ("newsletter", "on")])
```

| Form data                                                    | Value                                                   |
| ------------------------------------------------------------ | ------------------------------------------------------- |
| Names such as `address.city` or `items.0.name`               | Nested objects and arrays                               |
| A name given several times, or `tags[]`                      | An array, for an array field                            |
| An empty string                                              | Missing, or `null` for a nullable field that is no list |
| An `integer` or `number` field                               | The number its text spells, or the text                 |
| A number too large to hold, such as an ID                    | The text, which the field's type refuses                |
| `on` or `true` in a `boolean` field                          | `true`                                                  |
| `false`, or a box left unchecked                             | `false`, as a checkbox sends nothing                    |
| A name the schema does not describe                          | Left out, such as a submit button's                     |
| A required list with nothing chosen                          | `[]`, as a multiple select sends nothing                |
| A row of objects with every input empty                      | `{}`, so later rows keep their indices                  |
| A name with a `__proto__`, `prototype` or `constructor` step | Left out                                                |
| A key in brackets, such as `labels["member.joined"]`         | One key, with its dot                                   |
| An empty item named by its index in a list of values         | An empty string                                         |
| A file                                                       | Left as it is                                           |

Unchecked boxes and empty required lists read this way at every depth, inside a required object no input names too. An optional object no input names stays absent, whatever it requires, as a form that never opened it leaves it. So a form that sends nothing for the `notifications` of [Rendering forms](https://featurevisor.com/docs/use-cases/rendering-forms/#add-a-group-and-a-list) has no `notifications`, and one that ticks a box in it reads the other as `false`. Text a field cannot take, such as `yes` for a boolean, stays text, and validation reports its `type`. Reading follows what validating does. Each row and each open value is read under the mutations its own read value brings, so a gift row's message is read, and a field name several variants share is read by the variant the value chooses, so `0042` stays text for a bank and is 42 for a card. An all empty row of nullable objects is kept so later rows keep their place, and the keys of an object that allows any value, `additionalProperties: true`, are read as text, where `field` gives a handle of an unconstrained value. Only a field that renders as a box reads a missing answer as `false`: a yes or no question written as `enum: [true, false]` stays missing. Reading again starts from the handle's own place with no input, whatever a view holds there, and stops at the first reading it has seen before. A list's rows come in index order, numbered from 0, so a form that removed a row reads the rest, and every row posted stays: a row whose inputs were all empty is an empty object. There is no limit to an index, since a row is kept by its index and not by a gap before it. An `integer` reads a sign and digits after trimming, and anything else, such as `1e3` or `55.000`, stays text its type refuses, while a `number` reads a decimal with a point and an exponent.

`fromFormData(_:context:)` takes the context a request has. Where the schema has mutations, it reads again under a view of what it read, with that context, until two readings agree, at most ten times, so the fields a mutation brings for the context or for what was posted, such as a business account's, are read.

### Validate on the server

`parse` validates a request before it reaches your code, with the issues when it fails:

```swift
do {
    let checked = try s.parse("signUp", request)
    try await accounts.create(checked)
} catch let error as SchemaError {
    // respond with 422 and error.flattened
}
```

A rule changed in your project reaches the apps and the server at their next datafile, so the two never disagree. A schema whose conditions read who is asking, such as `longerNames` reading `plan`, needs the request's context, so pass it with the call: `try s.parse("signUp", request, context: ["plan": .string(plan)])`. Without one, a validation uses the instance's context.

### Listen for changes

`subscribe` calls back when the handle's [`version`](#validate-again-at-the-right-time) changes, and returns a function that stops it. A new datafile that changes the schema counts, and so does a change to a schema it references, to a segment, flag or global variable its conditions read, or to the context or the sticky values its rules read:

```swift
let stop = s.get("signUp").field("country").subscribe {
    Task { @MainActor in model.reloadChoices() }
}
```

A datafile or a context that changes none of these, such as a locale nothing reads, calls nothing. `s.close()` stops every listener the instance started and removes its module from the Featurevisor instance.

### Values in other shapes

A `Codable` struct is validated as the JSON it encodes to, so a `nil` optional is absent, a `Decimal` is the number it encodes to, read as a double, a `Date` is what its encoding strategy writes, and an enum is its raw value. A number written as an integer beyond what a double holds is read as a double, as JavaScript reads it. Keys are text, so a Swift dictionary cannot hold two that become the same text. `parse` and `validate` never change what they are given.

Strings compare by Unicode scalars, as JavaScript compares code units, so `const: "\u{E9}"` rejects `e\u{301}`. Swift dictionary keys still treat canonically equivalent strings as one, so an `AnyValue` object cannot hold two field names that differ only so, and one that holds `e\u{301}` fails a schema that lists `\u{E9}` with `required` and `additionalProperties`, as JavaScript does. Where a list needs an order, such as `reads` and the fields without an `order` annotation, names sort by Unicode scalars, since Swift keeps no order of an object's properties.

### Patterns

Schema patterns are JavaScript regular expressions with the `u` flag, and they mean the same here: `$` is the end of the value, `\s` is JavaScript's whitespace, and `.` reads an emoji as one character, as lengths do. Foundation's regular expressions have no limit to set, so a pattern is as safe as the schema that holds it.

### When validation fails closed

A schemas instance reports through the same [diagnostics](#diagnostics), so a schema that fails values closed shows up where flags' errors do:

| Code                         | Reported when                                                                                                                                       |
| ---------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------- |
| `schema_not_found`           | A key the datafile does not have is validated, at `warn`                                                                                            |
| `schema_pattern_unsupported` | A pattern does not compile with the `u` flag, such as `[a-z\_]`                                                                                    |
| `schema_mutation_error`      | A mutation cannot be applied, or reaches nothing, with the error in `originalError`                                                                 |
| `schema_reference_depth`     | A value nests a schema's references to itself more than 128 deep                                                                                    |
| `schema_check_error`         | A [check in code](#check-in-code) or a lookup fails, with its error                                                                                 |
| `schema_read_missing`        | A [limit read from elsewhere](https://featurevisor.com/docs/schemas/mutations/#read-limits-from-elsewhere) has no value, and no `ifMissing`          |
| `schema_read_invalid`        | A limit reads a value it cannot use, such as text for a `maximum`                                                                                   |
| `schema_keyword_unsupported` | The schema has a rule or a `format` this release of the package does not know, or conditions with a construct the SDK does not read, under `keyword: "conditions"` |
| `schema_read_skipped`        | `ifMissing: skip` let a value pass without its limit, at `debug`                                                                                    |

Each but the last fails the value closed, with the issue [Read the issues](#read-the-issues) lists for it. They are reported once until the next datafile, for each schema and what went wrong in it, whatever the datafile's revision. `schema_read_skipped` is reported every time, so telemetry can count what passed without its limit. `schema_pattern_unsupported` holds only the `pattern` and is reported once for each pattern. A limit looked up by another field waits while that field has no value, with no issue and no diagnostic, unless `ifMissing` gives a value to use, and a key the table lacks still fails closed with `schema_read_missing`. A mutation whose operation reaches nothing, such as a `set` under a field that is not there, an `append` to something that is not a list or a `remove` past a list's end, fails the node closed with `refineError`, as one the SDK refuses does. So does a mutation or an `issues` entry whose conditions hold a construct the SDK does not read, such as an operator from a newer release, since such conditions would not match and a rule that tightens what the node accepts would let through what it refuses. A `type` the package does not know fails every value with a `type` issue.

What a request can make a validation do is bounded by its size. A branch of a `oneOf` judges a value once, whichever branches lead to it, and a check in code finds the issues at its place without reading every other row's. A value nested more than 128 references deep fails closed, the 128th level passing and the 129th failing, and a walk that deep takes one larger thread of its own where the calling thread is small. A form name and a field's path have at most 256 steps: a longer name is left out, and a field with a longer path is validated on its own and has no dependents. A field's index in a view reaches at most 1,024 rows past the end of a list. A schema keeps the rules of 256 combinations of its mutations, a handle keeps at most 4,096 field handles and a store reports at most 1,024 missing keys before each starts again.

## Close

`close()` removes event listeners and closes modules, on the instance and on a child:

```swift
f.close()
```

Closing more than once does nothing more. An evaluation already in progress finishes with the datafile it read.

## OpenFeature

The package exposes `FeaturevisorOpenFeature` as a separate library product using OpenFeature Swift 0.7.0. Targets using it should declare both package dependencies:

```swift
.package(url: "https://github.com/featurevisor/featurevisor-swift2.git", from: "4.4.0"),
.package(url: "https://github.com/open-feature/swift-sdk.git", .upToNextMinor(from: "0.7.0"))
```

Then add the products needed by that target:

```swift
.product(name: "Featurevisor", package: "featurevisor-swift2"),
.product(name: "FeaturevisorOpenFeature", package: "featurevisor-swift2"),
.product(name: "OpenFeature", package: "swift-sdk")
```

Core consumers need only the `Featurevisor` product. OpenFeature 0.7 uses specification reason strings such as `TARGETING_MATCH` and `ERROR`. Its logging APIs accept `OpenFeatureLogger`. Applications using swift-log can add the optional `OpenFeatureSwiftLog` product and wrap their logger with `SwiftLogLogger`.

```swift
import Featurevisor
import FeaturevisorOpenFeature
import OpenFeature

let provider = FeaturevisorOpenFeatureProvider(
    options: FeaturevisorOptions(datafile: datafile)
)

await OpenFeatureAPI.shared.setProviderAndWait(
    provider: provider,
    initialContext: ImmutableContext(targetingKey: "user-4")
)

let client = OpenFeatureAPI.shared.getClient()
let enabled = client.getBooleanValue(
    key: "checkout",
    defaultValue: false
)
```

Use `checkout` for a flag, `checkout:variation` for its variation, `buyButton:label` for a feature variable, and `variable:supportEmail` for a global variable. Boolean variables use the boolean resolver. Lists, structures, and JSON variables use the object resolver.

The provider maps Featurevisor values to OpenFeature resolvers:

| Key                 | Resolver                                   |
| ------------------- | ------------------------------------------ |
| `feature`           | Boolean flag                               |
| `feature:variation` | String variation                           |
| `feature:variable`  | Resolver matching the variable schema      |
| `variable:key`      | Resolver matching the global variable type |

Integer variables can be resolved with either the integer or double resolver. Non-finite doubles are rejected with `TYPE_MISMATCH`. Invalid JSON variables also return `TYPE_MISMATCH` and the caller's default value.

OpenFeature's targeting key maps to `userId` by default. `targetingKeyField`, `keySeparator`, `variationKey`, and `globalVariablePrefix` can customize the mapping. The global variable prefix defaults to `variable` and cannot contain the separator. Call `provider.close()` when the application owns the provider lifecycle and is finished with it. The upstream Swift `EvaluationContext` exposes `getTargetingKey()` as a nonoptional string and its `asMap()` does not include the targeting key. It returns an empty string for both an omitted key and an explicitly empty key, so this provider cannot distinguish those cases. An empty key therefore leaves an existing value in the configured targeting field unchanged. Callers requiring empty key override semantics must set that field explicitly as an attribute, such as `"userId": ""`. Clear any inherited nonempty targeting key at its source first, since it would overwrite that attribute again. A narrower empty key may not clear it.

Initialize the provider from raw JSON:

```swift
let provider = FeaturevisorOpenFeatureProvider(
    options: FeaturevisorOptions(logLevel: .warn),
    datafileJSON: json
)
```

Malformed JSON returns the OpenFeature `PARSE_ERROR` code with `Could not parse datafile`. The provider keeps returning that error until a valid datafile is set through `provider.featurevisor.setDatafile(...)`. Successful replacement clears the parse error.

Reuse an existing Featurevisor instance:

```swift
let featurevisor = createFeaturevisor(FeaturevisorOptions(datafile: datafile))
let provider = FeaturevisorOpenFeatureProvider(featurevisor: featurevisor)
```

The caller owns an instance passed this way. Closing the provider does not close it. Call `featurevisor.close()` when every consumer is finished with it. When the provider creates the instance from `options`, the provider owns and closes it. If both are supplied, `featurevisor` takes precedence over `options`.

Featurevisor evaluation reasons map to OpenFeature reasons:

| Featurevisor reason                                                 | OpenFeature reason            |
| ------------------------------------------------------------------- | ----------------------------- |
| `forced`, `sticky`, `rule`, `variable_composed`, variable overrides | `TARGETING_MATCH`             |
| `allocated`                                                         | `SPLIT`                       |
| disabled flag, variation, or variable, `conditions_unmet`           | `DISABLED`                    |
| no match, variable default                                          | `DEFAULT`                     |
| missing feature, variable, or variations                            | `ERROR` with `FLAG_NOT_FOUND` |
| evaluation error                                                    | `ERROR` with `GENERAL`        |

Resolution metadata includes `featureKey` when present, `featurevisorReason`, `schemaVersion`, and `revision`. It also includes `variableKey`, `ruleKey`, `bucketKey`, `bucketValue`, `forceIndex`, `variableOverrideIndex`, `variableOverrideKey`, and `variableOverridePath` when those values are available. Variation resolutions populate OpenFeature's `variant` field.

The provider forwards OpenFeature tracking calls to `onTrack`. Closing a provider it owns closes Featurevisor modules and subscriptions. Closing a provider created with a caller-owned Featurevisor instance only removes provider subscriptions.

The base `Featurevisor` product does not compile or link OpenFeature provider code into an application target. Swift Package Manager still resolves the package-level `swift-sdk` dependency because both products share one package manifest. Projects that require dependency-download isolation would need the provider in a separate repository.

Invalid initial JSON leaves the provider in error status, independently of the diagnostic log level. Swift registration completes without throwing. A valid datafile update restores readiness. Direct `featurevisor.setContext` calls emit configuration change events for both owned and supplied instances, without starting a second OpenFeature context reconciliation. Closing the provider detaches these subscriptions and closes only an owned instance.

See the [OpenFeature provider guide](https://featurevisor.com/docs/sdks/openfeature/) for resolution reasons, errors, metadata, tracking, lifecycle, and providers for other languages.

## CLI usage

Build the executable from this SDK repository with Swift 6.1 or later:

```bash
swift build --product featurevisor
```

The native test runner requires Node.js 24 or later. Install the Node.js CLI in your Featurevisor project:

```bash
npm install --save-dev @featurevisor/cli@^4.0.0
```

The native CLI supports `test`, `benchmark` and `assess-distribution`. Node.js remains responsible for parsing definitions, listing tests through the execution protocol, expanding matrices and generating datafiles through `npx featurevisor`. Evaluations run through this Swift SDK. Use the Node.js CLI directly for authoring commands such as `init`, `lint` and `build`. The SDK runtime has no Node.js dependency.

Options use kebab case, such as `--project-directory-path`. The camelCase forms from earlier releases still work, and `--root-directory-path` is an alias for `--project-directory-path`. Pass values as `--name=value` or `--name value`. Repeat `--target` to select several targets in order. Run `<command> --help` to list every option.

Quote JSON and paths containing spaces as a single shell argument. Duplicate targets are evaluated once, at their first position. Extra positional arguments and unknown options are rejected.

### Test

```bash
swift run featurevisor test \
  --project-directory-path=/path/to/featurevisor-project \
  --only-failures
```

See [Testing](https://featurevisor.com/docs/testing/) for authoring specs and [Checks](https://featurevisor.com/docs/testing/#checks) for check syntax and operators.

The Node.js CLI owns definition parsing, builds, linting and execution expansion. Swift consumes its version 1 execution envelope and evaluates through the native SDK. Run `npx featurevisor lint` separately. `test` does not run lint automatically. Segment specs and checks use SDK gates with the selected datafile, context, fixed bucket and sticky state. Selected Target segment specializations remain authoritative, with compiled execution definitions restoring missing segments. Attribute only segment chains can run without an environment. Feature or variable dependencies require the selected datafile. Check references, including transitive dependencies and child checks, are validated before getters run. Synthetic segment gates are excluded from coverage.

Useful test options:

- `--key-pattern=<pattern>` and `--assertion-pattern=<pattern>` filter tests.
- `--entity-type=scenario` selects scenarios, and `--entity-type=schema` schema specs, which validate their values with `FeaturevisorSchemas` as the JavaScript CLI does. A spec lint refuses fails each of its cases with the refusals under that case's own assertion and the spec's own, and the other specs run. Spec paths reach a field by walking keys and indexes. A schema spec assertion can give `expectedConstraints`, whose members include a list's `minItems` and `maxItems`, and `expectedExcluded`, the paths of the fields its view of the value leaves out. `--set=<set>` selects one project set. Omitting `--set` runs all sets.
- `--case=<id>` reruns one expanded case. Copy the opaque ID or rerun command from a failure report.
- `--json --pretty` produces an indented JSON report.
- `--coverage` reports observed rule and override selections. `--uncovered` lists features and global variables without associated specs.
- `--only-failures`, `--quiet`, `--verbose` and `--show-datafile` control diagnostic output.

### Benchmark

The examples below use a project without environments. Add `--environment=<name>` if your project configures environments. In a sets project, omit `--set` to run every set or pass `--set=<name>`. Repeat `--target=<key>` to evaluate specific target datafiles. The Node.js CLI validates these options and builds the datafiles. Swift evaluates them. Replace `checkout` with a feature defined in your project.

```bash
swift run featurevisor benchmark \
  --project-directory-path=/path/to/featurevisor-project \
  --feature=checkout \
  --context='{"country":"nl"}' \
  --n=1000
```

Use `--variation` for a variation or `--variable=<key>` for a feature variable. Omit `--feature` to benchmark a global variable. Do not combine `--variation` with `--variable`. See [Benchmarking](https://featurevisor.com/docs/cli/#benchmarking).

### Assess distribution

```bash
swift run featurevisor assess-distribution \
  --project-directory-path=/path/to/featurevisor-project \
  --feature=checkout \
  --populate-uuid=userId \
  --n=1000
```

Repeat `--populate-uuid=<key>` or `--populate-uuid <key>` to generate UUID values for multiple context attributes. `--n` and `-n` both accept a positive integer and default to 1000 evaluations in this native CLI. See [Assess distribution](https://featurevisor.com/docs/cli/#assess-distribution).

## GitHub repositories

- SDK: [featurevisor/featurevisor-swift2](https://github.com/featurevisor/featurevisor-swift2)
- Example application: [featurevisor/featurevisor-example-swift](https://github.com/featurevisor/featurevisor-example-swift)
- SwiftUI iOS example application: [featurevisor/featurevisor-example-ios](https://github.com/featurevisor/featurevisor-example-ios)

<!-- FEATUREVISOR_DOCS_END -->

Each release's notes are in [RELEASE_NOTES.md](RELEASE_NOTES.md).

<a id="getting-aggregate-evaluations"></a>

<a id="getting-evaluations"></a>

The aggregate evaluation reference has moved to [Evaluate everything at once](#evaluate-everything-at-once).

<a id="sticky-features-and-variables"></a>

<a id="sticky"></a>

The sticky state reference has moved to [Sticky values](#sticky-values).

## Development of this package

### Running tests

```bash
swift test
```

To check runtime command selection against an already built Node.js monorepo:

```bash
swift build
node scripts/test-runtime-commands.mjs ../featurevisor .build/debug/featurevisor
bash scripts/test-release.sh 4.4.0
```

These checks create temporary flat, environment and sets projects without changing the monorepo or downloading packages.

To verify against the local Featurevisor example-1 project:

```bash
make test-example-1
```

To verify the public products from clean consumer packages:

```bash
./scripts/verify-consumers.sh
```

The library products share the package tag `v4.4.0`. SwiftPM does not declare the package's own version in `Package.swift` or `Package.resolved`. The lockfile records external dependency versions. Run `bash scripts/verify-release.sh v4.4.0` before tagging. Every pull request runs the tests, the public library targets and the clean consumers on macOS. After it is merged, run the Release validation workflow on `main` with the tag. It checks the version and that the commit is on `main`, then creates the tag, without a macOS machine.

## License

MIT © [Fahad Heylaal](https://fahad19.com)
