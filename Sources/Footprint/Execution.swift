import Foundation
import os

struct Frame: Sendable {
  var run = Run()
  var pc = 0
  var mount = ""
  var address = ""
  var signature: Data?
  // Copies of a pending frame share only the verified definition. This lets a
  // refusal roll back all draft edits without losing the restored loader result.
  var loaded: OSAllocatedUnfairLock<Flow?>?
}

struct Execution: Sendable, Codable {
  var runID = UUID()
  var generation = 0
  var pending: Pending?
  var parallel: GroupProgress?
  var spent: Int?
  var isWaiting: Bool { pending != nil || parallel != nil }
  var previousWaitID: UUID?
  let limit: Int
  var index = 0
  var frames = [Frame()]
  var issues: [BranchIssue] = []
  var stage = ""

  var path: [String] { frames.dropFirst().map(\.mount) }

  mutating func next(_ name: String, _ budget: StageBudget) throws -> String {
    stage = name
    try budget.admit()
    defer { index += 1 }
    return (path + [name]).joined(separator: "/") + "#\(index)"
  }

  /// Include in-progress children without publishing their output to the parent.
  func snapshot() -> Run {
    var result = frames[frames.count - 1].run
    if let parallel {
      for child in parallel.waiting.values {
        result.children[child.name] = child.execution.snapshot()
      }
    }
    for depth in frames.indices.dropFirst().reversed() {
      var parent = frames[depth - 1].run
      parent.children[frames[depth].mount] = result
      result = parent
    }
    return result
  }
}

extension Flow {
  func walk(_ execution: inout Execution, runtime: Runtime, depth: Int = 0) async throws {
    while execution.frames[depth].pc < steps.count {
      try Task.checkCancellation()
      let pc = execution.frames[depth].pc
      switch steps[pc] {
      case .stage(let stage):
        let address = try execution.next(stage.id, runtime.budget)
        try await execution.frames[depth].run.call(address, stage.perform, runtime)
      case .question(let question):
        if execution.pending != nil {
          guard let reply = runtime.reply, execution.stage == question.id else {
            throw SessionError.invalidCheckpoint
          }
          try execution.answer(reply, question: question, runtime: runtime)
        } else {
          let address = try execution.next(question.id, runtime.budget)
          var scope = Scope(execution.frames[depth].run.state, parent: runtime.parent)
          let prompt: Value
          do {
            prompt = try await question.prompt(&scope)
            try Task.checkCancellation()
          } catch {
            if runtime.keepEdits(for: error) { execution.frames[depth].run.commit(address, scope) }
            throw error
          }
          execution.pending = Pending(
            id: UUID(), address: address, prompt: prompt, edits: scope.edits)
          return
        }
      case .decision(let name, let choose, let branches):
        let address = try execution.next(name, runtime.budget)
        let chosen = try await execution.frames[depth].run.call(address, choose, runtime)
        guard let stage = branches.first(where: { $0.id == chosen }) else {
          throw FlowError.invalidTarget(chosen)
        }
        let target = try execution.next(stage.id, runtime.budget)
        try await execution.frames[depth].run.call(target, stage.perform, runtime)
      case .fork(let branches, let policy):
        let scheduled = try branches.map { ($0, try execution.next($0.id, runtime.budget)) }
        // An invalid shared container belongs to the fork, before any branch ran.
        execution.stage = "runs"
        let path = execution.path
        let issues = try await execution.frames[depth].run.fork(
          scheduled, policy: policy, path: path)
        execution.issues += issues
      case .loop(let name, let target, let until):
        let address = try execution.next(name, runtime.budget)
        let done = try await execution.frames[depth].run.call(address, until, runtime)
        if !done {
          guard let index = steps[..<pc].firstIndex(where: { $0.id == target }) else {
            throw FlowError.invalidTarget(target)
          }
          execution.frames[depth].pc = index
          continue
        }
      case .mount(let mount):
        try await mount.perform(&execution, depth: depth, runtime: runtime)
        if execution.isWaiting { return }
      case .parallel(let group):
        try await group.perform(&execution, depth: depth, runtime: runtime)
        if execution.isWaiting { return }
      }
      execution.frames[depth].pc += 1
    }
    try Task.checkCancellation()
  }

}

extension Run {
  mutating func commit(_ address: String, _ scope: Scope) {
    state = scope.committed(to: state)
    record.commitLog.append(scope.commit(address))
  }

  fileprivate mutating func call<T: Sendable>(
    _ address: String, _ action: Handler<T>, _ runtime: Runtime
  ) async throws
    -> T
  {
    try Task.checkCancellation()
    var scope = Scope(state, parent: runtime.parent)
    do {
      let result = try await action(&scope)
      try Task.checkCancellation()
      commit(address, scope)
      return result
    } catch {
      if runtime.keepEdits(for: error) { commit(address, scope) }
      throw error
    }
  }
}
