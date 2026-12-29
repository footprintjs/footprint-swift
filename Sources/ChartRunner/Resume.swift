import Footprint
import Foundation
import os

private struct Counts: Sendable, Encodable {
  var seed = 0
  var answered = 0
  var sibling = 0
  var failed = 0
  var join = 0
}

private struct Suspended: Encodable {
  let terminal = "paused"
  let prompt: Value
  let save: Data
  let calls: Counts
}

private struct Finished: Encodable {
  let terminal = "complete"
  let calls: Counts
  let state: State
  let record: Record
  let children: [String: Run]
  let issues: [String]
}

private func chart(_ request: State, _ counts: OSAllocatedUnfairLock<Counts>) throws -> Flow {
  guard case .string(let kind)? = request["kind"] else { throw ProbeError.invalidRequest }
  let items = request["items"]
  let seed = Flow().stage("seed") { scope in
    counts.withLock { $0.seed += 1 }
    if let items { try scope.set("items", items) } else { try scope.set("answer", "parent") }
  }
  @Sendable func review(_ prompt: @escaping Handler<Value>) -> Flow {
    Flow().question(
      "ask", prompt: prompt,
      receive: { scope, answer in
        try scope.set("answer", answer)
        counts.withLock { $0.answered += 1 }
        if kind == "branch-failure" {
          counts.withLock { $0.failed += 1 }
          throw ProbeError.intentional
        }
        return .accept
      })
  }
  let flow: Flow
  switch kind {
  case "lazy-child":
    flow = seed.lazySubflow("sub", input: [:], output: ["answer": "answer"]) {
      review { _ in "child" }
    }
  case "parallel-items":
    let child = review { try $0.read("item") }
    flow = seed.mapItems("each", from: "items", to: "out", concurrency: 2, child: child)
  case "branch-write", "branch-failure":
    let first = review { scope in
      try scope.set("before", 1)
      return "review"
    }
    let other = Flow().stage("done") { scope in
      counts.withLock { $0.sibling += 1 }
      try scope.set("done", true)
    }
    flow = seed.fork(
      flows: [("a", first), ("b", other)],
      policy: request["policy"] == "best" ? .bestEffort : .failFast)
  default: throw ProbeError.invalidRequest
  }
  return flow.stage("join") { scope in
    counts.withLock { $0.join += 1 }
    try scope.set("joined", true)
  }
}

func runResume(_ first: String) async throws {
  let request = try JSONDecoder().decodeFootprint(State.self, from: Data(first.utf8))
  let counts = OSAllocatedUnfairLock(initialState: Counts())
  let flow = try chart(request, counts)
  let session: FlowSession
  if let save = request["save"] {
    guard case .string(let encoded) = save, let bytes = Data(base64Encoded: encoded) else {
      throw ProbeError.invalidRequest
    }
    session = try flow.restore(bytes, revision: "resume-1")
  } else {
    session = flow.session(revision: "resume-1")
  }
  var outcome = try await session.start()
  var answer = request["answer"]
  while case .waiting(let wait) = outcome {
    if answer == nil {
      try send(Suspended(prompt: wait.prompt, save: wait.checkpoint, calls: counts.withLock { $0 }))
      guard let line = readLine() else { return }
      answer = try JSONDecoder().decodeFootprint(State.self, from: Data(line.utf8))["answer"]
    }
    guard let value = answer else { throw ProbeError.invalidRequest }
    answer = nil
    outcome = try await session.resume(waitID: wait.id, answer: value)
  }
  switch outcome {
  case .completed(let run, let issues):
    try send(
      Finished(
        calls: counts.withLock { $0 }, state: run.state, record: run.record,
        children: run.children, issues: issues.map(\.stageID)))
  case .failed(let failure): throw failure.cause
  case .waiting: throw ProbeError.invalidRequest
  }
}
