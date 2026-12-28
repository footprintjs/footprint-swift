struct BranchFailure: Error {
  let name: String
  let cause: any Error
}

private struct BranchResult: Sendable {
  let index: Int
  let scope: Scope
  let error: (any Error)?
}

extension Run {
  /// Only the collecting task publishes results. Failure closes admission before
  /// the group drains, even when a child ignores cooperative cancellation.
  mutating func fork(_ scheduled: [(Stage, String)], policy: ForkPolicy, path: [String])
    async throws -> [BranchIssue]
  {
    let parent = state
    guard case .object(let initial) = parent["runs"] ?? .object([:]) else {
      throw FlowError.typeMismatch("runs")
    }
    let locals = try scheduled.map { stage, _ in
      guard case .object(let local) = initial[stage.id] ?? .object([:]) else {
        throw BranchFailure(name: stage.id, cause: FlowError.typeMismatch(stage.id))
      }
      return local
    }

    var issues = [Int: BranchIssue]()
    var runs = initial
    defer { if !runs.isEmpty { state["runs"] = .object(runs) } }
    try await withThrowingTaskGroup(of: BranchResult.self) { group in
      for (index, pair) in scheduled.enumerated() {
        let stage = pair.0
        group.addTask {
          try Task.checkCancellation()
          var scope = Scope(locals[index], parent: parent)
          do {
            try await stage.perform(&scope)
          } catch {
            try Task.checkCancellation()
            if isInterruption(error) { throw error }
            return BranchResult(index: index, scope: scope, error: error)
          }
          try Task.checkCancellation()
          return BranchResult(index: index, scope: scope, error: nil)
        }
      }

      for try await result in group {
        try Task.checkCancellation()
        let (stage, address) = scheduled[result.index]
        let name = stage.id
        // Publish only the result the collector has accepted. On a strict
        // failure this is the last result admitted, even as siblings drain.
        let updated = result.scope.applyingWrites(to: locals[result.index])
        if !updated.isEmpty || initial[name] != nil { runs[name] = .object(updated) }
        record.commitLog.append(result.scope.commit(address, branch: name))
        record.commitLog.append(Commit(runtimeStageId: address, phase: .repeat))
        if let error = result.error {
          guard policy == .bestEffort else {
            group.cancelAll()
            throw BranchFailure(name: name, cause: error)
          }
          issues[result.index] = BranchIssue(
            stageID: name, path: path + [name], runtimeStageID: address,
            errorType: String(describing: type(of: error)))
        }
      }
    }
    return scheduled.indices.compactMap { issues[$0] }
  }
}
