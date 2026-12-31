// Checkpoints hold the committed state and the current question's draft. Even
// a sibling that is not active yet can be saved again under the new version.
extension Execution {
  mutating func restorePendingMerges(allowLegacy: Bool) throws {
    if let pending, let frame = frames.last {
      let edits = try pending.edits.restoringMerges(
        on: frame.run.state, allowLegacy: allowLegacy)
      self.pending = Pending(
        id: pending.id, address: pending.address, prompt: pending.prompt, edits: edits)
    } else if let parallel {
      self.parallel?.waiting = try parallel.waiting.mapValues { parked in
        var child = parked.execution
        try child.restorePendingMerges(allowLegacy: allowLegacy)
        return Parked(name: parked.name, execution: child)
      }
    }
  }
}

private extension Scope.Edits {
  func restoringMerges(on base: State, allowLegacy: Bool) throws -> Self {
    var writes = rows
    var patches = updates
    var values = overwrite
    var seen = Set<String>()
    var mergeCount = 0
    for (index, row) in rows.enumerated() {
      let key = row.path
      guard seen.insert(key).inserted else { throw SessionError.invalidCheckpoint }
      guard row.verb == .merge else { continue }
      mergeCount += 1
      guard case .object(let patch) = updates[key], overwrite[key] == nil,
        let saved = changed[key]
      else { throw SessionError.invalidCheckpoint }

      // A merge against an inherited value was already recorded as a set.
      // A merge row therefore always uses this frame's local committed base.
      let previous = base[key]
      if let current = try? mergingObject(patch, into: previous),
        saved.matchesRecord(.object(current))
      { continue }

      // The released writer required an object at the root. A nested array
      // contributed no fields, even when today's merge would reject a key clash.
      guard allowLegacy, case .object = previous ?? .object([:]),
        let old = try? mergingObject(patch, into: previous, rules: .legacy),
        saved.matchesRecord(.object(old))
      else { throw SessionError.invalidCheckpoint }

      writes[index] = Write(path: key, verb: .set, readKeys: row.readKeys)
      patches[key] = nil
      values[key] = saved
    }
    guard mergeCount == updates.count else { throw SessionError.invalidCheckpoint }
    return Self(
      reads: reads, rows: writes, overwrite: values, updates: patches, changed: changed)
  }
}
