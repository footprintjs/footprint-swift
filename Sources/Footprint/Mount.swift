import Foundation

public enum ArrayMerge: String, Sendable {
  case replace, append
}

struct Mount: Sendable {
  enum Source: Sendable {
    case fixed(Flow)
    case lazy(@Sendable () async throws -> Flow)

    var fixedFlow: Flow? {
      if case .fixed(let child) = self { return child }
      return nil
    }

    func resolve() async throws -> Flow {
      switch self {
      case .fixed(let child): return child
      case .lazy(let factory):
        let child = try await factory()
        try Task.checkCancellation()
        try child.validate()
        return child
      }
    }
  }

  let id: String
  let source: Source
  let input: [String: String]
  let output: [String: String]
  let policy: ArrayMerge

  func perform(_ execution: inout Execution, depth: Int, runtime: Runtime) async throws {
    let fresh = execution.frames.count == depth + 1
    if fresh { execution.stage = id }
    guard execution.frames[depth].run.children[id] == nil else {
      throw FlowError.repeatedMount(id)
    }
    var parent = Scope(execution.frames[depth].run.state, parent: runtime.parent)
    var initial = Scope([:])
    for (dest, key) in input.sorted(by: { $0.key < $1.key }) {
      try initial.set(dest, parent.read(key))
    }
    let flow: Flow
    if fresh {
      let address = try execution.next(id, runtime.budget)
      flow = try await source.resolve()
      var child = Frame(mount: id, address: address)
      if case .lazy = source {
        child.loaded = .init(initialState: flow)
        child.signature = try flow.identity()
      }
      child.run.commit(address, initial)
      execution.frames.append(child)
    } else if let cached = execution.frames[depth + 1].loaded?.withLock({ $0 }) {
      flow = cached
    } else {
      flow = try await source.resolve()
      if case .lazy = source {
        guard execution.frames[depth + 1].signature == (try flow.identity()) else {
          throw SessionError.changedFlow
        }
        try flow.validateCursor(execution, start: depth + 1)
        execution.frames[depth + 1].loaded?.withLock { $0 = flow }
      }
    }
    try await flow.walk(&execution, runtime: runtime.mounted, depth: depth + 1)
    if execution.isWaiting { return }
    execution.stage = id
    let child = execution.frames.removeLast()
    execution.frames[depth].run.children[id] = child.run
    for (dest, key) in output.sorted(by: { $0.key < $1.key }) {
      guard let value = child.run.state[key] else { throw FlowError.missing(key) }
      if policy == .append, case .array(let tail) = value, parent.values[dest] != nil {
        try parent.append(dest, tail)
      } else {
        try parent.set(dest, value)
      }
    }
    execution.frames[depth].run.commit(child.address, parent)
    execution.frames[depth].run.record.commitLog.append(
      Commit(runtimeStageId: child.address, phase: .exit))
  }
}
