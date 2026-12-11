module SmokeReportReadback {
  // Framing and byte equality are computed by SmokeReportWire. Readback
  // observes the result of the installed CLI decoding the archive it receives.
  type Frame = MatchesStdout | DiffersFromStdout | InvalidFrame
  type ProgressInput = UsableSnapshot | UnusableSnapshot | WrongSource
    | ContradictoryReason | TruthyUsable | MissingReason | RepeatedSource
  type ProgressResult = CommandFailed | InvalidJson | InvalidInputs | Inputs(List[ProgressInput])
  type Archive = { frame: Frame, progress: ProgressResult }
  type Phase = WaitingForReport | Comparing | ReadingBack | Accepted | Rejected
  type State = { phase: Phase, captured: Archive, producer: Archive }

  var s: State

  pure val usableReport: Archive = { frame: MatchesStdout, progress: Inputs([UsableSnapshot, UsableSnapshot]) }
  pure val rejectedReport: Archive = { frame: MatchesStdout, progress: CommandFailed }
  pure val unusableReport: Archive = { frame: MatchesStdout, progress: Inputs([UsableSnapshot, UnusableSnapshot]) }
  pure val wrongBytes: Archive = { ...usableReport, frame: DiffersFromStdout }
  pure val inputErrors = Set(UnusableSnapshot, WrongSource, ContradictoryReason, TruthyUsable, MissingReason, RepeatedSource)
  pure val reports = Set(
    usableReport, rejectedReport, unusableReport, wrongBytes, { ...usableReport, frame: InvalidFrame },
    { ...usableReport, progress: InvalidJson }, { ...usableReport, progress: InvalidInputs },
    { ...usableReport, progress: Inputs([]) }, { ...usableReport, progress: Inputs([UsableSnapshot]) },
    { ...usableReport, progress: Inputs([UsableSnapshot, UsableSnapshot, UsableSnapshot]) },
    { ...usableReport, progress: Inputs([UnusableSnapshot, UsableSnapshot]) },
  ).union(inputErrors.map(error => { ...usableReport, progress: Inputs([UsableSnapshot, error]) }))

  pure def acceptsProgress(progress: ProgressResult): bool = match progress {
    | Inputs(rows) => rows.length() == 2 and rows.foldl(true, (accepted, row) => accepted and row == UsableSnapshot)
    | _ => false
  }

  action init = s' = { phase: WaitingForReport, captured: rejectedReport, producer: rejectedReport }

  action capture(report: Archive): bool = all {
    s.phase == WaitingForReport,
    s' = { phase: Comparing, captured: report, producer: report },
  }

  action replaceProducer(report: Archive): bool = all {
    s.phase.in(Set(Comparing, ReadingBack)),
    s' = { ...s, producer: report },
  }

  action compareBytes = all {
    s.phase == Comparing,
    s' = { ...s, phase: if (s.captured.frame == MatchesStdout) ReadingBack else Rejected },
  }

  action readback(useProducer: bool): bool = all {
    s.phase == ReadingBack,
    val archive = if (useProducer) s.producer else s.captured
    s' = { ...s, phase: if (acceptsProgress(archive.progress)) Accepted else Rejected },
  }

  action done = all { s.phase.in(Set(Accepted, Rejected)), s' = s }

  action step = any {
    { nondet archive = reports.oneOf() capture(archive) },
    { nondet replacement = reports.oneOf() replaceProducer(replacement) },
    compareBytes,
    readback(false),
    done,
  }

  action checkAfterReplacement(captured: Archive, replacement: Archive, useProducer: bool): bool = match s.phase {
    | WaitingForReport => capture(captured)
    | Comparing =>
        if (s.producer == captured and captured != replacement) replaceProducer(replacement)
        else compareBytes
    | ReadingBack => readback(useProducer)
    | _ => done
  }
  action rejectedSnapshotStep = checkAfterReplacement(rejectedReport, usableReport, false)
  action usableSnapshotStep = checkAfterReplacement(usableReport, rejectedReport, false)
  action reopensProducerStep = checkAfterReplacement(rejectedReport, usableReport, true)

  action ignoresNativeStep =
    if (s.phase == ReadingBack) s' = { ...s, phase: Accepted }
    else rejectedSnapshotStep

  val Safety = s.phase.in(Set(Accepted, Rejected)) implies
    ((s.phase == Accepted) ==
      (s.captured.frame == MatchesStdout and s.captured.progress == Inputs([UsableSnapshot, UsableSnapshot])))
}
