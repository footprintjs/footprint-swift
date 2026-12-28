import ChartAdapter
import CryptoKit
import Footprint
import Foundation
import Testing

private func chart(_ value: String) throws -> Chart {
  let input = #"[{"id":"seed","ops":[{"op":"set","key":"label","value":\#(value)}]}]"#
  return try JSONDecoder().decodeFootprint(Chart.self, from: Data(input.utf8))
}

@Test func rejectAmbiguousFieldsBeforeDictionaryDecoding() throws {
  for input in [
    #"{"é":1,"e\u0301":2}"#,
    #"[{"nested":{"\u0065\u0301" : 1,"\u00e9":2}}]"#,
    #"{"K":1,"\u212a":2}"#,
    #"{"\uD83D\uDE00\"é":1,"😀\"e\u0301":2}"#,
  ] {
    #expect(throws: DecodingError.self) { try chart(input) }
  }
}

@Test func separateObjectsKeepTheirExactKeySpellings() async throws {
  let input = #"[{"é":1},{"e\u0301":2},{"a\"b":"},\"é\":1, \"e\u0301\":2","x":4}]"#
  let run = try await chart(input).build().run()
  guard case .array(let array) = run.state["label"], array.count == 3,
    case .object(let a) = array[0], case .object(let b) = array[1],
    case .object(let c) = array[2]
  else {
    Issue.record("missing nested data")
    return
  }
  #expect(Array(try #require(a.keys.first).utf8) == [0xC3, 0xA9])
  #expect(Array(try #require(b.keys.first).utf8) == [0x65, 0xCC, 0x81])
  #expect(c["a\"b"] != nil)
  #expect(c["x"] == 4)
}

@Test func mergeRejectsAmbiguousKeyWithoutPublishingChanges() async throws {
  let original = Value.object(["nested": .object(["\u{E9}": 1])])
  let seed = Flow().stage("seed") { try $0.set("label", original) }
  let update = seed.stage("edit") { scope in
    try scope.merge("label", ["nested": .object(["e\u{301}": 2])])
  }
  guard case .failed(let failure) = try await update.session(revision: "v1").start() else {
    Issue.record("merge collapsed distinct JSON keys")
    return
  }
  #expect(failure.cause is FlowError)
  #expect(failure.partialRun.state["label"] == original)
  #expect(failure.partialRun.record.commitLog.map(\.runtimeStageId) == ["seed#0"])

  let control = try await seed.stage("edit") { scope in
    try scope.merge("label", ["nested": .object(["\u{E9}": 2])])
  }.run()
  #expect(control.state["label"] == .object(["nested": .object(["\u{E9}": 2])]))
}

@Test func lookupRequiresTheStoredKeySpelling() async throws {
  let flow = Flow().stage("seed") { try $0.set("label", .object(["\u{E9}": 1])) }
    .stage("verify") { scope throws in
      #expect(try scope.integer("label.\u{E9}") == 1)
      let different = "label.e\u{301}"
      #expect(throws: FlowError.missing(different)) { try scope.read(different) }
    }
  _ = try await flow.run()
}

@Test func checkpointRejectsAmbiguousFieldsEvenWithValidChecksum() async throws {
  let flow = Flow().stage("seed") {
    try $0.set("label", .object(["keyA": 1, "keyB": 2]))
  }.question("ask") { _ in
    "ready"
  } receive: { _, _ in
    .accept
  }
  guard case .waiting(let wait) = try await flow.session(revision: "v").start() else {
    Issue.record("missing pause")
    return
  }
  _ = try flow.restore(wait.checkpoint, revision: "v")
  let payload = String(decoding: wait.checkpoint.dropFirst(SHA256.byteCount), as: UTF8.self)
  let changed = payload.replacingOccurrences(of: "keyA", with: "é")
    .replacingOccurrences(of: "keyB", with: #"e\u0301"#)
  #expect(changed != payload)
  let bytes = Data(changed.utf8)
  let corrupted = Data(SHA256.hash(data: bytes)) + bytes
  #expect(throws: SessionError.invalidCheckpoint) { try flow.restore(corrupted, revision: "v") }
}
