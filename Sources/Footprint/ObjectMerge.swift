// Only the private restore path uses the older rules to verify a saved result.
enum ObjectMergeRules { case current, legacy }

/// Object patches are applied recursively. Each field retains its original
/// patch in the record, even when a previous list supplies numbered fields.
func mergingObject(
  _ patch: State, into previous: Value?, rules: ObjectMergeRules = .current
) throws -> State {
  var result: State
  switch previous {
  case .object(let fields):
    result = fields
  case .array(let items) where rules == .current:
    result = Dictionary(uniqueKeysWithValues: items.enumerated().lazy.map { (String($0.offset), $0.element) })
  default:
    result = [:]
  }

  for (key, value) in patch {
    if let index = result.index(forKey: key), !result[index].key.utf8.elementsEqual(key.utf8) {
      throw FlowError.typeMismatch("Distinct merge keys have equivalent Unicode spellings")
    }
    switch value {
    case .object(let nested):
      result[key] = .object(try mergingObject(nested, into: result[key], rules: rules))
    case .array(let incoming):
      guard rules == .current else { throw SessionError.invalidCheckpoint }
      if !incoming.isEmpty, case .array(let old) = result[key] {
        result[key] = .array(orderedUnion(old, incoming))
      } else {
        result[key] = value
      }
    default:
      result[key] = value
    }
  }
  return result
}

// JSON strings compare by spelling. Swift String equality would also match
// canonically equivalent spellings. Keep exact integers separate from rounded
// doubles, including where Double(Int.max) cannot round-trip through Int.
private enum Primitive: Hashable {
  case null, bool(Bool), integer(Int), number(Double), text([UInt8])

  init?(_ value: Value) {
    switch value {
    case .null: self = .null
    case .bool(let flag): self = .bool(flag)
    case .int(let n): self = .integer(n)
    case .double(let n):
      if let integer = Int(exactly: n) {
        self = .integer(integer)
      } else {
        self = .number(n)
      }
    case .string(let s): self = .text(Array(s.utf8))
    case .array, .object: return nil
    }
  }
}

private func orderedUnion(_ old: [Value], _ incoming: [Value]) -> [Value] {
  var seen = Set<Primitive>()
  var result: [Value] = []
  for list in [old, incoming] {
    for value in list {
      if let key = Primitive(value), !seen.insert(key).inserted { continue }
      result.append(value)
    }
  }
  return result
}
