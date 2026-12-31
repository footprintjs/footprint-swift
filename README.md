# FootPrint for Swift

A Swift 6 package for running native flowcharts and saving JSON records that
Foottrace can replay. The [library](Sources/Footprint) uses Swift closures,
structured concurrency and value types. It has no external dependencies.

See [sessions and recovery](SESSIONS.md) for branch failure policies and
questions that survive an app restart. [Parallel reviews](PARALLEL.md) covers
lazy loading, ordered batches, named flows and array outputs.

This is an early package for Swift 6 with macOS 13 and iOS 16 deployment
targets. The host app owns persistence and background execution. Treat
state, prompts and records as private data. The library does not mask
sensitive fields or encrypt saved runs.

## Use the library

In Xcode, add `https://github.com/footprintjs/footprint-swift` as a Swift
package. Choose Exact Version `0.1.0` and select the `Footprint` library product. The separate `footprint-chart` executable is a test adapter.

```swift
import Footprint
import Foundation

func classifyPhoto(width: Int) async throws -> Data {
    let flow = Flow()
        .stage("measure") { scope in
            try scope.set("width", .int(width))
        }
        .decide("choose", branches: [
            Stage("full") { try $0.set("quality", "full") },
            Stage("preview") { try $0.set("quality", "preview") }
        ]) { scope in
            try scope.integer("width") >= 1280 ? "full" : "preview"
        }

    let run = try await flow.run()
    return try JSONEncoder().encode(run.record)
}
```

`run.state` contains the final values. Send the serialized `run.record`
to a Foottrace reader for replay. Each entry of `run.children` has its own
state and record. The decision is visible through the executed branch.
This trial does not capture a full explanation of the predicate.

## Test the package

Run these commands from this repository. The nine shared charts are included
only in the test target. The library needs no sibling checkout.

```sh
swift test --disable-xctest
swift test --disable-xctest -c release
```

Swift Testing runs [one parameterized test](Tests/FootprintTests/SharedCases.swift)
with nine fixture inputs, the [native tests](Tests/FootprintTests/Native.swift),
[failure cases](Tests/FootprintTests/Failure.swift), [resume cases](Tests/FootprintTests/Resume.swift)
and [checkpoint checks](Tests/FootprintTests/Checkpoint.swift). The additional
[collection](Tests/FootprintTests/Collections.swift), [lazy](Tests/FootprintTests/Lazy.swift)
and [parallel](Tests/FootprintTests/Parallel.swift) tests cover scheduling and recovery.
The Swift checks compare live state, trace rows, payloads, runtime IDs and
child records. They also verify that each result survives a JSON round trip.

For independent replay, put [footprint-spec](https://github.com/footprintjs/footprint-spec)
beside this package or set `FOOTPRINT_SPEC` to its absolute path. Use the
v1.0.0 tag and Node.js 22 or later. Its nine core fixtures match the
earlier release candidate byte for byte. The comparison below checks the
stable manifest digest before running the optional scenarios.

```sh
npm --prefix "${FOOTPRINT_SPEC:-../footprint-spec}/runners/typescript" ci --ignore-scripts
node scripts/verify.mjs
node scripts/scenarios.mjs
```

The [bridge](scripts/verify.mjs) builds the CLI and sends it only the chart
array. Expected results stay with the shared verifier. To test a prebuilt
binary, set `FOOTPRINT_CHART` to its absolute path. The second script needs
the 1.0.0 bundle. It checks
the original charts and all replay positions, three arithmetic inputs, three
approvals, both explicit fork policies, two array policies and the four
multi-stage resume scenarios in both live and restart modes. The default
failure policy is an unscored observation. The shared driver starts a new
Swift process at every wait in restart mode. The checker validates prompts,
final state, actual callback counts and replay.

## Behavior and limits

- Named branches record changes in Unicode spelling, even when two values look
  identical. A dotted read must use the stored spelling of each field.
- Swift dictionaries treat some different spellings as the same key. For example,
  a single é and an e followed by a combining accent can occupy only one entry.
  The chart runner and checkpoint reader reject both spellings in one JSON object
  before decoding. A merge that would create that pair also fails. Either key
  works alone, and separate objects may use different spellings. Apps that decode
  their own JSON must check for collisions before creating a Swift dictionary.
  Once another decoder has combined the keys, the library cannot recover them.
- A stage sees its pending writes and commits after success. The scope offers
  `set`, `merge`, `append` and `delete`. A JSON null remains distinct from an
  absent key. Use `append` to extend a list with every supplied entry and `set`
  to replace it. The `merge` method accepts an object patch. It preserves
  untouched fields and merges nested objects recursively. When applying an
  object over a list, the existing indices become fields named `"0"`, `"1"`
  and so on. An object patch over a scalar starts with an empty object.
- Within a merge patch, an empty list clears the field. A new list keeps
  duplicates. When both values are lists and the incoming one is nonempty,
  the first occurrence of each primitive wins in order, old entries first.
  Objects and lists retain every occurrence. For example, merging `[1, 1, 2]`
  into a missing field keeps all three entries. Merging it into `[]` gives
  `[1, 2]`. See the [shared cases](https://github.com/footprintjs/footprint-spec/tree/6a7ef88a5f896fe0bdb3e8bebb50b8199468d817/runners/typescript/array-merge)
  and the [0.1.0 upgrade note](SESSIONS.md#array-merge-migration).
- Reads are explicit. Each write records the distinct top-level keys read
  earlier in that stage. This alone cannot establish how a value was derived.
- A fork assigns IDs in declaration order and collects task results as they
  finish. Branches see a parent snapshot and write under `runs.<branch>`.
  Both policies keep writes from the branch that raised an ordinary error.
  Fail-fast stops before the join. Best effort lets the join run. See the
  [migration note](SESSIONS.md#failed-branch-migration).
- `repeatUntil` checks the condition after the loop body. The default limit is
  10,000 stage visits across the whole run. Subflows map destination names
  to source names. Each mount runs at most once per execution.
- Cancellation is cooperative. Use a session for partial failure records and
  explicit question checkpoints. The app owns persistence and exclusive claims.
  Ordinary suspended tasks cannot be saved across process termination.
- Use JSON values and integers in JavaScript's safe range for interoperability.
  There is no redaction layer. Choose what to put in state accordingly.

The [test workflow](.github/workflows/swift.yml) exercises macOS and an
iPhone simulator. A passing simulator run covers the package tests. Check
backgrounding, termination and recovery separately in your app on a device.

## License

Available under the [MIT license](LICENSE).
