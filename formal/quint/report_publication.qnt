// Named compressed archives are private until the exact staged file is readable.
module ReportPublicationModel {
  const ALLOW_UNCHECKED: bool

  type RunReport = { jsonl: int, exit: int, finalEvent: bool }
  type Entry = Vacant | Existing(int) | Published((int, int))
  type Phase = Initial | Writing | Sealed | Synced | Checked | Finished
  type Failure = DestinationOccupied | CapacityFailed | WriteFailed | CloseFailed | SyncFailed |
    ReadbackFailed | PublishFailed | LiveOutputFailed | Deadline | Interrupted
  type Result = Pending | Saved | Failed(Failure)
  type Run = NotStarted | Running | Ended | SummarySent(int)
  type Diagnostic = Quiet | SaveError(Failure)
  type Command = AwaitingExit | Returned(int)
  // readerAccepted summarizes the same-version progress checks for one input.
  type Readback = { file: int, decoded: int, readerAccepted: bool }
  type State = { phase: Phase, report: RunReport, destination: Entry, protected: int,
    temporary: bool, synced: bool, readback: Readback, result: Result,
    liveRun: Run, ranTest: bool, diagnostic: Diagnostic, command: Command }

  var s: State

  pure val completeRun: RunReport = { jsonl: 1, exit: 0, finalEvent: true }
  pure val incompleteRun: RunReport = { jsonl: 2, exit: 4, finalEvent: true }
  pure val baselineFailed: RunReport = { jsonl: 3, exit: 3, finalEvent: true }
  pure val missingFinalEvent: RunReport = { jsonl: 4, exit: 4, finalEvent: false }
  pure val cancelledRun: RunReport = { jsonl: 5, exit: 130, finalEvent: true }
  pure val temporaryId = 1
  pure val noReadback: Readback = { file: 0, decoded: 0, readerAccepted: false }

  pure def exactReadback(report: RunReport, readback: Readback): bool = all {
    readback.file == temporaryId, readback.decoded == report.jsonl,
    readback.readerAccepted, report.finalEvent,
  }

  pure def exitStatus(report: RunReport, result: Result): int = match result {
    | Failed(reason) => if (report.exit == 130 or reason == Interrupted) 130
      else if (reason == Deadline and report.exit != 2) 4
      else 2
    | _ => report.exit
  }

  pure def recordFailure(state: State, reason: Failure): State =
    { ...state, phase: Finished, result: Failed(reason), diagnostic: SaveError(reason) }

  action init = s' = { phase: Initial, report: completeRun, destination: Vacant, protected: 0,
    temporary: false, synced: false, readback: noReadback, result: Pending,
    liveRun: NotStarted, ranTest: false, diagnostic: Quiet, command: AwaitingExit }

  action idle = s' = s

  action start(report: RunReport, existing: bool): bool = all {
    s.phase == Initial,
    val started = { ...s, report: report }
    s' = if (existing) recordFailure({ ...started, destination: Existing(41), protected: 41 }, DestinationOccupied)
      else { ...started, phase: Writing, temporary: true, liveRun: Running },
  }

  action abandonWrite(reason: Failure): bool = all {
    s.phase == Writing,
    reason.in(Set(WriteFailed, CapacityFailed)),
    s' = recordFailure(s, reason),
  }

  action failWrite = abandonWrite(WriteFailed)
  action failCapacity = abandonWrite(CapacityFailed)

  // Ordinary execution controls govern this representative later test. An
  // archive failure neither changes the run result nor gates this work.
  action executeNextMutant = all {
    s.liveRun == Running and not(s.ranTest),
    s' = { ...s, ranTest: true },
  }

  action finishRun(rewriteExit: bool): bool = all {
    s.liveRun == Running,
    val summaryExit = if (rewriteExit) exitStatus(s.report, s.result) else s.report.exit
    s' = { ...s, liveRun: if (s.report.finalEvent) SummarySent(summaryExit) else Ended },
  }

  action failLiveOutput = all {
    s.liveRun == Running,
    val exit = if (s.report.exit == 130) 130 else 2
    val failed = { ...s, liveRun: Ended, report: { ...s.report, exit: exit, finalEvent: false } }
    s' = if (s.result == Pending) recordFailure(failed, LiveOutputFailed) else failed,
  }

  val runEnded = s.liveRun == Ended or s.liveRun == SummarySent(s.report.exit)

  action closeFrame(passed: bool, writesSettled: bool): bool = all {
    s.phase == Writing and runEnded and writesSettled,
    s' = if (passed) { ...s, phase: Sealed } else recordFailure(s, CloseFailed),
  }

  action syncFile(passed: bool): bool = all {
    s.phase == Sealed,
    s' = if (passed) { ...s, phase: Synced, synced: true } else recordFailure(s, SyncFailed),
  }

  action checkArchive(readback: Readback): bool = all {
    s.phase == Synced,
    s' = if (exactReadback(s.report, readback)) { ...s, phase: Checked, readback: readback }
      else recordFailure(s, ReadbackFailed),
  }

  // The caller-selected directory is retained. An entry may appear at the
  // final name between opening the private file and publishing it.
  action competingFile = all {
    s.temporary and s.result == Pending and s.destination == Vacant,
    s' = { ...s, destination: Existing(42), protected: 42 },
  }

  action publish(file: int, passed: bool, overwrite: bool): bool = all {
    s.phase == Checked or (ALLOW_UNCHECKED and s.phase == Synced),
    s' = if (s.destination != Vacant and not(overwrite)) recordFailure(s, DestinationOccupied)
      else if (file != temporaryId or not(passed)) recordFailure(s, PublishFailed)
      else { ...s, phase: Finished, result: Saved, destination: Published((file, s.report.jsonl)),
        temporary: false },
  }

  action stop(reason: Failure): bool = all {
    s.temporary and s.result == Pending and runEnded and reason.in(Set(Deadline, Interrupted)),
    s' = recordFailure(s, reason),
  }

  action discardTemporary = all {
    s.phase == Finished and s.temporary,
    s' = { ...s, temporary: false },
  }

  action finishCommand = all {
    s.phase == Finished and s.liveRun != Running and s.command == AwaitingExit,
    s' = { ...s, command: Returned(exitStatus(s.report, s.result)) },
  }

  val goodReadback = { file: temporaryId, decoded: s.report.jsonl, readerAccepted: true }

  action step = {
    nondet report = Set(completeRun, incompleteRun, baselineFailed, missingFinalEvent, cancelledRun).oneOf()
    any {
      start(report, false), start(report, true), failWrite, failCapacity, executeNextMutant, finishRun(false),
      failLiveOutput,
      closeFrame(true, true), closeFrame(false, true),
      syncFile(true), syncFile(false), competingFile, checkArchive(goodReadback),
      checkArchive({ ...goodReadback, readerAccepted: false }),
      checkArchive({ ...goodReadback, file: temporaryId + 1 }),
      checkArchive({ ...goodReadback, decoded: s.report.jsonl + 1 }),
      publish(temporaryId, true, false), publish(temporaryId, false, false),
      publish(temporaryId + 1, true, false), stop(Deadline), stop(Interrupted), discardTemporary,
      finishCommand,
    }
  }

  action saveScenario(report: RunReport, readerAccepts: bool, race: bool, overwrite: bool): bool =
    match s.phase {
      | Initial => start(report, false)
      | Writing => if (s.liveRun == Running) finishRun(false) else closeFrame(true, true)
      | Sealed => syncFile(true)
      | Synced => checkArchive({ ...goodReadback, readerAccepted: readerAccepts })
      | Checked => if (race and s.destination == Vacant) competingFile
        else publish(temporaryId, true, overwrite)
      | Finished => if (s.temporary) discardTemporary else finishCommand
    }

  action savedIncompleteStep = saveScenario(incompleteRun, true, false, false)
  action unreadableArchiveStep = saveScenario(completeRun, false, false, false)
  action lateCollisionStep = saveScenario(completeRun, true, true, false)
  action overwriteCollisionStep = saveScenario(completeRun, true, true, true)

  action saveFailureWhileRunningStep =
    if (s.phase == Initial) start(completeRun, false)
    else if (s.phase == Writing) failCapacity
    else if (s.liveRun == Running and not(s.ranTest)) executeNextMutant
    else if (s.liveRun == Running) finishRun(false)
    else if (s.temporary) discardTemporary
    else finishCommand

  val savedIncomplete = s.result == Saved and s.report.exit == 4
  val rejectedReadback = s.result == Failed(ReadbackFailed)
  val protectedCollision = s.result == Failed(DestinationOccupied) and s.destination == Existing(42)
  val runSucceededAfterSaveFailure = s.liveRun == SummarySent(0) and s.ranTest and
    s.result == Failed(CapacityFailed) and s.command == Returned(2)

  val Safety = all {
    (s.result != Pending) == (s.phase == Finished),
    (s.destination == Published((temporaryId, s.report.jsonl))) == (s.result == Saved),
    (s.result == Saved) implies (s.synced and exactReadback(s.report, s.readback) and not(s.temporary)),
    (s.protected != 0) implies (s.destination == Existing(s.protected)),
    (s.result == Saved) implies exitStatus(s.report, s.result) == s.report.exit,
    match s.liveRun {
      | SummarySent(exit) => s.report.finalEvent and exit == s.report.exit
      | _ => true
    },
    match s.result {
      | Failed(reason) => s.diagnostic == SaveError(reason)
      | _ => s.diagnostic == Quiet
    },
    match s.command {
      | Returned(exit) => s.result != Pending and s.liveRun != Running and exit == exitStatus(s.report, s.result)
      | _ => true
    },
  }
}

module ReportPublication { import ReportPublicationModel(ALLOW_UNCHECKED = false).* }
module ReportPublicationSkipsReadback { import ReportPublicationModel(ALLOW_UNCHECKED = true).* }
