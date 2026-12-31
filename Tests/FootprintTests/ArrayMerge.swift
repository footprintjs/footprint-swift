import Footprint
import Testing

private func mergeBox(_ base: Value, _ patch: State) async throws -> Run {
  try await Flow()
    .stage("seed") { try $0.set("box", base) }
    .stage("patch") { try $0.merge("box", patch) }
    .run()
}

@Test func arrayMergeCopiesNewListsAndClearsOnlyThePatchedField() async throws {
  let base: State = [
    "scalar": 3, "empty": .array([]),
    "group": .object(["list": .array([1, 2]), "keep": true]),
  ]
  let patch: State = [
    "new": .array([1, 1, 2]), "scalar": .array([4, 4]), "empty": .array([4, 4]),
    "group": .object(["list": .array([])]),
  ]
  let run = try await mergeBox(.object(base), patch)
  let expected: State = [
    "new": .array([1, 1, 2]), "scalar": .array([4, 4]), "empty": .array([4]),
    "group": .object(["list": .array([]), "keep": true]),
  ]
  #expect(run.state == ["box": .object(expected)])
  let commit = try #require(run.record.commitLog.last)
  #expect(commit.updates == ["box": .object(patch)])
  #expect(commit.overwrite == nil)
  #expect(commit.trace.map(\.verb) == [.merge])
  #expect(commit.trace.first?.readKeys == [])
}

@Test func arrayMergeUsesJSONEqualityInFirstSeenOrder() async throws {
  let item = Value.object(["n": 1])
  let pair = Value.array([2])
  let old: [Value] = [1, 1, true, .null, "1", 0, "\u{E9}", item, pair]
  let added: [Value] = [
    .double(1.0), .double(-0.0), true, .null, "1", "e\u{301}", "\u{E9}", false,
    item, pair, .double(0.25), .double(0.25), .int(Int.max), .double(Double(Int.max)),
  ]
  let run = try await mergeBox(.object(["a": .array(old)]), ["a": .array(added)])
  guard case .object(let box) = run.state["box"], case .array(let result) = box["a"] else {
    Issue.record("missing list")
    return
  }
  let expected: [Value] = [
    1, true, .null, "1", 0, "\u{E9}", item, pair, "e\u{301}", false,
    item, pair, .double(0.25), .int(Int.max), .double(Double(Int.max)),
  ]
  #expect(result == expected)
  let strings = result.compactMap { value -> [UInt8]? in
    guard case .string(let text) = value else { return nil }
    return Array(text.utf8)
  }
  #expect(strings == [[49], [195, 169], [101, 204, 129]])
}

@Test func arrayMergeKeepsNumberedFieldsAndRecursesAtMatchingIndices() async throws {
  let direct = try await mergeBox(.array([1, 2]), ["extra": 3])
  #expect(direct.state["box"] == .object(["0": 1, "1": 2, "extra": 3]))
  let nested = try await mergeBox(
    .object(["a": .array([.object(["x": 1]), 2])]),
    ["a": .object(["0": .object(["y": 2]), "1": 4])])
  let fields: State = ["0": .object(["x": 1, "y": 2]), "1": 4]
  #expect(nested.state["box"] == .object(["a": .object(fields)]))
  let scalar = try await mergeBox(true, ["extra": 3])
  #expect(scalar.state["box"] == .object(["extra": 3]))
}

@Test func arrayMergeRejectsAmbiguousIndexedKeysBeforeWriting() async throws {
  let old = Value.array([.object(["\u{E9}": 1])])
  let run = try await Flow()
    .stage("seed") { try $0.set("box", .object(["a": old])) }
    .stage("patch") { scope in
      do {
        try scope.merge("box", ["a": .object(["0": .object(["e\u{301}": 2])])])
        Issue.record("ambiguous keys accepted")
      } catch FlowError.typeMismatch { }
    }.run()
  #expect(run.state["box"] == .object(["a": old]))
  #expect(run.record.commitLog.last?.trace.isEmpty == true)
}

@Test func arrayMergeMaterializesRepeatedWritesAndPreservesAPendingPatch() async throws {
  let flow = Flow()
    .stage("seed") { scope in
      try scope.set("box", .object(["a": .array([1, 1])]))
      try scope.merge("box", ["a": .array([2, 2])])
    }
    .question("review") { scope in
      try scope.merge("box", ["a": .array([])])
      return "ok"
    } receive: { _, _ in .accept }
  guard case .waiting(let wait) = try await flow.session(revision: "v2").start() else {
    Issue.record("no pause")
    return
  }
  let initial = Value.object(["a": .array([1, 2])])
  #expect(wait.history?.record.commitLog.first?.overwrite?["box"] == initial)
  #expect(wait.history?.record.commitLog.first?.trace.map(\.verb) == [.set])
  #expect(throws: SessionError.changedFlow) { try flow.restore(wait.checkpoint, revision: "v3") }
  let session = try flow.restore(wait.checkpoint, revision: "v2")
  guard case .completed(let run, _) = try await session.resume(waitID: wait.id, answer: true) else {
    Issue.record("no result")
    return
  }
  let cleared = Value.object(["a": .array([])])
  #expect(run.record.initialState["box"] == initial)
  #expect(run.state["box"] == cleared)
  #expect(run.record.commitLog.first?.updates?["box"] == cleared)
}
