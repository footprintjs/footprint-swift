import CryptoKit
import Foundation

private struct Envelope: Codable {
  static let currentVersion = 3
  let version: Int
  let revision: String
  let chart: Data
  let execution: Execution
}

extension Flow {
  func save(_ execution: Execution, revision: String) throws -> Data {
    let envelope = Envelope(
      version: Envelope.currentVersion, revision: revision, chart: try identity(),
      execution: execution)
    let encoder = JSONEncoder()
    encoder.userInfo[.checkpoint] = true
    let payload = try encoder.encode(envelope)
    // Detect accidental corruption. The host must authenticate untrusted storage.
    return Data(SHA256.hash(data: payload)) + payload
  }

  /// Rebuild with the same code revision. Restoration invokes no user code.
  public func restore(_ checkpoint: Data, revision: String) throws -> FlowSession {
    guard !revision.isEmpty else { throw SessionError.invalidRevision }
    try validate()
    let length = SHA256.byteCount
    let payload = checkpoint.dropFirst(length)
    guard checkpoint.count > length,
      checkpoint.prefix(length).elementsEqual(SHA256.hash(data: payload))
    else { throw SessionError.invalidCheckpoint }

    let decoder = JSONDecoder()
    decoder.userInfo[.checkpoint] = true
    struct Header: Decodable { let version: Int }
    guard let header = try? decoder.decodeFootprint(Header.self, from: payload) else {
      throw SessionError.invalidCheckpoint
    }
    guard (1...Envelope.currentVersion).contains(header.version) else { throw SessionError.unsupportedVersion }
    guard let saved = try? decoder.decode(Envelope.self, from: payload) else {
      throw SessionError.invalidCheckpoint
    }
    guard saved.revision == revision, saved.chart == (try identity()) else {
      throw SessionError.changedFlow
    }
    try saved.execution.validateEnvelope(version: header.version)
    try validateCursor(saved.execution)
    var execution = saved.execution
    try execution.restorePendingMerges(allowLegacy: saved.version < 3)
    return try FlowSession(flow: self, revision: revision, restored: execution, bytes: checkpoint)
  }

  /// Wiring and map keys are stable. A changed closure requires a new host revision.
  func identity() throws -> Data {
    var rows: [[String]] = []
    describe(into: &rows)
    let encoder = JSONEncoder()
    encoder.outputFormatting = .withoutEscapingSlashes
    return Data(SHA256.hash(data: try encoder.encode(rows)))
  }

  private func describe(into rows: inout [[String]]) {
    for step in steps {
      switch step {
      case .stage(let stage): rows.append(["stage", stage.id])
      case .question(let q): rows.append(["question", q.id])
      case .decision(let id, _, let choices): rows.append(["decision", id] + choices.map(\.id))
      case .fork(let branches, let policy):
        rows.append(["fork", policy.rawValue] + branches.map(\.id))
      case .loop(let id, let target, _): rows.append(["loop", id, target])
      case .mount(let mount):
        // A fixed replacement retains the W06 fingerprint.
        rows.append([mount.source.fixedFlow == nil ? "lazy" : "mount", mount.id])
        if mount.policy == .append { rows.append(["append"]) }
        for (k, v) in mount.input.sorted(by: { $0.key < $1.key }) { rows.append(["in", k, v]) }
        for (k, v) in mount.output.sorted(by: { $0.key < $1.key }) { rows.append(["out", k, v]) }
        mount.source.fixedFlow?.describe(into: &rows)
        rows.append(["exit"])
      case .parallel(.items(let id, let source, let dest, let width, let child)):
        rows.append(["items", id, source, dest, String(width)])
        child.describe(into: &rows)
        rows.append(["exit"])
      case .parallel(.branches(let branches, let policy)):
        rows.append(["branches", policy.rawValue])
        for (id, child) in branches {
          rows.append(["branch", id])
          child.describe(into: &rows)
          rows.append(["exit"])
        }
        rows.append(["exit"])
      }
    }
  }
}
