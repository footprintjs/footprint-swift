import Footprint
import Foundation
import Testing
import os

private enum ExampleFailure: Error { case stopped }

@Test(.timeLimit(.minutes(1))) func itemWindowReusesSlotsAndKeepsOutputOrder() async throws {
  let (started, signal) = AsyncStream<Void>.makeStream()
  let (last, release) = AsyncStream<Void>.makeStream()
  let visits = OSAllocatedUnfairLock(initialState: (running: 0, peak: 0, finished: [Int]()))
  let child = Flow().stage("work") { scope in
    let index = try scope.integer("index")
    visits.withLock { state in
      state.running += 1
      state.peak = max(state.running, state.peak)
    }
    switch index {
    case 0:
      signal.finish()
      for await _ in last {}
    case 1: for await _ in started {}
    default:
      #expect(visits.withLock { $0.finished } == [1])
      release.finish()
    }
    visits.withLock {
      $0.running -= 1
      $0.finished.append(index)
    }
    try scope.set("output", .int(index * 10))
  }
  let run = try await Flow().stage("seed") { try $0.set("items", .array([1, 1, 1])) }
    .mapItems("work", from: "items", to: "out", concurrency: 2, child: child).run()
  #expect(visits.withLock { $0.peak } == 2)
  #expect(
    run.state["out"]
      == .array(
        (0..<3).map {
          .object(["item": 1, "index": .int($0), "output": .int(10 * $0)])
        }))
}

@Test func emptyInputAndInvalidConcurrency() async throws {
  let seed = Flow().stage("seed") { try $0.set("items", .array([])) }
  let child = Flow().stage("work") { _ in Issue.record("empty batch ran") }
  let run = try await seed.mapItems("each", from: "items", to: "out", concurrency: 4, child: child)
    .run()
  #expect(run.state["out"] == .array([]))
  let invalid = Flow().stage("seed") { _ in Issue.record("invalid chart ran") }
    .mapItems("each", from: "items", to: "out", concurrency: 0, child: child)
  await #expect(throws: FlowError.typeMismatch("concurrency")) { try await invalid.run() }
  let duplicate = seed.fork(flows: [("same", child), ("same", child)])
  await #expect(throws: FlowError.duplicateName("same")) { try await duplicate.run() }
}

@Test(.timeLimit(.minutes(1))) func itemFailureCancelsSiblingAndSkipsQueuedItem() async throws {
  let (started, signal) = AsyncStream<Void>.makeStream()
  let child = Flow().stage("work") { scope in
    switch try scope.integer("index") {
    case 0:
      signal.finish()
      try await Task.sleep(for: .seconds(5))
      Issue.record("sibling was not cancelled")
    case 1:
      for await _ in started {}
      throw ExampleFailure.stopped
    default: Issue.record("ran a queued item after failure")
    }
  }
  let flow = Flow().stage("seed") { try $0.set("items", .array(["a", "b", "c"])) }
    .mapItems("work", from: "items", to: "out", concurrency: 2, child: child)
    .stage("join") { _ in Issue.record("joined after failure") }
  guard case .failed(let failure) = try await flow.session(revision: "1").start()
  else {
    Issue.record("expected failure")
    return
  }
  #expect(failure.stageID == "work~1")
  #expect(failure.cause is ExampleFailure)
  #expect(failure.partialRun.state["out"] == nil)
}

@Test func stageLimitAppliesAcrossWorkersAndRestart() async throws {
  let child = Flow().question("ask") {
    try $0.read("item")
  } receive: { scope, value in
    try scope.set("answer", value)
    return .accept
  }
  // seed + map + two item entries + two question stages = six visits.
  let flow = Flow().stage("seed") { try $0.set("items", .array([1, 2])) }
    .mapItems("batch", from: "items", to: "out", concurrency: 2, child: child)
    .stage("join") { _ in Issue.record("budget reset") }
  guard case .waiting(let first) = try await flow.session(revision: "1", maxStages: 6).start()
  else {
    Issue.record("first wait missing")
    return
  }
  let restored = try flow.restore(first.checkpoint, revision: "1")
  guard case .waiting(let second) = try await restored.resume(waitID: first.id, answer: "one")
  else {
    Issue.record("second wait missing")
    return
  }
  let final = try flow.restore(second.checkpoint, revision: "1")
  guard case .failed(let failure) = try await final.resume(waitID: second.id, answer: "two")
  else {
    Issue.record("missing stage limit")
    return
  }
  #expect(failure.cause as? FlowError == .stageLimit(6))
  #expect(failure.stageID == "join")
}

@Test func twoSiblingQuestionsKeepTheirIdentityAndParentSnapshot() async throws {
  let calls = OSAllocatedUnfairLock(initialState: 0)
  let branch = Flow().question("ask") { scope in
    calls.withLock { $0 += 1 }
    try scope.set("before", 1)
    return try scope.read("answer")
  } receive: { scope, reply in
    #expect(try scope.integer("before") == 1)
    #expect(try scope.read("answer") == "parent")
    #expect(throws: FlowError.missing("runs.a.answer")) { try scope.read("runs.a.answer") }
    try scope.set("answer", reply)
    return reply == "bad" ? .refuse("wrong") : .accept
  }
  let flow = Flow().stage("seed") { try $0.set("answer", "parent") }
    .fork(flows: [("a", branch), ("b", branch)], policy: .bestEffort)
  guard case .waiting(let first) = try await flow.session(revision: "1").start()
  else {
    Issue.record("missing first question")
    return
  }
  #expect(first.path == ["a", "ask"])
  let next = try flow.restore(first.checkpoint, revision: "1")
  guard case .waiting(let refused) = try await next.resume(waitID: first.id, answer: "bad")
  else {
    Issue.record("invalid answer accepted")
    return
  }
  #expect(refused.checkpoint == first.checkpoint)
  #expect(refused.refusal == "wrong")
  guard case .waiting(let second) = try await next.resume(waitID: first.id, answer: false)
  else {
    Issue.record("missing second question")
    return
  }
  #expect(second.path == ["b", "ask"])
  #expect(second.id != first.id)
  #expect(second.prompt == first.prompt)
  #expect(second.previousWaitID == first.id)
  #expect(second.history?.children["a"]?.state["answer"] == false)
  let final = try flow.restore(second.checkpoint, revision: "1")
  await #expect(throws: SessionError.staleWait) {
    try await final.resume(waitID: first.id, answer: 1)
  }
  guard
    case .completed(let run, let issues) = try await final.resume(waitID: second.id, answer: .null)
  else {
    Issue.record("expected completion")
    return
  }
  #expect(issues.isEmpty)
  #expect(run.state["answer"] == "parent")
  #expect(
    run.state["runs"]
      == .object([
        "a": .object(["before": 1, "answer": false]), "b": .object(["before": 1, "answer": .null]),
      ]))
  #expect(calls.withLock { $0 } == 2)
}

@Test func failedQuestionWritesSurviveAlongsideCompletedSibling() async throws {
  let first = Flow().question("ask") { scope in
    try scope.set("pending", true)
    return "go"
  } receive: { scope, reply in
    try scope.set("answer", reply)
    throw ExampleFailure.stopped
  }
  let other = Flow().stage("done") { try $0.set("ok", true) }
  let flow = Flow().fork(flows: [("a", first), ("b", other)], policy: .failFast)
    .stage("join") { _ in Issue.record("joined after failure") }
  guard case .waiting(let wait) = try await flow.session(revision: "1").start()
  else {
    Issue.record("expected wait")
    return
  }
  let session = try flow.restore(wait.checkpoint, revision: "1")
  guard case .failed(let failure) = try await session.resume(waitID: wait.id, answer: true)
  else {
    Issue.record("expected failure")
    return
  }
  let saved: State = ["pending": true, "answer": true]
  #expect(
    failure.partialRun.state == [
      "runs": .object(["a": .object(saved), "b": .object(["ok": true])])
    ])
  #expect(failure.partialRun.children["a"]?.state == saved)
  #expect(failure.partialRun.children["a"]?.record.commitLog.count == 1)
  #expect(failure.cause is ExampleFailure)
}
