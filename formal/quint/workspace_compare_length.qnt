module WorkspaceCompareLength {
  type Phase = Initial | Matching | Different | Stopped
  type Comparison = { phase: Phase, expected: int, actual: int, consumed: int, sameBytes: bool }

  var s: Comparison

  action init = s' = { phase: Initial, expected: 9, actual: 0, consumed: 0, sameBytes: false }

  action compare(actual: int, sameBytes: bool, unbounded: bool): bool = all {
    s.phase == Initial,
    s' = { ...s, actual: actual, sameBytes: sameBytes,
      consumed: if (unbounded or actual < s.expected) actual else s.expected,
      phase: if (not(unbounded) and actual != s.expected) Stopped
        else if (sameBytes and actual == s.expected) Matching else Different },
  }

  action matchingStep = compare(9, true, false)
  action differentStep = compare(9, false, false)
  action grewStep = compare(13, false, false)
  action shrankStep = compare(5, false, false)
  action unboundedTargetStep = compare(13, false, true)

  action step = any { matchingStep, differentStep, grewStep, shrankStep }

  val Safety = all {
    s.consumed <= s.expected,
    (s.phase == Matching or s.phase == Different) implies s.actual == s.expected,
    (s.phase == Matching) implies s.sameBytes,
  }
}
