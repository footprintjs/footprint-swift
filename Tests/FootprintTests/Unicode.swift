import Footprint
import Foundation
import Testing

private let composed = "\u{E9}"
private let decomposed = "e\u{301}"

private func editBranch(from old: Value, to new: Value) async throws -> Run {
  let edit = Flow().stage("edit") { try $0.set("label", new) }
  return try await Flow().stage("seed") {
    try $0.set("runs", .object(["a": .object(["label": old])]))
  }.fork(flows: [("a", edit)], policy: .failFast).run()
}

private func branchLabel(in state: State?) -> Value? {
  guard case .object(let runs) = state?["runs"], case .object(let local) = runs["a"]
  else { return nil }
  return local["label"]
}

@Test func branchRecordsExactStringSpelling() async throws {
  for next in [decomposed, composed, "x"] {
    let run = try await editBranch(from: .string(composed), to: .string(next))
    let log = run.record.commitLog
    let published = try #require(log.first { $0.runtimeStageId.hasPrefix("a#") })
    let label = branchLabel(in: published.overwrite) ?? branchLabel(in: log.first?.overwrite)
    guard case .string(let live) = branchLabel(in: run.state),
      case .string(let replay) = label
    else {
      Issue.record("missing label")
      return
    }
    #expect(Array(live.unicodeScalars) == Array(next.unicodeScalars))
    #expect(Array(replay.unicodeScalars) == Array(live.unicodeScalars))
    let paths = next.utf8.elementsEqual(composed.utf8) ? [] : ["runs\u{1f}a\u{1f}label"]
    #expect(published.trace.map(\.path) == paths)
  }
}

@Test func branchRecordsExactNestedValuesAndKeys() async throws {
  let before = Value.array([.object([composed: .string(composed)])])
  for next in [
    Value.array([.object([composed: .string(decomposed)])]),
    Value.array([.object([decomposed: .string(composed)])]),
  ] {
    let run = try await editBranch(from: before, to: next)
    let published = try #require(run.record.commitLog.first { $0.runtimeStageId.hasPrefix("a#") })
    let label = try #require(branchLabel(in: published.overwrite))
    // Compare the actual JSON bytes, since Swift equality masks spelling changes.
    #expect(try JSONEncoder().encode(label) == JSONEncoder().encode(next))
    #expect(try JSONEncoder().encode(label) == JSONEncoder().encode(branchLabel(in: run.state)))
  }
}
