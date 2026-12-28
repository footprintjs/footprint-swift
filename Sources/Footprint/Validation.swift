import Foundation

extension Execution {
  func validateEnvelope(version: Int) throws {
    let used = spent ?? index
    guard generation > 0, generation <= used, used <= limit,
      version == 1 ? spent == nil && parallel == nil : spent != nil,
      (generation == 1) == (previousWaitID == nil)
    else { throw SessionError.invalidCheckpoint }
    var seen = Set<UUID>()
    try validateFrames(limit: limit, used: used, seen: &seen)
    guard active != nil, previousWaitID.map({ !seen.contains($0) }) ?? true else {
      throw SessionError.invalidCheckpoint
    }
  }

  // Check even the frames below a lazy mount before letting the host inspect them.
  private func validateFrames(limit: Int, used: Int, seen: inout Set<UUID>) throws {
    guard self.limit == limit, index > 0, index <= used,
      frames.first?.mount == "", frames.first?.address == "", frames.first?.signature == nil,
      frames.allSatisfy({ $0.pc >= 0 }),
      (parallel == nil) != (pending == nil)
    else { throw SessionError.invalidCheckpoint }
    if let pending {
      guard seen.insert(pending.id).inserted,
        pending.address == (path + [stage]).joined(separator: "/") + "#\(index-1)"
      else { throw SessionError.invalidCheckpoint }
    }
    if let parallel {
      guard !parallel.waiting.isEmpty else { throw SessionError.invalidCheckpoint }
      for child in parallel.waiting.values {
        try child.execution.validateFrames(limit: limit, used: used, seen: &seen)
      }
    }
  }
}

extension Flow {
  /// Restoring is synchronous. A lazy boundary checks its saved wiring as soon
  /// as the factory resolves, before any answer or child callback is invoked.
  func validateCursor(_ execution: Execution, start: Int = 0, inherited: State? = nil) throws {
    var flow = self
    var prefix = execution.frames.prefix(start + 1).dropFirst().map { $0.mount + "/" }.joined()
    var lastMount = -1
    for depth in start..<execution.frames.count {
      let frame = execution.frames[depth]
      guard flow.steps.indices.contains(frame.pc) else { throw SessionError.invalidCheckpoint }
      let step = flow.steps[frame.pc]
      if depth + 1 < execution.frames.count {
        let nested = execution.frames[depth + 1]
        guard case .mount(let mount) = step, nested.mount == mount.id,
          frame.run.children[mount.id] == nil,
          let suffix = nested.address.split(separator: "#").last, let index = Int(suffix),
          index > lastMount, index < execution.index - 1,
          nested.address == "\(prefix)\(mount.id)#\(index)"
        else { throw SessionError.invalidCheckpoint }
        prefix += mount.id + "/"
        lastMount = index
        if let child = mount.source.fixedFlow {
          guard nested.signature == nil else { throw SessionError.invalidCheckpoint }
          flow = child
        } else {
          guard nested.signature != nil else { throw SessionError.invalidCheckpoint }
          return
        }
      } else if let progress = execution.parallel {
        guard case .parallel(let group) = step else { throw SessionError.invalidCheckpoint }
        try group.validate(
          progress, execution: execution, run: frame.run,
          parent: depth == 0 ? inherited : nil, prefix: prefix)
      } else {
        guard case .question(let question) = step, question.id == execution.stage else {
          throw SessionError.invalidCheckpoint
        }
      }
    }
  }
}

extension Parallel {
  func validate(
    _ saved: GroupProgress, execution: Execution, run: Run, parent: State?, prefix: String
  ) throws {
    guard let plan = try? GroupPlan(self, base: run.state, inherited: parent, progress: saved),
      execution.stage == (id ?? "runs"),
      saved.next > 0, saved.next <= plan.count,
      saved.waiting.count <= plan.width,
      saved.next == plan.count || saved.waiting.count == plan.width,
      saved.waiting.keys.allSatisfy({ (0..<saved.next).contains($0) }),
      saved.issues.keys.allSatisfy({ (0..<saved.next).contains($0) && saved.waiting[$0] == nil }),
      saved.addresses.count == (id == nil ? plan.count : 1),
      saved.addresses.count <= execution.index
    else { throw SessionError.invalidCheckpoint }

    let first = execution.index - saved.addresses.count
    if !saved.suffix.isEmpty {
      guard saved.suffix == "@\(first)", run.children[name(at: 0)] != nil else {
        throw SessionError.invalidCheckpoint
      }
    }
    for (i, address) in saved.addresses.enumerated() {
      guard address == "\(prefix)\(id ?? name(at:i))#\(first+i)" else {
        throw SessionError.invalidCheckpoint
      }
    }
    for i in 0..<plan.count {
      let key = name(at: i) + saved.suffix
      let finished = i < saved.next && saved.waiting[i] == nil
      guard (run.children[key] != nil) == finished else { throw SessionError.invalidCheckpoint }
      if let child = saved.waiting[i] {
        guard child.name == key else { throw SessionError.invalidCheckpoint }
        try flow(at: i).validateCursor(child.execution, inherited: plan.parent)
      }
    }
  }
}
