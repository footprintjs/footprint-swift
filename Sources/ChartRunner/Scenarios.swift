// Test-only host. It sees the request first and a reply only after the harness
// checks a prompt. No fixture files or expected answers cross this boundary.
import Footprint
import Foundation
import os

private struct Start: Decodable {
  let kind: String
  let input: Value?
  let patch: [Value]?
  let policy: String?
  let checkpoint: Data?
}

private struct Reply: Decodable {
  let id: UUID
  let answer: Value
}

private struct Pause: Encodable {
  let prompt: Value
  let id: UUID
  let checkpoint: Data
  let history: Run?
  let calls: [Int]
}

private struct ResultRow: Encodable {
  let terminal: String
  let state: State
  let record: Record
  let calls: [Int]
  let joinVisits: Int
  let issues: [String]
}

enum ProbeError: Error { case invalidRequest, intentional }

private struct Visits: Sendable {
  let counts = OSAllocatedUnfairLock(initialState: [0, 0, 0, 0])

  func visit(_ index: Int) { counts.withLock { $0[index] += 1 } }
  var calls: [Int] { counts.withLock { Array($0.prefix(3)) } }
  var joins: Int { counts.withLock { $0[3] } }
}

private func build(_ request: Start, _ visits: Visits) throws -> Flow {
  switch request.kind {
  case "arithmetic":
    guard case .int(let n)? = request.input else { throw ProbeError.invalidRequest }
    let (triple, overflow) = n.multipliedReportingOverflow(by: 3)
    guard !overflow else { throw ProbeError.invalidRequest }
    return Flow().stage("triple") { try $0.set("triple", .int(triple)) }
      .stage("add") { scope in
        let (value, overflow) = try scope.integer("triple").addingReportingOverflow(3)
        guard !overflow else { throw ProbeError.invalidRequest }
        try scope.set("add", .int(value))
      }
  case "approval":
    guard case .int(let n)? = request.input else { throw ProbeError.invalidRequest }
    return Flow().stage("seed") { scope in
      visits.visit(0)
      try scope.set("n", .int(n))
    }.question("ask") { scope in
      visits.visit(1)
      return .object(["n": try scope.read("n")])
    } receive: { scope, answer in
      visits.visit(2)
      try scope.set("answer", answer)
      return .accept
    }
  case "mount":
    guard case .array(let items)? = request.input, let patch = request.patch else {
      throw ProbeError.invalidRequest
    }
    let policy: ArrayMerge
    switch request.policy {
    case "concat": policy = .append
    case "replace": policy = .replace
    default: throw ProbeError.invalidRequest
    }
    let child = Flow().stage("patch") { try $0.set("items", .array(patch)) }
    return Flow().stage("seed") { try $0.set("items", .array(items)) }
      .subflow("child", child: child, input: [:], output: ["items": "items"], arrayMerge: policy)
  case "failure":
    let seed = Flow().stage("seed") { try $0.set("n", 1) }
    let branches = [
      Stage("a") { scope in
        try scope.set("partial", 1)
        throw ProbeError.intentional
      },
      Stage("b") { try $0.set("ok", true) },
    ]
    let fork: Flow
    switch request.policy {
    case "strict": fork = seed.fork(branches, policy: .failFast)
    case "best": fork = seed.fork(branches, policy: .bestEffort)
    case "default": fork = seed.fork(branches)
    default: throw ProbeError.invalidRequest
    }
    return fork.stage("join") { scope in
      visits.visit(3)
      try scope.set("joined", true)
    }
  default: throw ProbeError.invalidRequest
  }
}

func send<T: Encodable>(_ row: T) throws {
  var data = try JSONEncoder().encode(row)
  data.append(10)
  FileHandle.standardOutput.write(data)
}

func runScenario() async throws {
  guard let line = readLine() else { throw ProbeError.invalidRequest }
  let start = try JSONDecoder().decodeFootprint(Start.self, from: Data(line.utf8))
  let visits = Visits()
  let flow = try build(start, visits)
  let session: FlowSession
  if let checkpoint = start.checkpoint {
    session = try flow.restore(checkpoint, revision: "scenarios-1")
  } else {
    session = flow.session(revision: "scenarios-1")
  }
  var outcome = try await session.start()
  while case .waiting(let wait) = outcome {
    try send(
      Pause(
        prompt: wait.prompt, id: wait.id, checkpoint: wait.checkpoint,
        history: wait.history, calls: visits.calls))
    guard let line = readLine() else { return }
    let reply = try JSONDecoder().decodeFootprint(Reply.self, from: Data(line.utf8))
    outcome = try await session.resume(waitID: reply.id, answer: reply.answer)
  }
  switch outcome {
  case .completed(let run, let issues):
    try send(
      ResultRow(
        terminal: "complete", state: run.state, record: run.record,
        calls: visits.calls, joinVisits: visits.joins, issues: issues.map(\.stageID)))
  case .failed(let failure):
    guard case ProbeError.intentional = failure.cause, failure.stageID == "a" else {
      throw failure.cause
    }
    try send(
      ResultRow(
        terminal: "failed", state: failure.partialRun.state,
        record: failure.partialRun.record, calls: visits.calls,
        joinVisits: visits.joins, issues: failure.issues.map(\.stageID)))
  case .waiting: throw ProbeError.invalidRequest
  }
}
