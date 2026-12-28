import Foundation

/// Checkpoints omit prior log entries. The host receives the corresponding
/// closed segment on QuestionWait. There is no masking layer in this engine.
private struct SavedRun: Codable {
  let state: State
  let children: [String: SavedRun]

  init(_ run: Run) {
    state = run.state
    children = run.children.mapValues(SavedRun.init)
  }

  func restore() -> Run {
    var run = Run()
    run.state = state
    run.record.initialState = state
    run.children = children.mapValues { $0.restore() }
    return run
  }
}

extension Frame: Codable {
  private struct Saved: Codable {
    let run: SavedRun
    let pc: Int
    let mount: String
    let address: String
    let signature: Data?
  }

  func encode(to encoder: any Encoder) throws {
    try Saved(run: SavedRun(run), pc: pc, mount: mount, address: address, signature: signature)
      .encode(to: encoder)
  }

  init(from decoder: any Decoder) throws {
    let saved = try Saved(from: decoder)
    self.init(
      run: saved.run.restore(), pc: saved.pc, mount: saved.mount, address: saved.address,
      signature: saved.signature)
    if saved.signature != nil { loaded = .init(initialState: nil) }
  }
}

extension CodingUserInfoKey {
  static let checkpoint = CodingUserInfoKey(rawValue: "Footprint.privateCheckpoint")!
}

/// Plain JSON collapses integral doubles into integers. Preserve the actual
/// Swift cases in private saves, including inside arrays and nested fields.
enum SavedValue: Codable {
  case null
  case bool(Bool)
  case int(Int)
  case double(Double)
  case string(String)
  case array([Value])
  case object(State)

  init(_ value: Value) {
    switch value {
    case .null: self = .null
    case .bool(let v): self = .bool(v)
    case .int(let v): self = .int(v)
    case .double(let v): self = .double(v)
    case .string(let v): self = .string(v)
    case .array(let v): self = .array(v)
    case .object(let v): self = .object(v)
    }
  }

  var value: Value {
    switch self {
    case .null: .null
    case .bool(let v): .bool(v)
    case .int(let v): .int(v)
    case .double(let v): .double(v)
    case .string(let v): .string(v)
    case .array(let v): .array(v)
    case .object(let v): .object(v)
    }
  }
}
