import Footprint
import Foundation
import Testing

private enum Broken: Error { case branch, ordinary }

@Test(.timeLimit(.minutes(1))) func failFastCancelsAndRejectsLateResults() async throws {
  let (started, ready) = AsyncStream<Void>.makeStream()
  let flow = Flow().stage("seed") { try $0.set("keep", 1) }
    .fork(
      [
        Stage("slow") { scope in
          ready.finish()
          let deadline = ContinuousClock.now + .seconds(5)
          while !Task.isCancelled && ContinuousClock.now < deadline { await Task.yield() }
          #expect(Task.isCancelled)
          try scope.set("late", true)
        },
        Stage("bad") { scope in
          for await _ in started {}
          try scope.set("partial", 1)
          throw Broken.branch
        },
      ], policy: .failFast
    )
    .stage("join") { _ in Issue.record("ran a forbidden join") }
  let session = flow.session(revision: "1")
  guard case .failed(let failure) = try await session.start() else {
    Issue.record("expected failure")
    return
  }
  #expect(failure.stageID == "bad")
  #expect(failure.path == ["bad"])
  #expect(failure.cause as? Broken == .branch)
  #expect(
    failure.partialRun.state == ["keep": 1, "runs": .object(["bad": .object(["partial": 1])])])
  let log = failure.partialRun.record.commitLog
  #expect(log.map(\.runtimeStageId) == ["seed#0", "bad#2", "bad#2"])
  #expect(log.flatMap(\.trace).map(\.path) == ["keep", "runs\u{1f}bad\u{1f}partial"])
}

@Test func bestEffortPreservesWritesAndOrdersIssues() async throws {
  let flow = Flow().fork(
    [
      Stage("z") { scope in
        try scope.set("attempt", 1)
        throw Broken.branch
      },
      Stage("b") { try $0.set("ok", true) },
      Stage("a") { _ in throw Broken.ordinary },
    ], policy: .bestEffort
  ).stage("join") { try $0.set("joined", true) }
  guard case .completed(let run, let issues) = try await flow.session(revision: "1").start()
  else {
    Issue.record("expected a join")
    return
  }
  #expect(issues.map(\.stageID) == ["z", "a"])
  #expect(
    run.state == [
      "runs": .object([
        "z": .object(["attempt": 1]),
        "b": .object(["ok": true]),
      ]), "joined": true,
    ])
  #expect(run.record.commitLog.filter { $0.runtimeStageId == "join#3" }.count == 1)
}

@Test func bestEffortDoesNotSwallowCancellation() async {
  let flow = Flow().fork([Stage("a") { _ in throw CancellationError() }], policy: .bestEffort)
    .stage("join") { _ in Issue.record("joined after cancellation") }
  await #expect(throws: CancellationError.self) { try await flow.session(revision: "1").start() }
}

@Test func failedChildShowsOnlyCommittedState() async throws {
  let child = Flow().stage("good") { try $0.set("value", 1) }
    .stage("bad") { scope in
      try scope.set("value", 2)
      throw Broken.ordinary
    }
  let flow = Flow().subflow("child", child: child, input: [:], output: ["result": "value"])
  guard case .failed(let failure) = try await flow.session(revision: "1").start()
  else {
    Issue.record("expected failure")
    return
  }
  #expect(failure.path == ["child", "bad"])
  #expect(failure.partialRun.children["child"]?.state == ["value": 1])
  #expect(failure.partialRun.record.commitLog.isEmpty)
  #expect(failure.partialRun.state.isEmpty)
}

@Test func outputFailurePointsToTheMountExactlyOnce() async throws {
  let child = Flow().stage("make") { try $0.set("done", true) }
  let flow = Flow().subflow("receipt", child: child, input: [:], output: ["copy": "missing"])
  guard case .failed(let failure) = try await flow.session(revision: "1").start()
  else {
    Issue.record("expected an output failure")
    return
  }
  #expect(failure.path == ["receipt"])
  #expect(failure.partialRun.children["receipt"]?.state["done"] == true)
  #expect(failure.partialRun.state.isEmpty)
}

@Test func brokenBranchStorageDoesNotBlameTheLastSibling() async throws {
  let flow = Flow().stage("seed") { try $0.set("runs", false) }.fork(
    [
      Stage("first") { _ in Issue.record("invalid storage") },
      Stage("last") { _ in Issue.record("invalid storage") },
    ], policy: .bestEffort)
  guard case .failed(let failure) = try await flow.session(revision: "1").start()
  else {
    Issue.record("expected invalid storage")
    return
  }
  #expect(failure.path == ["runs"])
  #expect(failure.cause as? FlowError == .typeMismatch("runs"))
}

@Test func nestedSessionErrorsCannotBecomeOrdinaryBranchIssues() async {
  let flow = Flow().fork(
    [
      Stage("badSave") { _ in _ = try Flow().restore(Data(), revision: "1") }
    ], policy: .bestEffort)
  await #expect(throws: SessionError.invalidCheckpoint) {
    try await flow.session(revision: "1").start()
  }
}

@Test func failedNamedStagePreservesItsWritesAndEarlierWork() async throws {
  let child = Flow().stage("one") { try $0.set("earlier", 1) }
    .stage("two") { s in
      try s.set("partial", .null)
      throw Broken.branch
    }.stage("later") { _ in Issue.record("started after failure") }
  let flow = Flow().fork(flows: [("a", child)])
  guard case .failed(let result) = try await flow.session(revision: "1").start() else {
    Issue.record("expected failed branch")
    return
  }
  let expected: State = ["partial": .null, "earlier": 1]
  #expect(result.partialRun.state == ["runs": .object(["a": .object(expected)])])
  #expect(result.partialRun.children["a"]?.state == expected)
  #expect(result.partialRun.children["a"]?.record.commitLog.count == 2)
}

@Test func failedQuestionPromptPreservesWritesInBranch() async throws {
  let child = Flow().question("ask") { s in
    try s.set("started", true)
    throw Broken.ordinary
  } receive: { _, _ in
    .accept
  }
  guard
    case .failed(let failure) = try await Flow().fork(flows: [("a", child)]).session(revision: "1")
      .start()
  else {
    Issue.record("expected failure")
    return
  }
  #expect(failure.partialRun.state == ["runs": .object(["a": .object(["started": true])])])
}
