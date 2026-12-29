import Footprint
import Testing

@Test func mappedArraysKeepDuplicatesAndOnlyRecordTheirTail() async throws {
  let child = Flow().stage("patch") { try $0.set("list", .array([2, 2])) }
  let seed = Flow().stage("seed") { try $0.set("items", .array([1])) }
  let appended = try await seed.subflow(
    "map", child: child, input: [:],
    output: ["items": "list"], arrayMerge: .append
  ).run()
  let replaced = try await seed.subflow(
    "map", child: child, input: [:],
    output: ["items": "list"], arrayMerge: .replace
  ).run()
  #expect(appended.state["items"] == .array([1, 2, 2]))
  #expect(appended.record.commitLog[1].trace.first?.verb == .append)
  #expect(appended.record.commitLog[1].overwrite?["items"] == .array([2, 2]))
  #expect(replaced.state["items"] == .array([2, 2]))
}

@Test func mapDoesNotTruncateInput() async throws {
  let flow = Flow().stage("seed") { try $0.set("items", .array(["a", "b", "a"])) }
    .mapItems("reviews", from: "items", to: "out", concurrency: 2, child: Flow())
  let run = try await flow.run()
  #expect(
    run.state["out"]
      == .array([
        .object(["index": 0, "item": "a"]),
        .object(["index": 1, "item": "b"]), .object(["index": 2, "item": "a"]),
      ]))
}

@Test func lazyQuestionInBranchResumesOnce() async throws {
  let branch = Flow().lazySubflow("review", input: [:], output: ["answer": "answer"]) {
    Flow().question("ask") { _ in
      "ready"
    } receive: { scope, answer in
      try scope.set("answer", answer)
      return .accept
    }
  }
  let flow = Flow().fork(flows: [("a", branch)], policy: .bestEffort)
  guard case .waiting(let wait) = try await flow.session(revision: "1").start()
  else {
    Issue.record("expected a question")
    return
  }
  let session = try flow.restore(wait.checkpoint, revision: "1")
  guard case .completed(let run, _) = try await session.resume(waitID: wait.id, answer: false)
  else {
    Issue.record("expected completion")
    return
  }
  #expect(run.state == ["runs": .object(["a": .object(["answer": false])])])
}
@Test func nestedBranchesWithOrderedItemsSurviveEveryRestart() async throws {
  let ask = Flow().question("review") {
    try $0.read("item")
  } receive: { scope, reply in
    try scope.set("answer", reply)
    return .accept
  }
  let items = Flow().mapItems("batch", from: "items", to: "out", concurrency: 2, child: ask)
  let root = Flow().stage("start") { try $0.set("items", .array(["x", "x", "y"])) }
    .fork(flows: [
      ("reviewers", items), ("other", Flow().stage("once") { try $0.set("done", true) }),
    ])
  var step = try await root.session(revision: "v").start()
  var seen = Set<String>()
  for i in 0..<3 {
    guard case .waiting(let wait) = step else {
      Issue.record("missing item \(i)")
      return
    }
    #expect(wait.generation == i + 1)
    #expect(wait.path == ["reviewers", "batch~\(i)", "review"])
    #expect(seen.insert(wait.id.uuidString).inserted)
    let restored = try root.restore(wait.checkpoint, revision: "v")
    step = try await restored.resume(waitID: wait.id, answer: .int(i + 1))
  }
  guard case .completed(let run, _) = step else {
    Issue.record("did not finish")
    return
  }
  #expect(run.children["other"]?.state == ["done": true])
  #expect(
    run.children["reviewers"]?.state["out"]
      == .array([
        .object(["index": 0, "item": "x", "answer": 1]),
        .object(["index": 1, "item": "x", "answer": 2]),
        .object(["index": 2, "item": "y", "answer": 3]),
      ]))
  #expect(run.state["out"] == nil)
}

@Test func appendIntoAbsentArrayAndRejectWrongBase() async throws {
  let child = Flow().stage("patch") { try $0.set("values", .array([.null, 2])) }
  let created = try await Flow().subflow(
    "patch", child: child, input: [:], output: ["items": "values"],
    arrayMerge: .append
  ).run()
  #expect(created.state["items"] == .array([.null, 2]))
  let wrong = Flow().stage("seed") { try $0.set("items", .null) }
    .subflow("patch", child: child, input: [:], output: ["items": "values"], arrayMerge: .append)
  await #expect(throws: FlowError.typeMismatch("items")) { try await wrong.run() }
}
@Test func repeatedBatchAndForkKeepDistinctChildRecords() async throws {
  let question = Flow().question("ask") {
    try $0.read("item")
  } receive: { scope, reply in
    try scope.set("answer", reply)
    return .accept
  }
  let branch = Flow().stage("copy") { scope in
    try scope.set("answers", scope.read("out"))
  }
  let chart = Flow().stage("seed") { try $0.set("items", .array(["x"])) }
    .mapItems("work", from: "items", to: "out", concurrency: 1, child: question)
    .fork(flows: [("archive", branch)])
    .repeatUntil("again", loopTo: "work") { scope in
      guard case .array(let rows) = try scope.read("out"), case .object(let row)? = rows.first
      else { throw FlowError.missing("out") }
      return row["answer"] == "final"
    }
  guard case .waiting(let first) = try await chart.session(revision: "1").start() else {
    Issue.record("missing first iteration")
    return
  }
  let secondSession = try chart.restore(first.checkpoint, revision: "1")
  guard
    case .waiting(let second) = try await secondSession.resume(waitID: first.id, answer: "first")
  else {
    Issue.record("old records prevented another pass")
    return
  }
  #expect(second.id != first.id)
  let finalSession = try chart.restore(second.checkpoint, revision: "1")
  guard
    case .completed(let run, _) = try await finalSession.resume(waitID: second.id, answer: "final")
  else {
    Issue.record("missing second iteration")
    return
  }
  #expect(run.children.count == 4)
  #expect(run.children["work~0"]?.state["answer"] == "first")
  #expect(run.state["out"] == .array([.object(["item": "x", "index": 0, "answer": "final"])]))
  #expect(
    run.state["runs"] == .object(["archive": .object(["answers": try #require(run.state["out"])])]))
}
