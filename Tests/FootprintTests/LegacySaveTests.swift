import CryptoKit
import Footprint
import Foundation
import Testing

// Saved by footprint-swift 0.1.0 (8b6416c7), using the chart below.
// The bytes include the original checksum. Keep them independent of today's encoder.
private let pendingReview = """
  0f5QMg8sA3c3w5RpHY3RoilYGdhNXeN8jOBOE2uQWOR7InZlcnNpb24iOjIsInJldmlzaW9uIjoidjEiLCJleGVj
  dXRpb24iOnsiaXNzdWVzIjpbXSwiZ2VuZXJhdGlvbiI6MSwic3BlbnQiOjIsImZyYW1lcyI6W3sicGMiOjEsIm1v
  dW50IjoiIiwicnVuIjp7InN0YXRlIjp7ImJveCI6eyJvYmplY3QiOnsiXzAiOnsiYSI6eyJhcnJheSI6eyJfMCI6
  W3sib2JqZWN0Ijp7Il8wIjp7IsOpIjp7ImludCI6eyJfMCI6MX19fX19LHsiaW50Ijp7Il8wIjoyfX1dfX19fX0s
  Im4iOnsiaW50Ijp7Il8wIjo3fX0sImNvbnRyb2wiOnsib2JqZWN0Ijp7Il8wIjp7Im4iOnsiaW50Ijp7Il8wIjox
  fX19fX19LCJjaGlsZHJlbiI6e319LCJhZGRyZXNzIjoiIn1dLCJsaW1pdCI6MTAwMDAsInBlbmRpbmciOnsiZWRp
  dHMiOnsicm93cyI6W3sicmVhZEtleXMiOlsibiJdLCJwYXRoIjoiY29udHJvbCIsInZlcmIiOiJtZXJnZSJ9LHsi
  cmVhZEtleXMiOlsibiJdLCJwYXRoIjoiYm94IiwidmVyYiI6Im1lcmdlIn1dLCJyZWFkcyI6WyJuIiwiYm94Il0s
  Im92ZXJ3cml0ZSI6e30sInVwZGF0ZXMiOnsiYm94Ijp7Im9iamVjdCI6eyJfMCI6eyJhIjp7Im9iamVjdCI6eyJf
  MCI6eyJleHRyYSI6eyJpbnQiOnsiXzAiOjN9fX19fX19fSwiY29udHJvbCI6eyJvYmplY3QiOnsiXzAiOnsib2si
  OnsiYm9vbCI6eyJfMCI6dHJ1ZX19fX19fSwiY2hhbmdlZCI6eyJib3giOnsib2JqZWN0Ijp7Il8wIjp7ImEiOnsi
  b2JqZWN0Ijp7Il8wIjp7ImV4dHJhIjp7ImludCI6eyJfMCI6M319fX19fX19LCJjb250cm9sIjp7Im9iamVjdCI6
  eyJfMCI6eyJvayI6eyJib29sIjp7Il8wIjp0cnVlfX0sIm4iOnsiaW50Ijp7Il8wIjoxfX19fX19fSwiaWQiOiI1
  MkE2NTAxQy0zNDczLTQwMDEtQjE2NC0zNTkxMDE3MzM3RjAiLCJhZGRyZXNzIjoicmV2aWV3IzEiLCJwcm9tcHQi
  Onsib2JqZWN0Ijp7Il8wIjp7ImEiOnsib2JqZWN0Ijp7Il8wIjp7ImV4dHJhIjp7ImludCI6eyJfMCI6M319fX19
  fX19fSwic3RhZ2UiOiJyZXZpZXciLCJydW5JRCI6IkY5QTVDOTkzLUEwMTgtNDU3Ny04QUMwLTUyMzJFMUM3OEVG
  MSIsImluZGV4IjoyfSwiY2hhcnQiOiJON3VFZENmUzVsOHExR1JWbGtVSXYwM0gwb0JhcHZsb1JGb1dJaGN2VXo4
  PSJ9
  """

private func reviewFlow() -> Flow {
  Flow().stage("seed") { scope in
    try scope.set("n", 7)
    try scope.set("box", .object(["a": .array([.object(["\u{E9}": 1]), 2])]))
    try scope.set("control", .object(["n": 1]))
  }.question("review") { scope in
    _ = try scope.read("n")
    try scope.merge("control", ["ok": true])
    try scope.merge("box", ["a": .object(["extra": 3])])
    return try scope.read("box")
  } receive: { scope, reply in
    if reply == false { return .refuse("retry") }
    try scope.set("reply", reply)
    return .accept
  }
}

// Reapply this chart's published edits with current native merge semantics.
// Reading the resumed state alone would miss a contradictory record.
private func replayReview(_ record: Record) async throws -> State {
  let commit = try #require(record.commitLog.first)
  let replay = try await Flow().stage("seed") { scope in
    for (key, value) in record.initialState { try scope.set(key, value) }
  }.stage("apply") { scope in
    for row in commit.trace {
      switch row.verb {
      case .set:
        let value = try #require(commit.overwrite?[row.path])
        try scope.set(row.path, value)
      case .merge:
        guard case .object(let patch) = commit.updates?[row.path] else {
          Issue.record("Missing object patch")
          return
        }
        try scope.merge(row.path, patch)
      default: Issue.record("Unexpected operation in review")
      }
    }
  }.run()
  return replay.state
}

@Test func releasedCheckpointPreservesPendingAnswerAndReplay() async throws {
  let bytes = try #require(Data(base64Encoded: pendingReview, options: .ignoreUnknownCharacters))
  let flow = reviewFlow()
  #expect(throws: SessionError.changedFlow) { try flow.restore(bytes, revision: "v2") }
  let session = try flow.restore(bytes, revision: "v1")
  guard case .waiting(let first) = try await session.start(),
    case .waiting(let again) = try await session.resume(waitID: first.id, answer: false)
  else {
    Issue.record("Expected the saved question and a retry")
    return
  }
  let oldBox = Value.object(["a": .object(["extra": 3])])
  #expect(first.id.uuidString == "52A6501C-3473-4001-B164-3591017337F0")
  #expect(first.checkpoint == bytes)
  #expect(first.prompt == oldBox)
  #expect(again.id == first.id)
  #expect(again.runID == first.runID)
  #expect(again.generation == first.generation)
  #expect(again.prompt == oldBox)
  #expect(again.refusal == "retry")
  #expect(again.checkpoint == bytes)

  guard case .completed(let run, _) = try await session.resume(waitID: first.id, answer: true) else {
    Issue.record("Expected the original question to accept a reply")
    return
  }
  #expect(run.state == [
    "n": 7, "box": oldBox, "control": .object(["n": 1, "ok": true]), "reply": true,
  ])
  #expect(run.record.commitLog.count == 1)
  let commit = try #require(run.record.commitLog.first)
  #expect(commit.runtimeStageId == "review#1")
  #expect(commit.trace.map(\.path) == ["control", "box", "reply"])
  #expect(commit.trace.map(\.readKeys) == [["n"], ["n"], ["n", "box"]])
  #expect(commit.trace.map(\.verb) == [.merge, .set, .set])
  #expect(commit.overwrite?["box"] == oldBox)
  #expect(commit.updates?["box"] == nil)
  let replayed = try await replayReview(run.record)
  #expect(replayed == run.state)
}

@Test func currentCheckpointKeepsNumberedFieldsAndReplays() async throws {
  let flow = reviewFlow()
  guard case .waiting(let wait) = try await flow.session(revision: "v1").start() else {
    Issue.record("Expected the new question")
    return
  }
  let payload = wait.checkpoint.dropFirst(SHA256.byteCount)
  let envelope = try #require(JSONSerialization.jsonObject(with: payload) as? [String: Any])
  #expect(envelope["version"] as? Int == 3)
  let session = try flow.restore(wait.checkpoint, revision: "v1")
  guard case .completed(let run, _) = try await session.resume(waitID: wait.id, answer: true) else {
    Issue.record("Expected a completed run")
    return
  }
  let fields: State = ["0": .object(["\u{E9}": 1]), "1": 2, "extra": 3]
  #expect(run.state["box"] == .object(["a": .object(fields)]))
  #expect(run.record.commitLog.first?.trace.map(\.verb) == [.merge, .merge, .set])
  let replayed = try await replayReview(run.record)
  #expect(replayed == run.state)
}

@Test func conflictingMergeIsRejectedBeforeAnyAnswer() throws {
  let flow = reviewFlow()
  let bytes = try #require(Data(base64Encoded: pendingReview, options: .ignoreUnknownCharacters))
  let conflict = try editedCheckpoint(bytes) { envelope in
    var root = try #require(envelope["execution"] as? [String: Any])
    var pending = try #require(root["pending"] as? [String: Any])
    var edits = try #require(pending["edits"] as? [String: Any])
    var changed = try #require(edits["changed"] as? [String: Any])
    changed["box"] = changed["control"]
    edits["changed"] = changed
    pending["edits"] = edits
    root["pending"] = pending
    envelope["execution"] = root
  }
  #expect(throws: SessionError.invalidCheckpoint) { try flow.restore(conflict, revision: "v1") }
  let mislabeled = try editedCheckpoint(bytes) { $0["version"] = 3 }
  #expect(throws: SessionError.invalidCheckpoint) { try flow.restore(mislabeled, revision: "v1") }
}

@Test func releasedSiblingRestartsFromTheNextCheckpoint() async throws {
  // Both branches paused in 0.1.0. The second prompt survives a new save.
  let archived = """
    uGlG3zbMoavHMYKvb4J+w2kcJKrYXE3m1Uoo7oOqsVd7InJldmlzaW9uIjoidjEiLCJleGVjdXRpb24iOnsic3Bl
    bnQiOjYsInN0YWdlIjoicnVucyIsImluZGV4IjoyLCJsaW1pdCI6MTAwMDAsImdlbmVyYXRpb24iOjEsImZyYW1l
    cyI6W3sicGMiOjAsImFkZHJlc3MiOiIiLCJtb3VudCI6IiIsInJ1biI6eyJzdGF0ZSI6e30sImNoaWxkcmVuIjp7
    fX19XSwicGFyYWxsZWwiOnsibmV4dCI6MiwiYWRkcmVzc2VzIjpbImxlZnQjMCIsInJpZ2h0IzEiXSwic3VmZml4
    IjoiIiwid2FpdGluZyI6eyIwIjp7Im5hbWUiOiJsZWZ0IiwiZXhlY3V0aW9uIjp7InN0YWdlIjoicmV2aWV3Iiwi
    aW5kZXgiOjIsImxpbWl0IjoxMDAwMCwiZ2VuZXJhdGlvbiI6MCwiZnJhbWVzIjpbeyJtb3VudCI6IiIsImFkZHJl
    c3MiOiIiLCJydW4iOnsiY2hpbGRyZW4iOnt9LCJzdGF0ZSI6eyJib3giOnsib2JqZWN0Ijp7Il8wIjp7ImEiOnsi
    YXJyYXkiOnsiXzAiOlt7Im9iamVjdCI6eyJfMCI6eyLDqSI6eyJpbnQiOnsiXzAiOjF9fX19fSx7ImludCI6eyJf
    MCI6Mn19XX19fX19LCJjb250cm9sIjp7Im9iamVjdCI6eyJfMCI6eyJuIjp7ImludCI6eyJfMCI6MX19fX19LCJu
    Ijp7ImludCI6eyJfMCI6N319fX0sInBjIjoxfV0sInBlbmRpbmciOnsiZWRpdHMiOnsib3ZlcndyaXRlIjp7fSwi
    Y2hhbmdlZCI6eyJib3giOnsib2JqZWN0Ijp7Il8wIjp7ImEiOnsib2JqZWN0Ijp7Il8wIjp7ImV4dHJhIjp7Imlu
    dCI6eyJfMCI6M319fX19fX19LCJjb250cm9sIjp7Im9iamVjdCI6eyJfMCI6eyJuIjp7ImludCI6eyJfMCI6MX19
    LCJvayI6eyJib29sIjp7Il8wIjp0cnVlfX19fX19LCJyZWFkcyI6WyJuIiwiYm94Il0sInJvd3MiOlt7InBhdGgi
    OiJjb250cm9sIiwicmVhZEtleXMiOlsibiJdLCJ2ZXJiIjoibWVyZ2UifSx7InBhdGgiOiJib3giLCJyZWFkS2V5
    cyI6WyJuIl0sInZlcmIiOiJtZXJnZSJ9XSwidXBkYXRlcyI6eyJib3giOnsib2JqZWN0Ijp7Il8wIjp7ImEiOnsi
    b2JqZWN0Ijp7Il8wIjp7ImV4dHJhIjp7ImludCI6eyJfMCI6M319fX19fX19LCJjb250cm9sIjp7Im9iamVjdCI6
    eyJfMCI6eyJvayI6eyJib29sIjp7Il8wIjp0cnVlfX19fX19fSwiYWRkcmVzcyI6InJldmlldyMxIiwiaWQiOiIw
    MzM3RjcyRS0yMkMwLTQ2NUQtOURFQS1CQjgxM0RERUQzQzIiLCJwcm9tcHQiOnsib2JqZWN0Ijp7Il8wIjp7ImEi
    Onsib2JqZWN0Ijp7Il8wIjp7ImV4dHJhIjp7ImludCI6eyJfMCI6M319fX19fX19fSwicnVuSUQiOiI0OTQ0MDNG
    RS1BN0FCLTRCMzEtODQwMy02OTdBMTI4MkE0NTIiLCJpc3N1ZXMiOltdfX0sIjEiOnsibmFtZSI6InJpZ2h0Iiwi
    ZXhlY3V0aW9uIjp7InN0YWdlIjoicmV2aWV3IiwiaW5kZXgiOjIsImxpbWl0IjoxMDAwMCwiZ2VuZXJhdGlvbiI6
    MCwiZnJhbWVzIjpbeyJtb3VudCI6IiIsImFkZHJlc3MiOiIiLCJydW4iOnsiY2hpbGRyZW4iOnt9LCJzdGF0ZSI6
    eyJib3giOnsib2JqZWN0Ijp7Il8wIjp7ImEiOnsiYXJyYXkiOnsiXzAiOlt7Im9iamVjdCI6eyJfMCI6eyLDqSI6
    eyJpbnQiOnsiXzAiOjF9fX19fSx7ImludCI6eyJfMCI6Mn19XX19fX19LCJjb250cm9sIjp7Im9iamVjdCI6eyJf
    MCI6eyJuIjp7ImludCI6eyJfMCI6MX19fX19LCJuIjp7ImludCI6eyJfMCI6N319fX0sInBjIjoxfV0sInBlbmRp
    bmciOnsiZWRpdHMiOnsib3ZlcndyaXRlIjp7fSwiY2hhbmdlZCI6eyJib3giOnsib2JqZWN0Ijp7Il8wIjp7ImEi
    Onsib2JqZWN0Ijp7Il8wIjp7ImV4dHJhIjp7ImludCI6eyJfMCI6M319fX19fX19LCJjb250cm9sIjp7Im9iamVj
    dCI6eyJfMCI6eyJuIjp7ImludCI6eyJfMCI6MX19LCJvayI6eyJib29sIjp7Il8wIjp0cnVlfX19fX19LCJyZWFk
    cyI6WyJuIiwiYm94Il0sInJvd3MiOlt7InBhdGgiOiJjb250cm9sIiwicmVhZEtleXMiOlsibiJdLCJ2ZXJiIjoi
    bWVyZ2UifSx7InBhdGgiOiJib3giLCJyZWFkS2V5cyI6WyJuIl0sInZlcmIiOiJtZXJnZSJ9XSwidXBkYXRlcyI6
    eyJib3giOnsib2JqZWN0Ijp7Il8wIjp7ImEiOnsib2JqZWN0Ijp7Il8wIjp7ImV4dHJhIjp7ImludCI6eyJfMCI6
    M319fX19fX19LCJjb250cm9sIjp7Im9iamVjdCI6eyJfMCI6eyJvayI6eyJib29sIjp7Il8wIjp0cnVlfX19fX19
    fSwiYWRkcmVzcyI6InJldmlldyMxIiwiaWQiOiIwOEFGOEM2RS0zMkI4LTRBMjItOTM4NC0zN0M0NjM1NjI0QjYi
    LCJwcm9tcHQiOnsib2JqZWN0Ijp7Il8wIjp7ImEiOnsib2JqZWN0Ijp7Il8wIjp7ImV4dHJhIjp7ImludCI6eyJf
    MCI6M319fX19fX19fSwicnVuSUQiOiJCNjZBQzA4My01QjVFLTREQzMtQjJFRS1CNkNDMzk3MkFERjEiLCJpc3N1
    ZXMiOltdfX19LCJpc3N1ZXMiOnt9fSwicnVuSUQiOiI2NUJCMjlDMy0xMzQxLTQyODAtODM2Qy03NDMzQzQ4Nzkx
    NUEiLCJpc3N1ZXMiOltdfSwiY2hhcnQiOiI5U2w1cllleW9zMXNacmRCTUdlTFRzT2dWeHRCZlBoK0pJVnBlQkRB
    UCtnPSIsInZlcnNpb24iOjJ9
    """
  let flow = Flow().fork(
    flows: [("left", reviewFlow()), ("right", reviewFlow())], policy: .bestEffort)
  let bytes = try #require(Data(base64Encoded: archived, options: .ignoreUnknownCharacters))
  let session = try flow.restore(bytes, revision: "v1")
  guard case .waiting(let first) = try await session.start(),
    case .waiting(let second) = try await session.resume(waitID: first.id, answer: true)
  else {
    Issue.record("Expected two questions")
    return
  }
  #expect(second.previousWaitID == first.id)
  #expect(second.prompt == first.prompt)
  let next = try flow.restore(second.checkpoint, revision: "v1")
  guard case .completed(let run, _) = try await next.resume(waitID: second.id, answer: true) else {
    Issue.record("Expected the second question to complete")
    return
  }
  let left = try #require(second.history?.children["left"])
  let right = try #require(run.children["right"])
  for child in [left, right] {
    let replayed = try await replayReview(child.record)
    #expect(replayed == child.state)
    #expect(child.state["box"] == .object(["a": .object(["extra": 3])]))
  }
}

@Test func conflictingUnicodeMergeSpellingIsRejected() async throws {
  let flow = Flow().question("review") { scope in
    try scope.merge("box", ["label": .string("\u{E9}")])
    return "confirm"
  } receive: { _, _ in .accept }
  guard case .waiting(let wait) = try await flow.session(revision: "v1").start() else {
    Issue.record("Expected the new question")
    return
  }
  let bytes = try editedCheckpoint(wait.checkpoint) { envelope in
    var root = try #require(envelope["execution"] as? [String: Any])
    var pending = try #require(root["pending"] as? [String: Any])
    var edits = try #require(pending["edits"] as? [String: Any])
    let label = ["string": ["_0": "e\u{301}"]]
    edits["changed"] = ["box": ["object": ["_0": ["label": label]]]]
    pending["edits"] = edits
    root["pending"] = pending
    envelope["execution"] = root
  }
  #expect(throws: SessionError.invalidCheckpoint) { try flow.restore(bytes, revision: "v1") }
}
