import Footprint
import Testing
import os

@Test func lazyDefinitionRebuiltOnceEvenWhenRestoredAnswerIsRefused() async throws {
  let loads = OSAllocatedUnfairLock(initialState: 0)
  let prompts = OSAllocatedUnfairLock(initialState: 0)
  let child = Flow().question("ask") { _ in
    prompts.withLock { $0 += 1 }
    return "ok"
  } receive: { scope, reply in
    try scope.set("value", reply)
    return reply == "wrong" ? .refuse("no") : .accept
  }
  let flow = Flow().lazySubflow("load", input: [:], output: ["result": "value"]) {
    loads.withLock { $0 += 1 }
    return child
  }
  #expect(loads.withLock { $0 } == 0)
  guard case .waiting(let wait) = try await flow.session(revision: "1").start()
  else {
    Issue.record("expected wait")
    return
  }
  let session = try flow.restore(wait.checkpoint, revision: "1")
  #expect(loads.withLock { $0 } == 1)
  guard case .waiting(let refused) = try await session.resume(waitID: wait.id, answer: "wrong")
  else {
    Issue.record("invalid approval")
    return
  }
  #expect(refused.id == wait.id)
  guard case .completed(let run, _) = try await session.resume(waitID: wait.id, answer: "right")
  else {
    Issue.record("missing result")
    return
  }
  #expect(run.state["result"] == "right")
  #expect(prompts.withLock { $0 } == 1)
  #expect(loads.withLock { $0 } == 2)
}

@Test func changedLazyWiringAndArrayPolicyRejectOldWait() async throws {
  func make(_ name: String, _ policy: ArrayMerge) -> Flow {
    Flow().lazySubflow("load", input: [:], output: [:], arrayMerge: policy) {
      Flow().question(name) { _ in
        "ok"
      } receive: { _, _ in
        Issue.record("delivered an answer to a changed flow")
        return .accept
      }
    }
  }
  guard case .waiting(let saved) = try await make("ask", .append).session(revision: "1").start()
  else {
    Issue.record("missing wait")
    return
  }
  #expect(throws: SessionError.changedFlow) {
    try make("ask", .replace).restore(saved.checkpoint, revision: "1")
  }
  let changed = try make("different", .append).restore(saved.checkpoint, revision: "1")
  await #expect(throws: SessionError.changedFlow) {
    try await changed.resume(waitID: saved.id, answer: 1)
  }
}

@Test func lazyArrayAppendPreservesNestedReplacement() async throws {
  let flow = Flow().stage("seed") { scope in
    try scope.set("items", .array([1]))
    try scope.set("box", .object(["items": .array([1])]))
  }.lazySubflow("map", input: [:], output: ["items": "items", "box": "box"], arrayMerge: .append) {
    Flow().stage("patch") { scope in
      try scope.set("items", .array([2]))
      try scope.set("box", .object(["items": .array([2])]))
    }
  }
  let result = try await flow.run()
  #expect(result.state["items"] == .array([1, 2]))
  #expect(result.state["box"] == .object(["items": .array([2])]))
}
