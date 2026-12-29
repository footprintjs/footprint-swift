import Foundation

enum Parallel: Sendable {
  case items(String, String, String, Int, Flow)
  case branches([(String, Flow)], ForkPolicy)

  var id: String? {
    if case .items(let id, _, _, _, _) = self { return id }
    return nil
  }

  var bestEffort: Bool {
    if case .branches(_, .bestEffort) = self { return true }
    return false
  }

  func flow(at index: Int) -> Flow {
    switch self {
    case .items(_, _, _, _, let child): child
    case .branches(let branches, _): branches[index].1
    }
  }

  func name(at index: Int) -> String {
    switch self {
    case .items(let id, _, _, _, _): "\(id)~\(index)"
    case .branches(let branches, _): branches[index].0
    }
  }
}

// Swift treats canonically equivalent spellings as equal. A JSON reader
// distinguishes them, both in string values and in nested object keys.
private extension Value {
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

/// The state common to every member is read only. A branch that resumes sees
/// the same parent it had at entry, even if a sibling finished before the save.
struct GroupPlan: Sendable {
  let group: Parallel
  let count: Int
  let width: Int
  private let items: [Value]
  private let locals: State
  let parent: State?

  init(_ group: Parallel, base: State, inherited: State?, progress: GroupProgress?) throws {
    self.group = group
    var scope = Scope(base, parent: inherited)
    switch group {
    case .items(_, let key, _, let concurrency, _):
      guard case .array(let values) = try scope.read(key) else { throw FlowError.typeMismatch(key) }
      items = values
      count = values.count
      width = concurrency
      parent = nil
      locals = [:]
    case .branches(let branches, _):
      let original = progress == nil ? base["runs"] : progress?.priorRuns
      guard case .object(let existing) = original ?? .object([:]) else {
        throw FlowError.typeMismatch("runs")
      }
      for (name, _) in branches {
        guard let local = existing[name] else { continue }
        guard case .object = local else {
          throw BranchFailure(name: name, cause: FlowError.typeMismatch(name))
        }
      }
      var visible = scope.values
      visible["runs"] = original
      parent = visible
      locals = existing
      items = []
      count = branches.count
      width = count
    }
  }

  func seed(_ i: Int) -> State {
    if case .items = group { return ["index": .int(i), "item": items[i]] }
    if case .object(let local) = locals[group.name(at: i)] { return local }
    return [:]
  }

  /// Keep the detailed stage history on the child. Publish only its local
  /// changes to the parent's named branch, never inherited fields.
  func publish(_ child: Run, at index: Int, progress: GroupProgress, into run: inout Run) throws {
    let name = group.name(at: index)
    let address = progress.address(index)
    run.children[name + progress.suffix] = child
    guard case .branches = group else { return }
    let base = seed(index)
    var scope = Scope(base)
    for key in base.keys.filter({ child.state[$0] == nil }).sorted() {
      try scope.delete(key)
    }
    for (key, value) in child.state.sorted(by: { $0.key < $1.key }) {
      if base[key]?.matchesRecord(value) == true { continue }
      try scope.set(key, value)
    }
    if !child.state.isEmpty || locals[name] != nil {
      var runs = locals
      if case .object(let existing) = run.state["runs"] { runs = existing }
      runs[name] = .object(child.state)
      run.state["runs"] = .object(runs)
    }
    run.record.commitLog.append(scope.commit(address, branch: name))
    run.record.commitLog.append(Commit(runtimeStageId: address, phase: .repeat))
  }

  func join(_ run: inout Run, progress: GroupProgress, inherited: State?) throws {
    guard case .items(_, let source, let dest, _, _) = group else { return }
    let output: [Value] = try (0..<count).map { i in
      guard let child = run.children[group.name(at: i) + progress.suffix] else {
        throw SessionError.invalidCheckpoint
      }
      return .object(child.state)
    }
    var scope = Scope(run.state, parent: inherited)
    _ = try scope.read(source)
    try scope.set(dest, .array(output))
    run.commit(progress.addresses[0], scope)
  }
}

struct Parked: Codable, Sendable {
  let name: String
  let execution: Execution
}

struct GroupProgress: Codable, Sendable {
  // The first visit keeps readable child names. A later visit retains the
  // previous records and gets its own storage keys from the stage counter.
  let suffix: String
  let addresses: [String]
  let priorRuns: Value?
  var next = 0
  var waiting: [Int: Parked] = [:]
  var issues: [Int: [BranchIssue]] = [:]

  func address(_ i: Int) -> String { addresses.count == 1 ? addresses[0] : addresses[i] }
  var orderedIssues: [BranchIssue] { issues.keys.sorted().flatMap { issues[$0] ?? [] } }
}
