module WorkspaceSnapshotLength {
  type Phase = Initial | Admitted | Stopped | Restored
  type Restore = { phase: Phase, expected: int, opened: int, actual: int, written: int }

  var s: Restore

  action init = s' = { phase: Initial, expected: 9, opened: 0, actual: 0, written: 0 }

  action openSnapshot(bytes: int): bool = all {
    s.phase == Initial,
    s' = { ...s, opened: bytes,
      phase: if (bytes == s.expected) Admitted else Stopped },
  }

  action restore(bytes: int, unbounded: bool): bool = all {
    s.phase == Admitted,
    s' = { ...s, actual: bytes,
      phase: if (unbounded or bytes == s.expected) Restored else Stopped,
      written: if (unbounded or bytes < s.expected) bytes else s.expected },
  }

  action scenario(opened: int, actual: int, unbounded: bool): bool =
    if (s.phase == Initial) openSnapshot(opened) else restore(actual, unbounded)

  action exactStep = scenario(9, 9, false)
  action grewBeforeOpenStep = scenario(13, 13, false)
  action shrankBeforeOpenStep = scenario(5, 5, false)
  action grewAfterOpenStep = scenario(9, 13, false)
  action shrankAfterOpenStep = scenario(9, 5, false)
  action unboundedReadStep = scenario(9, 13, true)

  action step = any { exactStep, grewBeforeOpenStep, shrankBeforeOpenStep,
    grewAfterOpenStep, shrankAfterOpenStep }

  val Safety = all {
    s.written <= s.expected,
    s.opened != s.expected implies s.written == 0,
    s.phase == Restored implies (s.actual == s.expected and s.written == s.expected),
  }
}
