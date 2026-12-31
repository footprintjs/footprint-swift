/// The portable state supported by this experiment.
public typealias State = [String: Value]

public enum Value: Sendable, Equatable, Codable, ExpressibleByIntegerLiteral,
  ExpressibleByStringLiteral, ExpressibleByBooleanLiteral
{
  case null
  case bool(Bool)
  case int(Int)
  case double(Double)
  case string(String)
  case array([Value])
  case object(State)

  public init(integerLiteral value: Int) { self = .int(value) }
  public init(stringLiteral value: String) { self = .string(value) }
  public init(booleanLiteral value: Bool) { self = .bool(value) }

  public init(from decoder: any Decoder) throws {
    if decoder.userInfo[.checkpoint] as? Bool == true {
      self = try SavedValue(from: decoder).value
      return
    }
    let c = try decoder.singleValueContainer()
    if c.decodeNil() {
      self = .null
    } else if let v = try? c.decode(Bool.self) {
      self = .bool(v)
    } else if let v = try? c.decode(Int.self) {
      self = .int(v)
    } else if let v = try? c.decode(Double.self) {
      self = .double(v)
    } else if let v = try? c.decode(String.self) {
      self = .string(v)
    } else if let v = try? c.decode([Value].self) {
      self = .array(v)
    } else {
      self = .object(try c.decode(State.self))
    }
  }

  public func encode(to encoder: any Encoder) throws {
    if encoder.userInfo[.checkpoint] as? Bool == true {
      try SavedValue(self).encode(to: encoder)
      return
    }
    var c = encoder.singleValueContainer()
    switch self {
    case .null: try c.encodeNil()
    case .bool(let v): try c.encode(v)
    case .int(let v): try c.encode(v)
    case .double(let v): try c.encode(v)
    case .string(let v): try c.encode(v)
    case .array(let v): try c.encode(v)
    case .object(let v): try c.encode(v)
    }
  }
}

// Swift treats canonically equivalent spellings as equal. A JSON reader
// distinguishes them, both in string values and in nested object keys.
extension Value {
  func matchesRecord(_ other: Value) -> Bool {
    switch (self, other) {
    case (.string(let a), .string(let b)):
      return a.utf8.elementsEqual(b.utf8)
    case (.array(let a), .array(let b)):
      return a.elementsEqual(b) { $0.matchesRecord($1) }
    case (.object(let a), .object(let b)):
      guard a.count == b.count else { return false }
      return a.allSatisfy { key, value in
        guard let index = b.index(forKey: key) else { return false }
        let field = b[index]
        return key.utf8.elementsEqual(field.key.utf8) && value.matchesRecord(field.value)
      }
    default:
      return self == other
    }
  }
}

public enum FlowError: Error, Equatable, Sendable {
  case invalidName(String)
  case duplicateName(String)
  case missing(String)
  case typeMismatch(String)
  case invalidTarget(String)
  case emptyBranches
  case stageLimit(Int)
  case repeatedMount(String)
}

public enum Verb: String, Codable, Sendable { case set, merge, append, delete }
public enum Phase: String, Codable, Sendable { case exit, `repeat` }

public struct Write: Sendable, Codable, Equatable {
  public let path: String
  public let verb: Verb
  public let readKeys: [String]
}

public struct Commit: Sendable, Codable, Equatable {
  public let runtimeStageId: String
  public var trace: [Write] = []
  public var overwrite: State?
  public var updates: State?
  public var phase: Phase?
}

/// Pass this object directly to Foottrace. Each mounted child has its own record.
public struct Record: Sendable, Codable, Equatable {
  public internal(set) var initialState: State = [:]
  public internal(set) var commitLog: [Commit] = []
}

public struct Run: Sendable, Codable, Equatable {
  public internal(set) var state: State = [:]
  public internal(set) var record = Record()
  public internal(set) var children: [String: Run] = [:]

  init() {}

  public init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    state = try c.decode(State.self, forKey: .state)
    record = try c.decode(Record.self, forKey: .record)
    children = try c.decodeIfPresent([String: Run].self, forKey: .children) ?? [:]
  }
}
