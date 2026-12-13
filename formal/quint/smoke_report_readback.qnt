module SmokeReportReadback {
  // Framing and byte equality are computed by SmokeReportWire. Readback
  // observes the result of the installed CLI decoding the archive it receives.
  type Frame = MatchesStdout | DiffersFromStdout | InvalidFrame
  type ProgressInput = UsableSnapshot | UnusableSnapshot | WrongSource
    | ContradictoryReason | TruthyUsable | MissingReason | RepeatedSource
  type ProgressResult = CommandFailed | InvalidJson | InvalidInputs | Inputs(List[ProgressInput])
  type Entry = Regular | SymlinkToRegular | Fifo | SymlinkToFifo | Directory | Missing
  type Archive = { entry: Entry, frame: Frame, progress: ProgressResult }
  type Phase = WaitingForReport | WaitingForWriter | Comparing | ReadingBack | Accepted | Rejected
  type State = { phase: Phase, captured: Archive, producer: Archive }

  var s: State

  pure val usableReport: Archive = {
    entry: Regular, frame: MatchesStdout, progress: Inputs([UsableSnapshot, UsableSnapshot]),
  }
  pure val rejectedReport: Archive = { ...usableReport, progress: CommandFailed }
  pure val unusableReport: Archive = { ...usableReport, progress: Inputs([UsableSnapshot, UnusableSnapshot]) }
  pure val wrongBytes: Archive = { ...usableReport, frame: DiffersFromStdout }
  pure val fifoReport = { ...rejectedReport, entry: Fifo }
  pure val linkedReport = { ...usableReport, entry: SymlinkToRegular }
  pure val inputErrors = Set(UnusableSnapshot, WrongSource, ContradictoryReason, TruthyUsable, MissingReason, RepeatedSource)
  pure val reports = Set(
    usableReport, rejectedReport, unusableReport, wrongBytes, { ...usableReport, frame: InvalidFrame },
    { ...usableReport, progress: InvalidJson }, { ...usableReport, progress: InvalidInputs },
    { ...usableReport, progress: Inputs([]) }, { ...usableReport, progress: Inputs([UsableSnapshot]) },
    { ...usableReport, progress: Inputs([UsableSnapshot, UsableSnapshot, UsableSnapshot]) },
    { ...usableReport, progress: Inputs([UnusableSnapshot, UsableSnapshot]) }, linkedReport,
    fifoReport, { ...rejectedReport, entry: SymlinkToFifo }, { ...rejectedReport, entry: Directory },
    { ...rejectedReport, entry: Missing },
  ).union(inputErrors.map(error => { ...usableReport, progress: Inputs([UsableSnapshot, error]) }))

  pure def acceptsProgress(progress: ProgressResult): bool = match progress {
    | Inputs(rows) => rows.length() == 2 and rows.foldl(true, (accepted, row) => accepted and row == UsableSnapshot)
    | _ => false
  }

  pure def isRegular(entry: Entry): bool = entry.in(Set(Regular, SymlinkToRegular))

  action init = s' = { phase: WaitingForReport, captured: rejectedReport, producer: rejectedReport }

  // FIFO inputs have no writer. The nonblocking open can still return a
  // descriptor, which the regular-file check then rejects.
  action openReport(report: Archive, blocking: bool): bool = all {
    s.phase == WaitingForReport,
    val phase = if (report.entry == Missing) Rejected
      else if (blocking and report.entry.in(Set(Fifo, SymlinkToFifo))) WaitingForWriter
      else Comparing
    s' = { phase: phase, captured: report, producer: report },
  }

  action capture(report: Archive): bool = openReport(report, false)

  action replaceProducer(report: Archive): bool = all {
    s.phase.in(Set(Comparing, ReadingBack)),
    s' = { ...s, producer: report },
  }

  action compareFrom(useProducer: bool): bool = all {
    s.phase == Comparing,
    val archive = if (useProducer) s.producer else s.captured
    val accepted = isRegular(archive.entry) and archive.frame == MatchesStdout
    s' = { ...s, phase: if (accepted) ReadingBack else Rejected },
  }

  action compareBytes = compareFrom(false)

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

  action fifoRejection(blocking: bool): bool = match s.phase {
    | WaitingForReport => openReport(fifoReport, blocking)
    | Comparing => compareBytes
    | _ => done
  }
  action rejectsFifoStep = fifoRejection(false)
  action blockingFifoOpenStep = fifoRejection(true)

  action replacesOpenedReportWithFifo(useProducer: bool): bool = match s.phase {
    | WaitingForReport => capture(usableReport)
    | Comparing =>
        if (s.producer == usableReport) replaceProducer(fifoReport)
        else compareFrom(useProducer)
    | ReadingBack => readback(false)
    | _ => done
  }
  action regularReplacedByFifoStep = replacesOpenedReportWithFifo(false)
  action reopensBeforeComparisonStep = replacesOpenedReportWithFifo(true)

  val Safety =
    s.phase != WaitingForWriter and
      (s.phase.in(Set(Accepted, Rejected)) implies
        ((s.phase == Accepted) == (s.captured.entry.in(Set(Regular, SymlinkToRegular))
          and s.captured.frame == MatchesStdout and s.captured.progress == Inputs([UsableSnapshot, UsableSnapshot]))))
}
