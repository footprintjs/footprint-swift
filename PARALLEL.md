# Parallel reviews

An app can review several items at once, persist the current question, and
pick up where it left off after a restart. These examples use native Swift
tasks. Each callback receives its own scope.

## Run two reviews at a time

```swift
import Footprint

func reviews() -> Flow {
  let check = Flow().question("approve") { scope in
    try scope.read("item")
  } receive: { scope, reply in
    guard case .bool = reply else { return .refuse("expected_boolean") }
    try scope.set("approved", reply)
    return .accept
  }

  return Flow().stage("seed") { scope in
    try scope.set("items", .array(["A", "B", "A"]))
  }.mapItems("review", from: "items", to: "out", concurrency: 2, child: check)
}
```

Start with `try await reviews().session(revision: "1").start()`. Follow the
[session guide](SESSIONS.md) for persistence. Each child gets `item` and
zero-based `index`. The result in `out` contains each child's final state
in input order. An empty input gives an empty array. A positive concurrency
limit controls how many items are active, including those waiting for a reply.
The next item can start when one finishes. The flow's stage budget covers
the mapping step, one entry per item and all child stages.

The app receives one pending question at a time. The lowest waiting index
goes first. Save before asking. Use the wait ID to reply, even when two
prompts have the same text. Every accepted reply can return another wait.
A refusal keeps the exact same wait. If an item fails, outstanding tasks are
cancelled cooperatively and the join is skipped.

## Load a flow when the run reaches it

```swift
func workflow() -> Flow {
  let check = Flow().lazySubflow(
    "load", input: [:], output: ["decisions": "out"]
  ) {
    reviews()
  }
  let audit = Flow().stage("log") { try $0.set("checked", true) }
  return Flow().fork(flows: [("checks", check), ("audit", audit)], policy: .bestEffort)
}
```

Here the audit can finish while the reviews are waiting. Its committed
result stays in `runs.audit.checked`. The answers arrive in
`runs.checks.decisions`. A branch reads the parent snapshot from entry and
keeps its own changes. A finished sibling never runs again during resume.
An ordinary error after a branch writes an answer keeps the writes. Best
effort adds an issue and continues. The default fail-fast policy cancels
siblings and stops before the join. A refused answer stays private.

The lazy factory can await an asynchronous load. A live session keeps the
definition. Restoring the save alone never executes the factory. At the
first reply inside a restored lazy child the session resolves the definition,
checks its wiring and then delivers the answer. Keep the factory safe to repeat
across processes and bump the revision when changing closure behavior.
Always use a session if the factory could produce a question.

## Map an array back to the parent

```swift
func extendList() -> Flow {
  let patch = Flow().stage("patch") { try $0.set("items", .array([2, 2])) }
  return Flow().stage("seed") { try $0.set("items", .array([1])) }
    .subflow("edit", child: patch, input: [:], output: ["items": "items"],
             arrayMerge: .append)
}
```

Append produces `[1, 2, 2]`. The default `.replace` produces `[2, 2]`. Only
directly mapped arrays use this option. An incoming object replaces the entire
field, including any nested arrays. Appending to a missing key creates the
array. Appending to an existing non-array fails. Both fixed and lazy subflows
support the option.

## Inspect the run

Each group member keeps a child record. A batch uses keys such as `review~0`
and a named fork uses its branch names. Later loop visits add a stage counter
suffix such as `@4` to preserve earlier records. The parent keeps the latest
mapped output. Single fixed or lazy subflow mounts still allow one visit per
parent run.

Swift reads private checkpoints from versions 1 through 3 and writes
[version 3](SESSIONS.md#array-merge-migration). A new checkpoint
keeps unfinished work, completed outputs and the next item to admit. The
separate history segments and cross-process ownership rules in the session
guide still apply. These checks cover macOS process restarts. Validate app
storage and background transitions on the intended Apple device before release.
