import Foundation
import os

/// One admission counter for the root and every descendant. Never hold the
/// lock across a callback. Only the number consumed crosses a process boundary.
struct StageBudget: Sendable {
  private let consumed: OSAllocatedUnfairLock<Int>
  let limit: Int
  init(_ execution: Execution) {
    limit = execution.limit
    consumed = OSAllocatedUnfairLock(initialState: execution.spent ?? execution.index)
  }
  var used: Int { consumed.withLock { $0 } }
  func admit(_ count: Int = 1) throws {
    try Task.checkCancellation()
    try consumed.withLock { used in
      guard used <= limit, count <= limit - used else { throw FlowError.stageLimit(limit) }
      used += count
    }
  }
}

struct Runtime: Sendable {
  let budget: StageBudget
  var parent: State?
  var reply: Value?

  var mounted: Self { Runtime(budget: budget, reply: reply) }

  func keepEdits(for error: any Error) -> Bool {
    // A named branch has a parent snapshot. Root, item and mounted
    // child stages keep their ordinary commit-on-success behaviour.
    parent != nil && !isInterruption(error) && !Task.isCancelled
  }
}

struct Refusal: Error { let reason: String }

func isInterruption(_ error: any Error) -> Bool {
  if case FlowError.stageLimit = error { return true }
  return error is CancellationError || error is SessionError || error is Refusal
}
