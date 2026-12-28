import Foundation

private struct ChildResult: Sendable {
  let index: Int
  let execution: Execution
  let error: (any Error)?
}

extension GroupPlan {
  private func execute(_ index: Int, saved: Execution?, runtime: Runtime) async throws
    -> ChildResult
  {
    var child = saved ?? Execution(limit: runtime.budget.limit)
    if saved == nil {
      let initial = seed(index)
      child.frames[0].run.state = initial
      child.frames[0].run.record.initialState = initial
    }
    let local = Runtime(
      budget: runtime.budget, parent: parent,
      reply: saved == nil ? nil : runtime.reply)
    do {
      try await group.flow(at: index).walk(&child, runtime: local)
      return ChildResult(index: index, execution: child, error: nil)
    } catch {
      try Task.checkCancellation()
      if isInterruption(error) { throw error }
      return ChildResult(index: index, execution: child, error: error)
    }
  }

  /// A waiting item keeps its slot. Completed slots admit new work immediately.
  /// Only the collector can update the parent, even if workers ignore cancellation.
  func collect(
    _ progress: inout GroupProgress, run: inout Run, path: [String],
    runtime: Runtime
  ) async throws {
    try await withThrowingTaskGroup(of: ChildResult.self) { tasks in
      var active = 0
      if let key = progress.waiting.keys.min(),
        let parked = progress.waiting.removeValue(forKey: key)
      {
        tasks.addTask { try await execute(key, saved: parked.execution, runtime: runtime) }
        active += 1
      }
      while true {
        try Task.checkCancellation()
        while progress.next < count && active + progress.waiting.count < width {
          let index = progress.next
          progress.next += 1
          active += 1
          tasks.addTask { try await execute(index, saved: nil, runtime: runtime) }
        }
        guard let result = try await tasks.next() else { break }
        try Task.checkCancellation()
        active -= 1
        let index = result.index
        let name = group.name(at: index) + progress.suffix
        let child = result.execution
        if let error = result.error, !group.bestEffort {
          tasks.cancelAll()
          // Preserve this branch in both the failure snapshot and replay.
          // Item groups retain only the child and never map an incomplete batch.
          try publish(child.snapshot(), at: index, progress: progress, into: &run)
          throw BranchFailure(name: name, cause: (error as? BranchFailure)?.cause ?? error)
        }
        if result.error == nil && child.isWaiting {
          progress.waiting[index] = Parked(name: name, execution: child)
          continue
        }
        let address = progress.address(index)
        let prefix = path + [name]
        var issues = child.issues.map {
          BranchIssue(
            stageID: $0.stageID, path: prefix + $0.path,
            runtimeStageID: $0.runtimeStageID, errorType: $0.errorType)
        }
        if let error = result.error {
          issues.append(
            BranchIssue(
              stageID: name, path: prefix + child.path + [child.stage],
              runtimeStageID: address, errorType: String(describing: type(of: error))))
        }
        if !issues.isEmpty { progress.issues[index] = issues }
        try publish(child.snapshot(), at: index, progress: progress, into: &run)
      }
    }
  }
}

extension Parallel {
  func perform(_ execution: inout Execution, depth: Int, runtime: Runtime) async throws {
    let base = execution.frames[depth].run.state
    execution.stage = id ?? "runs"
    let plan = try GroupPlan(
      self, base: base, inherited: runtime.parent, progress: execution.parallel)
    var progress: GroupProgress
    if let saved = execution.parallel {
      progress = saved
    } else {
      let repeated = plan.count > 0 && execution.frames[depth].run.children[name(at: 0)] != nil
      let suffix = repeated ? "@\(execution.index)" : ""
      let addresses: [String]
      if let id {
        addresses = [try execution.next(id, runtime.budget)]
        // Reserve one visit per item, including empty child charts.
        try runtime.budget.admit(plan.count)
      } else {
        addresses = try (0..<plan.count).map { try execution.next(name(at: $0), runtime.budget) }
      }
      progress = GroupProgress(
        suffix: suffix, addresses: addresses, priorRuns: id == nil ? base["runs"] : nil)
    }
    execution.stage = id ?? "runs"
    execution.parallel = nil
    let path = execution.path
    do {
      try await plan.collect(
        &progress, run: &execution.frames[depth].run, path: path, runtime: runtime)
    } catch {
      execution.issues += progress.orderedIssues
      for child in progress.waiting.values {
        execution.frames[depth].run.children[child.name] = child.execution.snapshot()
      }
      throw error
    }
    if !progress.waiting.isEmpty {
      execution.parallel = progress
      return
    }
    execution.issues += progress.orderedIssues
    try plan.join(&execution.frames[depth].run, progress: progress, inherited: runtime.parent)
  }
}
