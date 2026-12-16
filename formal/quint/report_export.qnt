// Composition of named publication and the staging ledger across a blocking
// filesystem operation. Installation settles both models before the worker
// returns its receipt, which can still be delayed by private cleanup.
module ReportExportModel {
  const ALLOW_EARLY_RELEASE: bool
  import ReportPublicationModel(ALLOW_UNCHECKED = false) as P from "./report_publication"
  import ReportStagingBudgetModel(LIMITS = { decoded: 2, stored: 2, owned: 5, reserve: 2 })
    as B from "./report_staging_budget"

  type Wait = Waiting | InstallationUnconfirmed(int)
  type Operation = Idle | Syncing | ReadingBack | Installing
  type Alias = NoAlias | OwnedAlias | RetainedAlias
  type Route = Run | Verify | Preview | Other
  type OutputPath = NoPath | Unoccupied | Occupied | ConflictingArtifact
  type Admission = DefaultOutput | NamedArchive | Rejected
  type Handoff = { footerWritten: bool, operation: Operation, wait: Wait, alias: Alias }
  var handoff: Handoff

  pure def admit(route: Route, path: OutputPath): Admission =
    if (path == NoPath) DefaultOutput
    else if (route.in(Set(Run, Verify)) and path == Unoccupied) NamedArchive
    else Rejected

  action init = all {
    P::init, B::init,
    handoff' = { footerWritten: false, operation: Idle, wait: Waiting, alias: NoAlias },
  }

  action startArchive(route: Route, path: OutputPath, report: P::RunReport): bool = all {
    admit(route, path) == NamedArchive,
    P::start(report, false), B::idle, handoff' = handoff,
  }

  action start(report: P::RunReport): bool = startArchive(Run, Unoccupied, report)

  action feed = all {
    P::s.phase == P::Writing and P::s.liveRun == P::Running,
    B::feed(1), P::idle, handoff' = handoff,
  }

  action reserve(sample: B::Sample): bool = all {
    P::s.phase == P::Writing and not(handoff.footerWritten),
    B::reserve(1, sample, false), P::idle, handoff' = handoff,
  }

  // A representative final encoder write follows the live summary.
  action settle(passed: bool): bool = all {
    B::settle(if (passed) 1 else 0, passed), P::idle,
    handoff' = { ...handoff, footerWritten: handoff.footerWritten or
      (P::s.phase == P::Writing and P::runEnded and B::s.phase == B::Writing and passed) },
  }

  action finishRun = all {
    B::s.pending.bytes == 0,
    P::finishRun(false), B::idle, handoff' = handoff,
  }

  action failLiveOutput = all {
    P::failLiveOutput, B::idle, handoff' = handoff,
  }

  action observeWriteFailure = all {
    B::s.phase == B::Failed,
    P::abandonWrite(if (B::s.error == B::IoError) P::WriteFailed else P::CapacityFailed),
    B::idle, handoff' = handoff,
  }

  action closeFrame = all {
    B::s.phase == B::Writing and handoff.footerWritten,
    P::closeFrame(true, B::s.pending.bytes == 0),
    B::idle, handoff' = handoff,
  }

  action beginSync = all {
    P::s.phase == P::Sealed and handoff.operation == Idle,
    P::idle, B::idle, handoff' = { ...handoff, operation: Syncing },
  }

  action finishSync(passed: bool): bool = all {
    handoff.operation == Syncing,
    if (P::s.phase == P::Sealed) P::syncFile(passed) else P::idle,
    B::idle, handoff' = { ...handoff, operation: Idle },
  }

  action beginReadBack = all {
    P::s.phase == P::Synced and handoff.operation == Idle,
    P::idle, B::idle, handoff' = { ...handoff, operation: ReadingBack },
  }

  action finishReadBack(accepted: bool): bool = all {
    handoff.operation == ReadingBack,
    if (P::s.phase == P::Synced) P::checkArchive({ ...P::goodReadback, readerAccepted: accepted })
    else P::idle,
    B::idle, handoff' = { ...handoff, operation: Idle },
  }

  action competingFile = all { P::competingFile, B::idle, handoff' = handoff }

  // Stop and installation admission are ordered by the coordinator. Only an
  // already admitted operation can settle after the command stops waiting.
  action stop(reason: P::Failure): bool = all {
    handoff.operation != Installing,
    P::stop(reason), B::idle, handoff' = handoff,
  }

  action beginInstall = all {
    P::s.phase == P::Checked and handoff.operation == Idle,
    B::s.phase == B::Writing and B::s.pending.bytes == 0,
    P::idle, B::idle, handoff' = { ...handoff, operation: Installing },
  }

  action finishInstall(passed: bool, viaLink: bool): bool = all {
    handoff.operation == Installing,
    val installed = passed and P::s.destination == P::Vacant
    all {
      P::publish(P::temporaryId, passed, false),
      if (installed) B::observePublication else B::idle,
      handoff' = { ...handoff, operation: Idle,
        alias: if (installed and viaLink) OwnedAlias else NoAlias },
    },
  }

  action settleAlias(removed: bool): bool = all {
    handoff.alias == OwnedAlias,
    P::idle, B::idle,
    handoff' = { ...handoff, alias: if (removed) NoAlias else RetainedAlias },
  }

  // The caller can receive an unconfirmed result at the hard cutoff. This
  // is neither a receipt nor authority to remove a file still in use.
  action stopWaiting(interrupted: bool): bool = all {
    handoff.operation == Installing and handoff.wait == Waiting,
    P::idle, B::idle,
    val exit = if (interrupted or P::s.report.exit == 130) 130 else 2
    handoff' = { ...handoff, wait: InstallationUnconfirmed(exit) },
  }

  // The install attempt is known to the worker. The waiter still lacks a
  // receipt until the private unlink and any Drop retry have returned.
  action stopDuringCleanup(interrupted: bool): bool = all {
    handoff.operation == Idle and handoff.wait == Waiting,
    P::s.command == P::AwaitingExit,
    handoff.alias == OwnedAlias or
      (P::protectedCollision and P::s.temporary and B::s.phase == B::Failed),
    P::idle, B::idle,
    val exit = if (interrupted or P::s.report.exit == 130) 130 else 2
    handoff' = { ...handoff, wait: InstallationUnconfirmed(exit) },
  }

  // remove_open_dir can block after the last private file name has
  // gone. Its outcome has no further effect on the staging ledger.
  action stopDuringRemoval(interrupted: bool): bool = all {
    handoff.operation == Idle and handoff.wait == Waiting,
    P::s.command == P::AwaitingExit,
    not(P::s.temporary) and handoff.alias == NoAlias,
    B::s.staged == 0 and B::s.pending.bytes == 0,
    P::s.result == P::Saved or P::protectedCollision,
    P::idle, B::idle,
    val exit = if (interrupted or P::s.report.exit == 130) 130 else 2
    handoff' = { ...handoff, wait: InstallationUnconfirmed(exit) },
  }

  action releaseEarly = all {
    ALLOW_EARLY_RELEASE and handoff.operation == Installing and handoff.wait != Waiting,
    P::idle, B::observePublication, handoff' = handoff,
  }

  action cancelStaging = all {
    P::s.result != P::Pending and P::s.result != P::Saved,
    B::cancel, P::idle, handoff' = handoff,
  }

  action confirmDiscard = all {
    P::s.temporary and handoff.operation == Idle,
    B::s.phase == B::Failed and B::s.pending.bytes == 0,
    if (B::s.staged == 0) B::idle else B::cleanup,
    P::discardTemporary, handoff' = handoff,
  }

  action finishCommand = all {
    handoff.wait == Waiting,
    P::finishCommand, B::idle, handoff' = handoff,
  }

  action step = any {
    start(P::completeRun), startArchive(Verify, Unoccupied, P::incompleteRun), feed,
    reserve(B::enough), reserve(B::lowDestination), settle(true), settle(false),
    finishRun, failLiveOutput, observeWriteFailure, closeFrame,
    beginSync, finishSync(true), finishSync(false), beginReadBack,
    finishReadBack(true), finishReadBack(false), competingFile, stop(P::Deadline), stop(P::Interrupted),
    beginInstall, finishInstall(true, false), finishInstall(true, true), finishInstall(false, false),
    settleAlias(true), settleAlias(false), stopWaiting(false),
    stopWaiting(true), stopDuringCleanup(false), stopDuringCleanup(true),
    stopDuringRemoval(false), stopDuringRemoval(true), releaseEarly,
    cancelStaging, confirmDiscard, finishCommand,
  }

  action prepareThroughSync = any {
    start(P::incompleteRun), finishRun,
    all { P::runEnded, reserve(B::enough) }, settle(true),
    closeFrame, beginSync, finishSync(true),
  }

  action lateReceiptStep =
    if (P::s.phase != P::Checked) any { prepareThroughSync, beginReadBack, finishReadBack(true) }
    else if (handoff.operation == Idle) beginInstall
    else if (handoff.wait == Waiting) stopWaiting(false)
    else finishInstall(true, false)

  action cleanupCutoff(collision: bool): bool =
    if (P::s.phase == P::Finished) {
      if (collision and B::s.phase != B::Failed) cancelStaging
      else if (handoff.wait == Waiting) stopDuringCleanup(collision)
      else if (collision) confirmDiscard
      else settleAlias(false)
    } else if (P::s.phase != P::Checked) any { prepareThroughSync, beginReadBack, finishReadBack(true) }
    else if (handoff.operation == Idle) beginInstall
    else if (collision and P::s.destination == P::Vacant) competingFile
    else finishInstall(true, true)

  action aliasCutoffStep = cleanupCutoff(false)
  action collisionCutoffStep = cleanupCutoff(true)

  action removalCutoffStep =
    if (P::s.phase == P::Finished) stopDuringRemoval(false)
    else if (P::s.phase != P::Checked) any { prepareThroughSync, beginReadBack, finishReadBack(true) }
    else if (handoff.operation == Idle) beginInstall
    else finishInstall(true, false)

  action footerRefusalStep =
    if (P::s.phase == P::Initial) start(P::completeRun)
    else if (P::s.liveRun == P::Running) finishRun
    else if (B::s.phase == B::Writing) reserve(B::lowDestination)
    else observeWriteFailure

  action stoppedReadBackStep =
    if (P::s.phase == P::Finished) any { finishReadBack(true), finishCommand }
    else if (handoff.operation == ReadingBack) stop(P::Interrupted)
    else any { prepareThroughSync, beginReadBack }

  val lateCommit = handoff.wait == InstallationUnconfirmed(2) and P::s.result == P::Saved
  val rejectsFooter = P::s.result == P::Failed(P::CapacityFailed) and not(handoff.footerWritten)
  val cancelledPendingWrite = B::s.phase == B::Stopping and B::s.pending.bytes > 0
  val collisionRetainsCharge = P::protectedCollision and B::s.staged > 0 and P::s.temporary
  val ignoredReadBack = P::s.result == P::Failed(P::Interrupted) and handoff.operation == Idle and
    P::s.readback == P::noReadback and P::s.temporary and P::s.destination == P::Vacant
  val savedWithAlias = P::s.result == P::Saved and handoff.alias == RetainedAlias and
    B::s.staged == 0 and B::s.published > 0

  val Safety = all {
    P::Safety, B::Safety,
    (P::s.result == P::Saved) iff (B::s.phase == B::Published),
    (B::s.staged > 0 or B::s.pending.bytes > 0) implies P::s.temporary,
    (handoff.operation != Idle) implies all {
      P::s.temporary, B::s.staged > 0, B::s.pending.bytes == 0,
    },
    (handoff.operation == Installing) implies all {
      P::s.phase == P::Checked, B::s.staged > 0, B::s.pending.bytes == 0,
    },
    P::s.phase.in(Set(P::Sealed, P::Synced, P::Checked)) implies all {
      handoff.footerWritten, B::s.pending.bytes == 0, B::s.staged > 0,
    },
    (handoff.wait != Waiting) implies P::s.command == P::AwaitingExit,
    (handoff.alias != NoAlias) implies (P::s.result == P::Saved and B::s.staged == 0),
  }
}

module ReportExport { import ReportExportModel(ALLOW_EARLY_RELEASE = false).* }
module ReportExportReleasesEarly { import ReportExportModel(ALLOW_EARLY_RELEASE = true).* }
