// The caller admits the retained output length before the artifact copy begins.
module ReduceArtifactCopy {
  type Phase = Pending | Checked | LengthMismatch | Grew | Shrank | Published
  type Copy = { phase: Phase, retained: int, observed: int, available: int, output: int }

  var s: Copy

  action init = s' = { phase: Pending, retained: 0, observed: 0, available: 0, output: -1 }

  action check(retained: int, observed: int): bool = all {
    s.phase == Pending,
    s' = { ...s, retained: retained, observed: observed, available: observed,
      phase: if (observed == retained) Checked else LengthMismatch },
  }

  action resize(available: int): bool = all {
    s.phase == Checked and s.available == s.observed and available != s.observed,
    s' = { ...s, available: available },
  }

  action copy(remeasure: bool): bool = all {
    s.phase == Checked,
    s' = if (remeasure or s.available == s.retained)
      { ...s, phase: Published, output: s.available }
    else { ...s, phase: if (s.available > s.retained) Grew else Shrank },
  }

  action checkAny = {
    nondet retained = 0.to(3).oneOf()
    nondet observed = 0.to(3).oneOf()
    check(retained, observed)
  }

  action resizeAny = {
    nondet available = 0.to(3).oneOf()
    resize(available)
  }

  action step = any { checkAny, resizeAny, copy(false) }

  action afterResize(retained: int, available: int, remeasure: bool): bool =
    if (s.phase == Pending) check(retained, retained)
    else if (s.available == s.observed) resize(available)
    else copy(remeasure)

  action growStep = afterResize(2, 3, false)
  action shrinkStep = afterResize(2, 1, false)
  action remeasureStep = afterResize(2, 3, true)
  action exactStep = if (s.phase == Pending) check(2, 2) else copy(false)
  action zeroStep = if (s.phase == Pending) check(0, 0) else copy(false)
  action mismatchStep = check(2, 3)

  val Safety = if (s.phase == Published) s.output == s.retained else s.output == -1
}
