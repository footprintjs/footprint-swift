public typealias Handler<T> = @Sendable (inout Scope) async throws -> T

/// A native closure used for a normal stage or a branch.
public struct Stage: Sendable {
  public let id: String
  let perform: Handler<Void>

  public init(_ id: String, _ perform: @escaping Handler<Void>) {
    self.id = id
    self.perform = perform
  }
}

enum Step: Sendable {
  case stage(Stage)
  case question(Question)
  case decision(String, Handler<String>, [Stage])
  case fork([Stage], ForkPolicy)
  case loop(String, String, Handler<Bool>)
  case mount(Mount)
  case parallel(Parallel)

  var id: String? {
    switch self {
    case .stage(let stage): stage.id
    case .question(let question): question.id
    case .decision(let id, _, _), .loop(let id, _, _): id
    case .mount(let mount): mount.id
    case .parallel(let group): group.id
    case .fork: nil
    }
  }
}

/// A reusable value. Each invocation owns all mutable state, IDs and child runs.
public struct Flow: Sendable {
  private(set) var steps: [Step] = []

  public init() {}

  private func adding(_ step: Step) -> Self {
    var copy = self
    copy.steps.append(step)
    return copy
  }

  public func stage(_ id: String, _ action: @escaping Handler<Void>) -> Self {
    then(Stage(id, action))
  }

  public func then(_ stage: Stage) -> Self { adding(.stage(stage)) }

  /// Pause once at each visit. Only an accepted reply publishes the stage's edits.
  public func question(
    _ id: String, prompt: @escaping Handler<Value>,
    receive: @escaping @Sendable (inout Scope, Value) throws -> AnswerDecision
  ) -> Self {
    adding(.question(Question(id: id, prompt: prompt, receive: receive)))
  }

  public func decide(_ id: String, branches: [Stage], choose: @escaping Handler<String>) -> Self {
    adding(.decision(id, choose, branches))
  }

  public func fork(_ branches: [Stage]) -> Self { fork(branches, policy: .failFast) }

  public func fork(_ branches: [Stage], policy: ForkPolicy) -> Self {
    adding(.fork(branches, policy))
  }

  public func repeatUntil(_ id: String, loopTo target: String, until: @escaping Handler<Bool>)
    -> Self
  {
    adding(.loop(id, target, until))
  }

  /// Input and output map destination names to source names.
  public func subflow(_ id: String, child: Flow, input: [String: String], output: [String: String])
    -> Self
  {
    subflow(id, child: child, input: input, output: output, arrayMerge: .replace)
  }

  /// Combine directly mapped arrays by replacement or append. Other values replace.
  public func subflow(
    _ id: String, child: Flow, input: [String: String], output: [String: String],
    arrayMerge: ArrayMerge
  ) -> Self {
    adding(
      .mount(Mount(id: id, source: .fixed(child), input: input, output: output, policy: arrayMerge))
    )
  }

  /// Resolve on entry and again after a restart if the child is still active.
  /// The factory should be repeatable. Use a session for children that can pause.
  public func lazySubflow(
    _ id: String, input: [String: String], output: [String: String],
    arrayMerge: ArrayMerge = .replace,
    _ load: @escaping @Sendable () async throws -> Flow
  ) -> Self {
    adding(
      .mount(Mount(id: id, source: .lazy(load), input: input, output: output, policy: arrayMerge)))
  }

  /// Each child starts with item and index. Output follows input order. Paused
  /// children retain a slot until they finish. The limit must be positive.
  public func mapItems(_ id: String, from: String, to: String, concurrency: Int, child: Flow)
    -> Self
  {
    adding(.parallel(.items(id, from, to, concurrency, child)))
  }

  /// Named flows can pause independently. Each writes under its own runs entry.
  public func fork(flows: [(String, Flow)], policy: ForkPolicy = .failFast) -> Self {
    adding(.parallel(.branches(flows, policy)))
  }

  public func run(maxStages: Int = 10_000) async throws -> Run {
    guard !hasQuestions else { throw SessionError.requiresSession }
    let session = session(revision: "local", maxStages: maxStages)
    switch try await session.start() {
    case .completed(let run, _): return run
    case .failed(let failure): throw failure.cause
    case .waiting: throw SessionError.requiresSession
    }
  }

  public func session(revision: String, maxStages: Int = 10_000) -> FlowSession {
    FlowSession(flow: self, revision: revision, limit: maxStages)
  }

  private var hasQuestions: Bool {
    steps.contains { step in
      switch step {
      case .question: true
      case .mount(let mount): mount.source.fixedFlow?.hasQuestions ?? false
      case .parallel(.items(_, _, _, _, let child)): child.hasQuestions
      case .parallel(.branches(let flows, _)): flows.contains { $0.1.hasQuestions }
      default: false
      }
    }
  }

  func validate() throws {
    var seen = Set<String>()
    func register(_ name: String) throws {
      try validateName(name)
      guard seen.insert(name).inserted else { throw FlowError.duplicateName(name) }
    }
    for (index, step) in steps.enumerated() {
      if let name = step.id { try register(name) }
      switch step {
      case .decision(_, _, let branches), .fork(let branches, _):
        guard !branches.isEmpty else { throw FlowError.emptyBranches }
        for branch in branches { try register(branch.id) }
      case .loop(_, let target, _):
        guard steps[..<index].contains(where: { $0.id == target }) else {
          throw FlowError.invalidTarget(target)
        }
      case .mount(let mount): try mount.source.fixedFlow?.validate()
      case .parallel(.items(_, let source, let target, let width, let child)):
        guard width > 0 else { throw FlowError.typeMismatch("concurrency") }
        try validateName(source)
        try validateName(target)
        try child.validate()
      case .parallel(.branches(let flows, _)):
        guard !flows.isEmpty else { throw FlowError.emptyBranches }
        for (id, child) in flows {
          try register(id)
          try child.validate()
        }
      case .stage, .question: break
      }
    }
  }
}
