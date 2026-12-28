import Footprint
import Foundation
import Testing

@Test func concurrentRunsAreIndependent() async throws {
  let flow = Flow().stage("load") { try $0.set("input", 3) }
    .stage("double") { scope in
      let count = try scope.integer("input")
      await Task.yield()
      try scope.set("total", .int(2 * count))
    }
  async let first = flow.run()
  async let second = flow.run()
  let (a, b) = try await (first, second)
  #expect(a == b)
  #expect(a.state["total"] == 6)
  #expect(a.record.commitLog.map(\.runtimeStageId) == ["load#0", "double#1"])
}

@Test(.timeLimit(.minutes(1))) func stageCanSuspendAndResumeInMemory() async throws {
  let (ready, signal) = AsyncStream<Void>.makeStream()
  let (answers, reply) = AsyncStream<Int>.makeStream()
  let flow = Flow()
    .stage("review") { scope in
      try scope.set("pending", true)
      signal.finish()
      for await answer in answers {
        #expect(try scope.read("pending") == true)
        try scope.set("answer", .int(answer))
        break
      }
    }
    .stage("save") { scope in
      let answer = try scope.read("answer")
      try scope.set("saved", answer)
    }

  let task = Task { try await flow.run() }
  for await _ in ready {}
  reply.yield(42)
  reply.finish()
  let result = try await task.value
  #expect(result.state["saved"] == 42)
  #expect(result.record.commitLog.count == 2)
  #expect(result.record.commitLog.first?.trace.last?.readKeys == ["pending"])
}

@Test(.timeLimit(.minutes(1))) func cancellationStopsBeforeTheNextStage() async throws {
  let (ready, signal) = AsyncStream<Void>.makeStream()
  let (wait, gate) = AsyncStream<Void>.makeStream()
  let flow = Flow().stage("wait") { scope in
    try scope.set("pending", true)
    signal.finish()
    for await _ in wait {}
  }.stage("publish") { _ in
    Issue.record("A cancelled flow reached the next stage")
  }
  let task = Task { try await flow.run() }
  for await _ in ready {}
  task.cancel()
  gate.finish()
  await #expect(throws: CancellationError.self) { try await task.value }
}

@Test(.timeLimit(.minutes(1))) func bothForkTasksCanStartBeforeEitherFinishes() async throws {
  let (left, signalLeft) = AsyncStream<Void>.makeStream()
  let (right, signalRight) = AsyncStream<Void>.makeStream()
  let flow = Flow().stage("seed") { try $0.set("n", 10) }.fork([
    Stage("left") { scope in
      signalLeft.finish()
      for await _ in right {}
      let n = try scope.integer("n")
      try scope.set("n", .int(n + 1))
    },
    Stage("right") { scope in
      signalRight.finish()
      for await _ in left {}
      let n = try scope.integer("n")
      try scope.set("n", .int(n + 2))
    },
  ]).stage("join") { scope in
    let total = try scope.integer("runs.left.n") + scope.integer("runs.right.n")
    try scope.set("sum", .int(total))
  }
  let run = try await flow.run()
  #expect(run.state["n"] == 10)
  #expect(run.state["sum"] == 23)
  #expect(run.record.commitLog.last?.trace.first?.readKeys == ["runs"])
}

@Test func readOnlyForkLeavesNoEmptyContainers() async throws {
  let run = try await Flow().fork([Stage("a") { _ in }, Stage("b") { _ in }]).run()
  #expect(run.state.isEmpty)
  #expect(run.record.commitLog.count == 4)
}

@Test func forkFailureSkipsJoin() async {
  let flow = Flow().fork([
    Stage("fail") { _ in throw FlowError.missing("required") },
    Stage("other") { try $0.set("ok", true) },
  ]).stage("join") { _ in Issue.record("Failed branch reached the join") }
  await #expect(throws: FlowError.missing("required")) { try await flow.run() }
}

@Test func loopBudgetIsGlobal() async {
  let child = Flow().stage("tick") { _ in }.repeatUntil("again", loopTo: "tick") { _ in false }
  let flow = Flow().subflow("cycle", child: child, input: [:], output: [:])
  await #expect(throws: FlowError.stageLimit(5)) { try await flow.run(maxStages: 5) }
}

@Test func rejectsInvalidWiringBeforeRunningClosures() async {
  let start = Flow().stage("load") { _ in Issue.record("Executed an invalid chart") }
  let duplicate = start.stage("load") { _ in }
  let missing = start.repeatUntil("check", loopTo: "missing") { _ in true }
  await #expect(throws: FlowError.duplicateName("load")) { try await duplicate.run() }
  await #expect(throws: FlowError.invalidTarget("missing")) { try await missing.run() }
}

@Test func repeatedWritesKeepTheFinalValueAndNullIsPresent() async throws {
  let flow = Flow().stage("edit") { scope in
    try scope.set("items", .array([1]))
    try scope.append("items", [2])
    try scope.set("temp", false)
    try scope.delete("temp")
    try scope.set("present", .null)
  }
  let run = try await flow.run()
  #expect(run.state["temp"] == nil)
  #expect(run.state["present"] == .null)
  #expect(run.state["items"] == .array([1, 2]))
  #expect(run.record.commitLog[0].trace.map(\.verb) == [.set, .delete, .set])
  #expect(run.record.commitLog[0].overwrite?["items"] == .array([1, 2]))
}
