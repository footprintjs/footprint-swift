import CryptoKit
import Footprint
import Foundation
import Testing

// A valid checksum alone cannot prove the shape is usable. Exercise the
// version and cursor validators independently of accidental damage.
func editedCheckpoint(
  _ bytes: Data, _ change: (inout [String: Any]) throws -> Void
) throws -> Data {
  let payload = bytes.dropFirst(SHA256.byteCount)
  var object = try #require(JSONSerialization.jsonObject(with: payload) as? [String: Any])
  try change(&object)
  let encoded = try JSONSerialization.data(withJSONObject: object)
  return Data(SHA256.hash(data: encoded)) + encoded
}

@Test func incompatibleCursorNeverRunsTheReply() async throws {
  let child = Flow().question("review") { _ in
    "ready"
  } receive: { _, _ in
    Issue.record("invoked reply on an invalid cursor")
    return .accept
  }
  let flow = Flow().subflow("child", child: child, input: [:], output: [:])
  guard case .waiting(let saved) = try await flow.session(revision: "v").start()
  else {
    Issue.record("missing question")
    return
  }
  let future = try editedCheckpoint(saved.checkpoint) { $0["version"] = 99 }
  #expect(throws: SessionError.unsupportedVersion) { try flow.restore(future, revision: "v") }

  for key in ["generation", "stage", "frames", "pc", "address", "mount"] {
    let data = try editedCheckpoint(saved.checkpoint) { envelope in
      var cursor = try #require(envelope["execution"] as? [String: Any])
      var frames = try #require(cursor["frames"] as? [[String: Any]])
      switch key {
      case "generation": cursor[key] = 0
      case "stage": cursor[key] = "unknown"
      case "frames": cursor[key] = []
      default:
        if key == "pc" { frames[1][key] = -1 } else { frames[1][key] = "other" }
        cursor["frames"] = frames
      }
      envelope["execution"] = cursor
    }
    #expect(throws: SessionError.invalidCheckpoint) { try flow.restore(data, revision: "v") }
  }
}

@Test func identicalNamesWithDifferentWiringCannotResume() async throws {
  func make(_ policy: ForkPolicy) -> Flow {
    Flow().fork([Stage("a") { _ in }], policy: policy)
      .question("review") { _ in
        .null
      } receive: { _, _ in
        .accept
      }
  }
  guard case .waiting(let saved) = try await make(.failFast).session(revision: "v").start()
  else {
    Issue.record("missing question")
    return
  }
  #expect(throws: SessionError.changedFlow) {
    try make(.bestEffort).restore(saved.checkpoint, revision: "v")
  }
}

@Test func privateSavePreservesTypesAndCollectionEdits() async throws {
  let values = Value.array([.double(1.0), .int(1), .null, false, "1", .object(["key": .null])])
  let flow = Flow()
    .stage("seed") { scope in
      try scope.set("items", values)
      try scope.set("info", .object(["old": 1]))
    }
    .question("review") { scope in
      try scope.merge("info", ["new": 2])
      try scope.append("items", [.null])
      return try scope.read("items")
    } receive: { scope, reply in
      try scope.set("result", reply)
      return .accept
    }
  guard case .waiting(let wait) = try await flow.session(revision: "v").start()
  else {
    Issue.record("missing question")
    return
  }
  let restored = try flow.restore(wait.checkpoint, revision: "v")
  guard case .completed(let run, _) = try await restored.resume(waitID: wait.id, answer: false)
  else {
    Issue.record("missing result")
    return
  }
  #expect(run.record.initialState["items"] == values)
  #expect(run.state["items"] == wait.prompt)
  #expect(run.state["info"] == .object(["old": 1, "new": 2]))
  #expect(run.record.commitLog.first?.trace.map(\.verb) == [.merge, .append, .set])
  #expect(run.record.commitLog.first?.overwrite?["items"] == .array([.null]))
  let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(run.record))
  let object = try #require(json as? [String: Any])
  let base = try #require(object["initialState"] as? [String: Any])
  let decoded = try #require(base["items"] as? [Any])
  #expect(decoded[0] as? Double == 1)
  #expect(decoded[2] is NSNull)
}
@Test func malformedParallelPositionsAreRejectedBeforeReply() async throws {
  let child = Flow().question("ask") {
    try $0.read("item")
  } receive: { _, _ in
    Issue.record("invoked callback on an invalid save")
    return .accept
  }
  func make(_ width: Int) -> Flow {
    Flow().stage("seed") { try $0.set("items", .array(["A", "B", "C"])) }
      .mapItems("each", from: "items", to: "out", concurrency: width, child: child)
  }
  let flow = make(2)
  guard case .waiting(let wait) = try await flow.session(revision: "v").start()
  else {
    Issue.record("missing question")
    return
  }
  #expect(throws: SessionError.changedFlow) {
    try make(1).restore(wait.checkpoint, revision: "v")
  }
  for variant in ["next", "name", "address", "missing", "swapped", "budget"] {
    let malformed = try editedCheckpoint(wait.checkpoint) { envelope in
      var root = try #require(envelope["execution"] as? [String: Any])
      var group = try #require(root["parallel"] as? [String: Any])
      var waiting = try #require(group["waiting"] as? [String: [String: Any]])
      switch variant {
      case "next": group["next"] = 4
      case "address": group["addresses"] = ["each#99"]
      case "name": waiting["0"]?["name"] = "each~12"
      case "missing": waiting.removeValue(forKey: "0")
      case "swapped":
        let first = waiting["0"]
        waiting["0"] = waiting["1"]
        waiting["1"] = first
      default: root["spent"] = 0
      }
      group["waiting"] = waiting
      root["parallel"] = group
      envelope["execution"] = root
    }
    #expect(throws: SessionError.invalidCheckpoint) { try flow.restore(malformed, revision: "v") }
  }
}

// Frozen private save from 1ffaeae. Do not regenerate with the current writer.
@Test func originalVersionOneCheckpointResumesWithoutReplayingWork() async throws {
  let archived = """
    mDUwc8ap1b4JrcNK4X4pXGEE3shOX3O4ALNnAuyqUMx7InJldmlzaW9uIjoic2NlbmFyaW9zLTEi
    LCJ2ZXJzaW9uIjoxLCJleGVjdXRpb24iOnsiZ2VuZXJhdGlvbiI6MSwicnVuSUQiOiIyMzNENkRG
    OC00MjEwLTQxMkYtOEEwOS03MkM5MzczRjFCOUQiLCJpc3N1ZXMiOltdLCJsaW1pdCI6MTAwMDAs
    ImZyYW1lcyI6W3sicnVuIjp7ImNoaWxkcmVuIjp7fSwic3RhdGUiOnsibiI6eyJpbnQiOnsiXzAi
    OjV9fX19LCJwYyI6MSwibW91bnQiOiIiLCJhZGRyZXNzIjoiIn1dLCJpbmRleCI6MiwicGVuZGlu
    ZyI6eyJwcm9tcHQiOnsib2JqZWN0Ijp7Il8wIjp7Im4iOnsiaW50Ijp7Il8wIjo1fX19fX0sImVk
    aXRzIjp7InJvd3MiOltdLCJjaGFuZ2VkIjp7fSwidXBkYXRlcyI6e30sInJlYWRzIjpbIm4iXSwi
    b3ZlcndyaXRlIjp7fX0sImlkIjoiNUVGRUFEMUMtNjdFMy00ODBELUIxQzUtMjIyMDFDNDA4NjlB
    IiwiYWRkcmVzcyI6ImFzayMxIn0sInN0YWdlIjoiYXNrIn0sImNoYXJ0IjoiZVwvR2ZSNTdxU3hn
    eGpLb0lVbWhacHcyeGdkN3BBV3JJZGJYUU1lZkFwekU9In0=
    """
  let bytes = try #require(Data(base64Encoded: archived, options: .ignoreUnknownCharacters))
  let flow = Flow().stage("seed") { _ in Issue.record("seed reran") }
    .question("ask") { _ in
      Issue.record("prompt reran")
      return .null
    } receive: { scope, answer in
      try scope.set("answer", answer)
      return .accept
    }
  let session = try flow.restore(bytes, revision: "scenarios-1")
  guard case .waiting(let wait) = try await session.start(),
    case .completed(let run, _) = try await session.resume(waitID: wait.id, answer: false)
  else {
    Issue.record("failed to resume original save")
    return
  }
  #expect(wait.prompt == .object(["n": 5]))
  #expect(run.state == ["n": 5, "answer": false])
  #expect(run.record.commitLog.map(\.runtimeStageId) == ["ask#1"])
}
