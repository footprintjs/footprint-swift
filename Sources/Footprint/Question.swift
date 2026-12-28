import Foundation

public enum AnswerDecision: Sendable, Equatable {
  case accept
  case refuse(String)
}

/// Save checkpoint privately before presenting the prompt. The app must claim
/// (runID, generation) atomically before resuming from independent sessions.
public struct QuestionWait: Sendable {
  public let runID: UUID
  public let id: UUID
  public let generation: Int
  public let path: [String]
  public let questionID: String
  public let prompt: Value
  public let checkpoint: Data
  public let previousWaitID: UUID?
  /// Committed history since the previous wait. Absent on redisplaying a restore.
  public let history: Run?
  public internal(set) var refusal: String?
}

struct Question: Sendable {
  let id: String
  let prompt: Handler<Value>
  let receive: @Sendable (inout Scope, Value) throws -> AnswerDecision
}

struct Pending: Sendable, Codable {
  let id: UUID
  let address: String
  let prompt: Value
  let edits: Scope.Edits
}

extension Execution {
  var active: (Pending, [String], String)? {
    if let pending { return (pending, path + [stage], stage) }
    guard let parallel, let index = parallel.waiting.keys.min(),
      let child = parallel.waiting[index],
      let (question, suffix, name) = child.execution.active
    else { return nil }
    return (question, path + [child.name] + suffix, name)
  }

  func wait(bytes: Data, history: Run?) throws -> QuestionWait {
    guard let (pending, route, name) = active else { throw SessionError.invalidCheckpoint }
    return QuestionWait(
      runID: runID, id: pending.id, generation: generation, path: route,
      questionID: name, prompt: pending.prompt, checkpoint: bytes,
      previousWaitID: previousWaitID, history: history)
  }

  mutating func answer(_ reply: Value, question: Question, runtime: Runtime) throws {
    guard let pending else { throw SessionError.invalidCheckpoint }
    let depth = frames.count - 1
    var draft = Scope(frames[depth].run.state, applying: pending.edits, parent: runtime.parent)
    do {
      let decision = try question.receive(&draft, reply)
      try Task.checkCancellation()
      if case .refuse(let reason) = decision { throw Refusal(reason: reason) }
    } catch {
      if runtime.keepEdits(for: error) { frames[depth].run.commit(pending.address, draft) }
      throw error
    }
    frames[depth].run.commit(pending.address, draft)
    self.pending = nil
  }
}

extension Run {
  /// Cut a view of the live log. The live run still owns its full history.
  func segment(after previous: Run?) -> Run {
    guard let previous else { return self }
    var segment = self
    segment.record.initialState = previous.state
    segment.record.commitLog = Array(record.commitLog.dropFirst(previous.record.commitLog.count))
    for (id, child) in children {
      segment.children[id] = child.segment(after: previous.children[id])
    }
    return segment
  }
}
