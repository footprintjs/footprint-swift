import Footprint
import Foundation
import Testing

private func review() -> Flow {
  Flow().stage("seed") { scope in
    try scope.set("draft", .null)
    try scope.set("price", .double(12.0))
  }.question("ask") { scope in
    try scope.delete("draft")
    try scope.set("pending", true)
    return try scope.read("price")
  } receive: { scope, answer in
    #expect(try scope.read("pending") == true)
    if answer == "wrong" {
      try scope.set("leak", true)
      return .refuse("wrong_order")
    }
    try scope.set("approved", answer)
    return .accept
  }
}

@Test func restoreRefusalAndNull() async throws {
  let flow = review()
  let session = flow.session(revision: "1")
  guard case .waiting(let saved) = try await session.start() else {
    Issue.record("expected wait")
    return
  }
  #expect(saved.history?.state["draft"] == .null)
  #expect(saved.history?.state["pending"] == nil)
  let restored = try flow.restore(saved.checkpoint, revision: "1")
  guard case .waiting(let shown) = try await restored.start() else {
    Issue.record("lost original prompt")
    return
  }
  #expect(shown.prompt == .double(12))
  #expect(shown.id == saved.id)
  #expect(shown.history == nil)
  await #expect(throws: SessionError.staleWait) {
    try await restored.resume(waitID: UUID(), answer: false)
  }
  guard case .waiting(let refused) = try await restored.resume(waitID: saved.id, answer: "wrong")
  else {
    Issue.record("wrong order accepted")
    return
  }
  #expect(refused.refusal == "wrong_order")
  #expect(refused.checkpoint == saved.checkpoint)
  #expect(refused.id == saved.id)
  guard case .completed(let run, _) = try await restored.resume(waitID: saved.id, answer: .null)
  else {
    Issue.record("null lost")
    return
  }
  #expect(run.state == ["approved": .null, "price": .double(12), "pending": true])
  #expect(run.record.initialState == saved.history?.state)
  #expect(run.record.commitLog.map(\.runtimeStageId) == ["ask#1"])
  #expect(run.record.commitLog.first?.trace.last?.readKeys == ["price", "pending"])
  await #expect(throws: SessionError.inactive) {
    try await restored.resume(waitID: saved.id, answer: false)
  }
}

@Test func nestedQuestionsPreserveChildStateWithoutRepeatingWork() async throws {
  let child = Flow()
    .question("check") {
      try $0.read("value")
    } receive: { scope, reply in
      try scope.set("value", reply)
      return .accept
    }
    .repeatUntil("test", loopTo: "check") { try $0.integer("value") == 2 }
  let flow = Flow()
    .stage("start") { try $0.set("n", 0) }
    .subflow("nested", child: child, input: ["value": "n"], output: ["total": "value"])
    .stage("finish") { try $0.set("joined", true) }
  guard case .waiting(let first) = try await flow.session(revision: "1").start()
  else {
    Issue.record("missing initial wait")
    return
  }
  #expect(first.path == ["nested", "check"])
  #expect(first.prompt == 0)
  #expect(first.history?.children["nested"]?.state == ["value": 0])
  let secondProcess = try flow.restore(first.checkpoint, revision: "1")
  guard case .waiting(let second) = try await secondProcess.resume(waitID: first.id, answer: 1)
  else {
    Issue.record("missing repeated question")
    return
  }
  #expect(second.id != first.id)
  #expect(second.runID == first.runID)
  #expect(second.previousWaitID == first.id)
  #expect(second.generation == 2)
  #expect(second.prompt == 1)
  #expect(
    second.history?.children["nested"]?.record.commitLog.map(\.runtimeStageId)
      == ["nested/check#2", "nested/test#3"])
  let last = try flow.restore(second.checkpoint, revision: "1")
  await #expect(throws: SessionError.staleWait) {
    try await last.resume(waitID: first.id, answer: 2)
  }
  guard case .completed(let result, _) = try await last.resume(waitID: second.id, answer: 2)
  else {
    Issue.record("expected completion")
    return
  }
  #expect(result.state == ["n": 0, "total": 2, "joined": true])
  #expect(result.record.commitLog.map(\.runtimeStageId) == ["nested#1", "nested#1", "finish#6"])
  #expect(result.record.commitLog.first?.trace.first?.readKeys == ["n"])
  #expect(result.children["nested"]?.record.initialState == ["value": 1])
  #expect(
    result.children["nested"]?.record.commitLog.map(\.runtimeStageId)
      == ["nested/check#4", "nested/test#5"])
}

@Test func incompatibleOrCorruptSavesAreRejected() async throws {
  let flow = review()
  guard case .waiting(let saved) = try await flow.session(revision: "1").start()
  else {
    Issue.record("expected wait")
    return
  }
  var bytes = saved.checkpoint
  bytes[bytes.count - 1] ^= 1
  #expect(throws: SessionError.invalidCheckpoint) { try flow.restore(bytes, revision: "1") }
  #expect(throws: SessionError.invalidCheckpoint) { try flow.restore(Data(), revision: "1") }
  #expect(throws: SessionError.changedFlow) { try flow.restore(saved.checkpoint, revision: "2") }
  let changed = flow.stage("new") { _ in Issue.record("restore ran an action") }
  #expect(throws: SessionError.changedFlow) { try changed.restore(saved.checkpoint, revision: "1") }
}

@Test(.timeLimit(.minutes(1))) func resumeRejectsDuplicateWhileSuspended() async throws {
  let (ready, signal) = AsyncStream<Void>.makeStream()
  let (wait, done) = AsyncStream<Void>.makeStream()
  let flow = review().stage("next") { _ in
    signal.finish()
    for await _ in wait {}
  }
  let session = flow.session(revision: "1")
  guard case .waiting(let saved) = try await session.start()
  else {
    Issue.record("expected wait")
    return
  }
  let task = Task { try await session.resume(waitID: saved.id, answer: false) }
  for await _ in ready {}
  await #expect(throws: SessionError.inactive) {
    try await session.resume(waitID: saved.id, answer: true)
  }
  await #expect(throws: SessionError.inactive) { try await session.start() }
  done.finish()
  guard case .completed(let result, _) = try await task.value else {
    Issue.record("first answer lost")
    return
  }
  #expect(result.state["approved"] == false)
  #expect(result.record.commitLog.map(\.runtimeStageId) == ["seed#0", "ask#1", "next#2"])
}

@Test func budgetAndEarlierIssueSurviveRestart() async throws {
  let flow = Flow().fork(
    [
      Stage("f") { scope in
        try scope.set("saved", 42)
        throw FlowError.missing("boom")
      }
    ], policy: .bestEffort
  ).question("ask") { _ in
    "approve"
  } receive: { scope, answer in
    try scope.set("decision", answer)
    return .accept
  }.stage("late") { _ in Issue.record("budget reset") }
  guard case .waiting(let saved) = try await flow.session(revision: "1", maxStages: 2).start()
  else {
    Issue.record("expected wait")
    return
  }
  let fresh = try flow.restore(saved.checkpoint, revision: "1")
  guard case .failed(let failure) = try await fresh.resume(waitID: saved.id, answer: true)
  else {
    Issue.record("budget did not apply")
    return
  }
  #expect(failure.cause as? FlowError == .stageLimit(2))
  #expect(failure.issues.map(\.stageID) == ["f"])
  #expect(failure.partialRun.state["decision"] == true)
  #expect(failure.partialRun.state["runs"] == .object(["f": .object(["saved": 42])]))
}

@Test func avoidsStartingAQuestionWithoutASession() async throws {
  let flow = Flow().stage("work") { _ in Issue.record("started without a session") }
    .subflow("child", child: review(), input: [:], output: [:])
  await #expect(throws: SessionError.requiresSession) { try await flow.run() }
}

@Test func separateHistoryContainsEachCommittedStepOnce() async throws {
  let flow = Flow().stage("seed") { try $0.set("n", 1) }
    .question("first") { _ in
      .null
    } receive: { scope, value in
      try scope.set("a", value)
      return .accept
    }.question("second") {
      try $0.read("a")
    } receive: { scope, value in
      try scope.set("b", value)
      return .accept
    }
  let session = flow.session(revision: "1")
  guard case .waiting(let first) = try await session.start(),
    case .waiting(let next) = try await session.resume(waitID: first.id, answer: 8)
  else {
    Issue.record("questions out of order")
    return
  }
  #expect(first.history?.record.commitLog.map(\.runtimeStageId) == ["seed#0"])
  #expect(next.history?.record.initialState == first.history?.state)
  #expect(next.history?.record.commitLog.map(\.runtimeStageId) == ["first#1"])
  #expect(next.prompt == 8)
  guard case .completed(let run, _) = try await session.resume(waitID: next.id, answer: 9)
  else {
    Issue.record("expected completion")
    return
  }
  #expect(run.record.commitLog.map(\.runtimeStageId) == ["seed#0", "first#1", "second#2"])
}
