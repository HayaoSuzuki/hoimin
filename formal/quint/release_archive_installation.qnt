module ReleaseArchiveInstallation {
  type Image = Absent | Prior | Approved | Short | Grown | SameSizeEdit | WrongNames
  type Scenario = Exact | Shrinks | GrowsInZip | GrowsInTar | Edited | Renamed |
    ReadError | CloseError | ReplaceError
  type Phase = Idle | Writing | Verifying | Replacing | Done
  type Result = Pending | WriteFailed | VerificationFailed | ReplaceFailed | Installed
  type State = { scenario: Scenario, phase: Phase, prior: Image, output: Image, candidate: Image,
    result: Result, retried: bool }

  var s: State
  pure val initial: State = { scenario: Exact, phase: Idle, prior: Prior, output: Prior,
    candidate: Absent, result: Pending, retried: false }
  pure val scenarios = Set(Exact, Shrinks, GrowsInZip, GrowsInTar, Edited, Renamed,
    ReadError, CloseError, ReplaceError)
  action init = s' = initial

  action begin(scenario: Scenario, old: Image): bool = all {
    s.phase == Idle,
    s' = { ...initial, scenario: scenario, phase: Writing, prior: old, output: old },
  }

  pure def written(scenario: Scenario): Image = match scenario {
    | Shrinks => Short
    | GrowsInZip => Grown
    | Edited => SameSizeEdit
    | Renamed => WrongNames
    | ReadError => Short
    | _ => Approved
  }

  action write = all {
    s.phase == Writing,
    s' = if (Set(ReadError, CloseError).contains(s.scenario))
      { ...s, phase: Done, result: WriteFailed }
    else { ...s, phase: Verifying, candidate: written(s.scenario) },
  }

  action verify(sizesOnly: bool): bool = all {
    s.phase == Verifying,
    val matches = s.candidate == Approved or (sizesOnly and s.candidate == SameSizeEdit)
    s' = if (matches) { ...s, phase: Replacing }
      else { ...s, phase: Done, candidate: Absent, result: VerificationFailed },
  }

  action replace = all {
    s.phase == Replacing,
    s' = if (s.scenario == ReplaceError)
      { ...s, phase: Done, candidate: Absent, result: ReplaceFailed }
    else { ...s, phase: Done, candidate: Absent, output: s.candidate, result: Installed },
  }

  action retry = all {
    s.phase == Done and s.result != Installed and not(s.retried),
    s' = { ...s, phase: Writing, scenario: Exact, retried: true, result: Pending },
  }

  action advance(sizesOnly: bool): bool = match s.phase {
    | Writing => write
    | Verifying => verify(sizesOnly)
    | Replacing => replace
    | _ => s' = s
  }

  action step = if (s.phase == Idle) {
    nondet scenario = scenarios.oneOf()
    nondet prior = Set(Absent, Prior).oneOf()
    begin(scenario, prior)
  } else if (s.phase == Done and s.result != Installed and not(s.retried)) retry
  else advance(false)

  action sameSizeEditStep =
    if (s.phase == Idle) begin(Edited, Prior)
    else if (s.phase == Done and s.result != Installed and not(s.retried)) retry
    else advance(false)

  action sizeOnlyVerificationStep =
    if (s.phase == Idle) begin(Edited, Prior) else advance(true)

  val Safety = all {
    (s.phase == Done) iff s.result != Pending,
    (s.phase == Replacing) implies s.candidate == Approved,
    s.output == (if (s.result == Installed) Approved else s.prior),
    (s.phase == Done) implies s.candidate == Absent,
  }
}
