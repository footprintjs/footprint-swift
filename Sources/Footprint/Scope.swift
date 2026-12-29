func validateName(_ name: String) throws {
  guard !name.isEmpty,
    name.allSatisfy({
      $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_")
    })
  else { throw FlowError.invalidName(name) }
}

private extension Dictionary where Key == String {
  func exactValue(for key: String) -> Value? {
    guard let index = index(forKey: key), self[index].key.utf8.elementsEqual(key.utf8)
    else { return nil }
    return self[index].value
  }
}

/// Private to one stage. Forks retain the failing branch’s ordinary edits.
public struct Scope: Sendable {
  private(set) var values: State
  private var reads: [String] = []
  private var rows: [Write] = []
  private var overwrite: State = [:]
  private var updates: State = [:]
  private let inherited: Set<String>

  init(_ state: State, parent: State? = nil) {
    values = parent?.merging(state) { _, local in local } ?? state
    inherited = parent.map { Set($0.keys).subtracting(state.keys) } ?? []
  }

  /// Track the root of the dotted path. Missing and JSON null are distinct.
  public mutating func read(_ path: String) throws -> Value {
    let parts = path.split(separator: ".", omittingEmptySubsequences: false)
    guard let first = parts.first else { throw FlowError.missing(path) }
    let key = String(first)
    if !reads.contains(key) { reads.append(key) }
    guard var value = values.exactValue(for: key) else { throw FlowError.missing(path) }
    for part in parts.dropFirst() {
      guard case .object(let obj) = value, let child = obj.exactValue(for: String(part)) else {
        throw FlowError.missing(path)
      }
      value = child
    }
    return value
  }

  public mutating func integer(_ path: String) throws -> Int {
    guard case .int(let number) = try read(path) else { throw FlowError.typeMismatch(path) }
    return number
  }

  public mutating func set(_ key: String, _ value: Value) throws {
    try write(key, .set, value: value)
  }

  public mutating func delete(_ key: String) throws {
    try write(key, .delete, value: nil)
  }

  public mutating func append(_ key: String, _ tail: [Value]) throws {
    guard case .array(let old) = try read(key) else { throw FlowError.typeMismatch(key) }
    try write(key, .append, value: .array(old + tail), delta: .array(tail))
  }

  public mutating func merge(_ key: String, _ patch: State) throws {
    guard case .object(let base) = values[key] ?? .object([:]) else {
      throw FlowError.typeMismatch(key)
    }
    let merged = try Self.mergeFields(base, patch)
    try write(key, .merge, value: .object(merged), delta: .object(patch))
  }

  private static func mergeFields(_ base: State, _ patch: State) throws -> State {
    var result = base
    for (key, value) in patch {
      if let index = base.index(forKey: key), !base[index].key.utf8.elementsEqual(key.utf8) {
        throw FlowError.typeMismatch("Distinct merge keys have equivalent Unicode spellings")
      }
      switch value {
      case .object(let nested):
        let previous: State
        if case .object(let fields) = base[key] { previous = fields } else { previous = [:] }
        result[key] = .object(try mergeFields(previous, nested))
      case .array:
        throw FlowError.typeMismatch("Use append or set for \(key)")
      default: result[key] = value
      }
    }
    return result
  }

  private mutating func write(_ key: String, _ requested: Verb, value: Value?, delta: Value? = nil)
    throws
  {
    try validateName(key)
    // A delta against an earlier pending write or a parent value cannot
    // replay against the branch's committed base. Save the final value.
    let repeated = rows.contains { $0.path == key }
    let verb: Verb = value != nil && (repeated || inherited.contains(key)) ? .set : requested
    if repeated {
      rows.removeAll { $0.path == key }
      overwrite[key] = nil
      updates[key] = nil
    }
    values[key] = value
    switch verb {
    case .set: overwrite[key] = value
    case .append: overwrite[key] = delta
    case .merge: updates[key] = delta
    case .delete: break
    }
    rows.append(Write(path: key, verb: verb, readKeys: reads))
  }

  func commit(_ id: String, branch: String? = nil) -> Commit {
    func payload(_ fields: State) -> State? {
      guard !fields.isEmpty else { return nil }
      guard let branch else { return fields }
      return ["runs": .object([branch: .object(fields)])]
    }
    let prefix = branch.map { "runs\u{1f}\($0)\u{1f}" } ?? ""
    let trace = rows.map { Write(path: prefix + $0.path, verb: $0.verb, readKeys: $0.readKeys) }
    return Commit(
      runtimeStageId: id, trace: trace, overwrite: payload(overwrite), updates: payload(updates))
  }

  // Ordinary calls can transfer the existing value buffer unchanged.
  func committed(to local: State) -> State {
    inherited.isEmpty ? values : applyingWrites(to: local)
  }

  // Only local writes cross the fork boundary. A read-only branch creates no state.
  func applyingWrites(to local: State) -> State {
    var state = local
    for row in rows { state[row.path] = values[row.path] }
    return state
  }
}

// A question runs on a stage scope. Only edited keys need space beyond the
// committed frame. Deletion is a row without a value, distinct from JSON null.
extension Scope {
  struct Edits: Codable, Sendable {
    let reads: [String]
    let rows: [Write]
    let overwrite: State
    let updates: State
    let changed: State
  }

  var edits: Edits {
    Edits(
      reads: reads, rows: rows, overwrite: overwrite, updates: updates,
      changed: applyingWrites(to: [:]))
  }

  init(_ state: State, applying edits: Edits, parent: State? = nil) {
    self.init(state, parent: parent)
    reads = edits.reads
    rows = edits.rows
    overwrite = edits.overwrite
    updates = edits.updates
    for row in rows { values[row.path] = edits.changed[row.path] }
  }
}
