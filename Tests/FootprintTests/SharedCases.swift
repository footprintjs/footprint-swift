import ChartAdapter
import Footprint
import Foundation
import Testing

private struct CaseFile: Decodable {
  let id: String
  let chart: Chart
  let expect: Run
}

private func readCase(_ name: String) throws -> CaseFile {
  let url = try #require(
    Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "cases")
  )
  return try JSONDecoder().decode(CaseFile.self, from: Data(contentsOf: url))
}

// Preserve the join boundary and the order within each sibling.
private func ordered(_ commits: [Commit], forks: [[String]]) -> [Commit] {
  var log = commits
  for siblings in forks {
    func rank(_ entry: Commit) -> Int? {
      let name = entry.runtimeStageId.prefix { $0 != "#" }
      return siblings.firstIndex(of: String(name))
    }
    guard let first = log.firstIndex(where: { rank($0) != nil }) else { continue }
    var end = first
    while end < log.count, rank(log[end]) != nil { end += 1 }
    log[first..<end].sort { (rank($0) ?? -1) < (rank($1) ?? -1) }
  }
  return log
}

@Test(arguments: [
  "stage-read-own-write", "sequence", "scope-writes", "decider-first-match",
  "decider-second-match", "decider-fallback", "fork-join", "loop", "subflow",
])
func sharedCase(_ name: String) async throws {
  let sample = try readCase(name)
  #expect(sample.id == name)
  let actual = try await sample.chart.build().run(maxStages: 256)
  let expected = sample.expect
  #expect(actual.state == expected.state)
  #expect(actual.children == expected.children)
  #expect(actual.record.initialState == expected.record.initialState)
  let forks = sample.chart.forks
  #expect(
    ordered(actual.record.commitLog, forks: forks)
      == ordered(expected.record.commitLog, forks: forks))
  let data = try JSONEncoder().encode(actual)
  let roundTrip = try JSONDecoder().decode(Run.self, from: data)
  #expect(roundTrip == actual)
}
