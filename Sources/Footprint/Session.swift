import Foundation

public enum ForkPolicy: String, Sendable {
  case failFast, bestEffort
}

/// A portable diagnostic. Arbitrary error values may contain private application data.
public struct BranchIssue: Sendable, Equatable, Codable {
  public let stageID: String
  public let path: [String]
  public let runtimeStageID: String
  public let errorType: String
}

public struct FlowFailure: Sendable {
  public let stageID: String
  public let path: [String]
  public let cause: any Error
  public let partialRun: Run
  public let issues: [BranchIssue]
}

public enum FlowOutcome: Sendable {
  case completed(Run, issues: [BranchIssue])
  case failed(FlowFailure)
  case waiting(QuestionWait)
}

public enum SessionError: Error, Equatable {
  case inactive, invalidRevision, staleWait, requiresSession
  case invalidCheckpoint, unsupportedVersion, changedFlow
}

/// The actor admits one operation at a time, including while a callback suspends.
public actor FlowSession {
  private let flow: Flow
  private let revision: String
  private var ready: Execution?
  private var waiting: QuestionWait?

  init(flow: Flow, revision: String, limit: Int) {
    self.flow = flow
    self.revision = revision
    ready = Execution(limit: limit)
  }

  init(flow: Flow, revision: String, restored: Execution, bytes: Data) throws {
    self.flow = flow
    self.revision = revision
    ready = restored
    waiting = try restored.wait(bytes: bytes, history: nil)
  }

  /// Also redisplays a restored question without running its prompt again.
  public func start() async throws -> FlowOutcome {
    try Task.checkCancellation()
    if let waiting { return .waiting(waiting) }
    guard let execution = ready else { throw SessionError.inactive }
    ready = nil
    guard !revision.isEmpty else { throw SessionError.invalidRevision }
    try flow.validate()
    return try await advance(execution, response: nil)
  }

  public func resume(waitID: UUID, answer: Value) async throws -> FlowOutcome {
    try Task.checkCancellation()
    guard let execution = ready, let waiting else { throw SessionError.inactive }
    guard waiting.id == waitID else { throw SessionError.staleWait }
    ready = nil
    self.waiting = nil
    return try await advance(execution, response: (waiting, answer))
  }

  private func advance(_ initial: Execution, response: (QuestionWait, Value)?) async throws
    -> FlowOutcome
  {
    var execution = initial
    let prior = response == nil ? nil : initial.snapshot()
    let budget = StageBudget(execution)
    let runtime = Runtime(budget: budget, reply: response?.1)
    do {
      try await flow.walk(&execution, runtime: runtime)
    } catch let refusal as Refusal {
      guard var wait = response?.0 else { throw SessionError.invalidCheckpoint }
      wait.refusal = refusal.reason
      ready = initial
      waiting = wait
      return .waiting(wait)
    } catch {
      try Task.checkCancellation()
      if error is CancellationError || error is SessionError { throw error }
      let branch = error as? BranchFailure
      let name = branch?.name ?? execution.stage
      return .failed(
        FlowFailure(
          stageID: name, path: execution.path + [name], cause: branch?.cause ?? error,
          partialRun: execution.snapshot(), issues: execution.issues))
    }

    try Task.checkCancellation()
    if execution.isWaiting {
      execution.generation += 1
      execution.spent = budget.used
      execution.previousWaitID = response?.0.id
      let bytes = try flow.save(execution, revision: revision)
      let segment = execution.snapshot().segment(after: prior)
      let wait = try execution.wait(bytes: bytes, history: segment)
      try Task.checkCancellation()
      ready = execution
      waiting = wait
      return .waiting(wait)
    }
    return .completed(execution.frames[0].run, issues: execution.issues)
  }
}
