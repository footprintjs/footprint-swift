# Sessions and recovery

A `Flow` describes the work. A `FlowSession` owns a single run. For a chart
without questions, `try await flow.run()` still returns the run or throws
the original error. For recovery, error details and questions, use a session.

## Choose how siblings handle an error

```swift
import Footprint
import Foundation

func checkInventory() async throws -> FlowOutcome {
  let stock = Stage("stock") { try $0.set("available", true) }
  let delivery = Stage("delivery") { scope in
    try scope.set("checked", true)
    throw FlowError.missing("address")
  }
  let flow = Flow()
    .fork([stock, delivery], policy: .bestEffort)
    .stage("join") { try $0.set("joined", true) }
  return try await flow.session(revision: "stock-1").start()
}
```

| Policy | On the first ordinary error | What the host receives |
| --- | --- | --- |
| Default or `.failFast` | Cancel siblings, keep the failing branch's writes and skip the join | `.failed` with the original cause, stage, path, earlier issues and committed partial run |
| `.bestEffort` | Keep the branch's pending writes under its own name and finish siblings | `.completed` with a run and issues in branch declaration order if subsequent stages succeed |

The example returns one issue for delivery. Its `checked` field survives in
`runs.delivery`. A join that needs a particular output must check for it.
The log follows commit order. A branch that finished before cancellation
may have committed already. Late writes cannot enter the record. Swift
task groups wait for children to exit, so a callback that ignores cancellation
can delay return.

Issues store the path, runtime stage ID and error type. They omit arbitrary
error text. A failure in the shared fork container is reported at `runs`.
Invalid charts, cancellation, session errors and checkpoint errors throw.
The convenience `run()` call does not expose best-effort issues.

## Wait for an answer

```swift
func reviewFlow() -> Flow {
  Flow().stage("seed") { try $0.set("order", 42) }
    .question("review") { scope in
      .object(["order": try scope.read("order")])
    } receive: { scope, reply in
      guard case .object(let fields) = reply,
        fields["order"] == (try scope.read("order")),
        case .bool(let decision)? = fields["approved"]
      else { return .refuse("wrong_order_or_invalid_decision") }
      try scope.set("approved", .bool(decision))
      return .accept
    }
}

func beginReview() async throws -> FlowOutcome {
  try await reviewFlow().session(revision: "orders-3").start()
}

// Call only after atomically claiming this saved generation in the app.
func answerReview(checkpoint: Data, id: UUID, reply: Value) async throws -> FlowOutcome {
  let session = try reviewFlow().restore(checkpoint, revision: "orders-3")
  return try await session.resume(waitID: id, answer: reply)
}
```

Handle every outcome. Save a `.waiting` value's checkpoint before showing
the question. Keep its run ID, generation, wait ID and optional history.
On relaunch, `try await session.start()` shows the same restored prompt without
running the prompt again. A restored wait has no copy of its archived history.
Resuming directly also works. An accepted `false` is a real answer. Questions
whose rules allow it may also accept `.null`.

Each visit has a fresh ID, even inside a loop. A stale ID throws without
consuming the current wait. A refusal discards the reply's tentative edits,
keeps the original prompt edits, ID and checkpoint, and returns the supplied
refusal code. Keep effects outside the reply handler. The engine cannot undo
an external action. Throwing from the handler ends this attempt.

## What survives a restart

The versioned private save includes the current frames, live values, pending
edits, issues, run and wait identities, program position and remaining stage
budget. Rebuild the same flow and bump the revision whenever closure logic
or captured inputs change. The engine checks wiring, but cannot inspect your
closure code. The checksum detects damage. It does not authenticate a sender.
Keep saves private, use trusted storage and protect them against replacement.

A live session keeps its full record. Each newly issued wait supplies a
separate `history` segment covering commits since the previous wait. Store it
once per wait ID. Refusals keep the same ID. Link segments with `runID` and
`previousWaitID`. After restore, replay starts at the saved state. A final
run contains commits since the last restore, which can overlap saved segments
if later questions were answered live. Never append overlapping histories.
Report any missing earlier segments to readers. The library has no archive
stitcher or redaction layer.

## What the app owns

1. Keep one active session. The actor blocks duplicate replies across suspension
   within that session. Independent restores need an atomic claim in storage
   keyed by run ID, generation and wait ID. A copied save can be restored twice.
2. On refusal release the claim without replacing the original wait. On success
   atomically replace it with the next wait or a completion receipt.
3. If storage fails, stop and reconcile the last durable state before retrying.
   Protect external actions with idempotency keys. An app crash between an
   external operation and saving its result can otherwise repeat the operation.

Only explicit question stages pause durably. A question can run in a loop,
a mounted child, an item or a named flow within a fork. See [parallel
reviews](PARALLEL.md) for how to resume these groups. The app owns iOS
lifecycle events and storage. The current reader accepts private save
versions 1, 2 and 3. New saves use version 3. Readers from 0.1.0 cannot
open them.

## Failed branch migration

Earlier builds dropped the failing branch's edits under fail-fast. Both fork
forms now include ordinary writes made before the error under the branch's
own name in the partial run and record. This includes a reply handler that
writes an answer and then throws an application error. Inspect the outcome
before consuming a result. Review logs and exports because failure records
can now contain input from the failed stage. This library has no masking layer.

Refusing an answer still discards the attempted reply's edits. Cancellation
and invalid saves do not publish a new result. Other branches can keep work
already accepted before cancellation. A failed batch never maps unfinished
items to its destination. No checkpoint conversion is needed.

## Array merge migration

Keep the original checkpoint and load it with the same flow and revision.
When a question from 0.1.0 is waiting, the engine keeps the prompt and its
pending values. It checks that each saved merge can produce the saved value.
If only the old rules match, the resumed record stores that value as a
`set` with the original read keys. Other merges keep their patches.

For example, merging an object over a nested list in 0.1.0 kept only the new
fields. A fresh merge also keeps the list's numbered fields. The resumed
record now replays the result the user saw, even in a waiting sibling.
A conflicting saved merge throws `SessionError.invalidCheckpoint`.

Redisplaying a question or refusing an answer keeps the original bytes.
The next question uses the new save format. Keep earlier history segments
with their original reader. Restoring a checkpoint does not rewrite them.
