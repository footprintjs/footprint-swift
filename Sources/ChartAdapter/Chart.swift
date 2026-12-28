import Footprint

/// Translation of test instructions only. Expectations stay in the test process.
public struct Chart: Decodable, Sendable {
  private let steps: [Step]

  public init(from decoder: any Decoder) throws {
    steps = try [Step](from: decoder)
  }

  public func build() -> Flow {
    steps.reduce(Flow()) { flow, step in
      switch step {
      case .stage(let action): return flow.then(action.stage)
      case .decision(let id, let rules, let fallback, let branches):
        return flow.decide(id, branches: branches.map(\.stage)) { scope in
          for rule in rules {
            if try scope.integer(rule.key) >= rule.gte { return rule.then }
          }
          return fallback
        }
      case .fork(let actions): return flow.fork(actions.map(\.stage))
      case .loop(let id, let target, let test):
        return flow.repeatUntil(id, loopTo: target) { scope in
          try scope.integer(test.key) >= test.gte
        }
      case .mount(let id, let actions, let input, let output):
        let child = actions.reduce(Flow()) { $0.then($1.stage) }
        return flow.subflow(id, child: child, input: input, output: output)
      }
    }
  }

  public var forks: [[String]] {
    steps.compactMap {
      if case .fork(let branches) = $0 { return branches.map(\.id) }
      return nil
    }
  }
}

private struct Rule: Decodable, Sendable {
  let key: String
  let gte: Int
  let then: String
}

private struct Condition: Decodable, Sendable {
  let key: String
  let gte: Int
}

private enum Step: Decodable, Sendable {
  case stage(Action)
  case decision(String, [Rule], String, [Action])
  case fork([Action])
  case loop(String, String, Condition)
  case mount(String, [Action], [String: String], [String: String])

  enum Key: CodingKey {
    case id, ops, decide, branches, fallback, fork, loopTo, until, subflow, input, output
  }

  init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: Key.self)
    if c.contains(.fork) {
      self = try .fork(c.decode([Action].self, forKey: .fork))
      return
    }
    let id = try c.decode(String.self, forKey: .id)
    if c.contains(.ops) {
      self = try .stage(Action(from: decoder))
    } else if c.contains(.decide) {
      self = try .decision(
        id, c.decode([Rule].self, forKey: .decide),
        c.decode(String.self, forKey: .fallback), c.decode([Action].self, forKey: .branches))
    } else if c.contains(.loopTo) {
      self = try .loop(
        id, c.decode(String.self, forKey: .loopTo), c.decode(Condition.self, forKey: .until))
    } else {
      self = try .mount(
        id, c.decode([Action].self, forKey: .subflow),
        c.decode([String: String].self, forKey: .input),
        c.decode([String: String].self, forKey: .output))
    }
  }
}

private struct Action: Decodable, Sendable {
  let id: String
  let ops: [Operation]

  var stage: Stage {
    Stage(id) { scope in
      for op in ops { try op.apply(to: &scope) }
    }
  }
}

private enum Operation: Decodable, Sendable {
  case set(String, Value)
  case merge(String, State)
  case append(String, [Value])
  case delete(String)
  case copy(String, String)
  case add(String, String, Int)

  enum Key: CodingKey { case op, key, value, from }

  init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: Key.self)
    let key = try c.decode(String.self, forKey: .key)
    switch try c.decode(String.self, forKey: .op) {
    case "set": self = try .set(key, c.decode(Value.self, forKey: .value))
    case "merge": self = try .merge(key, c.decode(State.self, forKey: .value))
    case "append": self = try .append(key, c.decode([Value].self, forKey: .value))
    case "delete": self = .delete(key)
    case "copy": self = try .copy(key, c.decode(String.self, forKey: .from))
    case "add":
      self = try .add(key, c.decode(String.self, forKey: .from), c.decode(Int.self, forKey: .value))
    default:
      throw DecodingError.dataCorruptedError(
        forKey: .op, in: c, debugDescription: "Unknown operation")
    }
  }

  func apply(to scope: inout Scope) throws {
    switch self {
    case .set(let key, let value): try scope.set(key, value)
    case .merge(let key, let patch): try scope.merge(key, patch)
    case .append(let key, let array): try scope.append(key, array)
    case .delete(let key): try scope.delete(key)
    case .copy(let key, let from):
      let value = try scope.read(from)
      try scope.set(key, value)
    case .add(let key, let from, let increment):
      let (sum, overflow) = try scope.integer(from).addingReportingOverflow(increment)
      guard !overflow else { throw FlowError.typeMismatch("Integer overflow at \(key)") }
      try scope.set(key, .int(sum))
    }
  }
}
