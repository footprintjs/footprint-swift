import ChartAdapter
import Footprint
import Foundation

@main
struct Runner {
  static func main() async {
    do {
      if CommandLine.arguments.dropFirst().first == "--scenario" {
        try await runScenario()
        return
      }
      // The shared restart driver sends a single request object per line.
      // Core charts arrive as an array, possibly formatted over several lines.
      guard let first = readLine() else { throw ProbeError.invalidRequest }
      if first.first(where: { !$0.isWhitespace }) == "{" {
        try await runResume(first)
        return
      }
      var input = Data(first.utf8)
      while let next = readLine() {
        input.append(10)
        input.append(contentsOf: next.utf8)
      }
      let chart = try JSONDecoder().decodeFootprint(Chart.self, from: input)
      let run = try await chart.build().run(maxStages: 256)
      let encoder = JSONEncoder()
      encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
      FileHandle.standardOutput.write(try encoder.encode(run))
    } catch {
      FileHandle.standardError.write(Data("footprint-chart: \(error)\n".utf8))
      exit(1)
    }
  }
}
