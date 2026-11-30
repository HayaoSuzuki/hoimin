module ReduceFinalPublicationSpec {
  const REJECT_UNOBSERVED_COMPLETION: bool

  type Kind = Diff | Report | SetupReport
  type Work = Idle | Queued | Installing | Installed | AliasCleanupFailed | Failed | Skipped
  type Outcome = Waiting | Confirmed | Rejected | Unconfirmed
  type State = {
    kind: Kind, work: Work, outcome: Outcome, now: int, signal: bool,
    diff: bool, report: bool, mentionsDiff: bool, rolledBack: bool,
    prior: int, exit: int,
  }

  var s: State
  pure val cutoff = 10

  action init = s' = {
    kind: Report, work: Idle, outcome: Waiting, now: 0, signal: false,
    diff: false, report: false, mentionsDiff: false, rolledBack: false,
    prior: 0, exit: 0,
  }

  action queue(kind: Kind, paired: bool, prior: int): bool = all {
    s.work == Idle,
    s' = { ...s, kind: kind, prior: prior, diff: paired, work: Queued,
      mentionsDiff: kind == Report and paired },
  }

  action admit = all {
    s.work == Queued,
    s.outcome == Waiting,
    s.now < cutoff,
    s' = { ...s, now: 2, work: Installing },
  }

  action finish(installed: bool, aliasCleanupFailed: bool): bool = all {
    s.work == Installing,
    s' = { ...s, work: if (not(installed)) Failed
        else if (aliasCleanupFailed) AliasCleanupFailed else Installed,
      diff: s.diff or (installed and s.kind == Diff),
      report: installed and s.kind != Diff },
  }

  action stop(at: int, signal: bool, blocks: bool): bool = all {
    s.outcome == Waiting,
    s.work.in(Set(Queued, Installing, Installed, AliasCleanupFailed, Failed)),
    s.now <= at,
    val completed = s.work.in(Set(Installed, AliasCleanupFailed, Failed))
    val outcome = if (blocks and s.work == Installing) Waiting
      else if (s.work == Queued or (REJECT_UNOBSERVED_COMPLETION and completed)) Rejected
      else Unconfirmed
    s' = { ...s, now: at, signal: signal, outcome: outcome,
      exit: if (s.prior != 0) s.prior else if (at >= cutoff) 4 else 130 },
  }

  action skip = all {
    s.work == Queued,
    s.outcome == Rejected,
    s' = { ...s, work: Skipped },
  }

  action receiveWithPolicy(rejectAliasCleanup: bool): bool = all {
    s.outcome == Waiting,
    s.work.in(Set(Installed, AliasCleanupFailed, Failed)),
    val rejected = s.work == Failed or (s.work == AliasCleanupFailed and rejectAliasCleanup)
    s' = { ...s, outcome: if (rejected) Rejected else Confirmed,
      exit: if (s.prior != 0) s.prior else if (s.work == Installed) 0 else 3 },
  }

  action receive = receiveWithPolicy(false)

  action rollback(allowUnknown: bool): bool = all {
    s.kind == Report,
    s.diff,
    s.outcome == Rejected or (allowUnknown and s.outcome == Unconfirmed),
    s' = { ...s, diff: false, rolledBack: true },
  }

  action step = any {
    queue(Report, true, 3), queue(Diff, false, 0), queue(SetupReport, false, 2),
    admit, finish(true, false), finish(true, true), finish(false, false), skip, receive, rollback(false),
    stop(3, true, false), stop(10, false, false),
  }

  action held(kind: Kind, at: int, signal: bool, prior: int, blocks: bool,
      allowUnknown: bool): bool =
    if (s.work == Idle) queue(kind, kind == Report, prior)
    else if (s.work == Queued) admit
    else if (s.outcome == Waiting) stop(at, signal, blocks)
    else if (allowUnknown and s.diff) rollback(true)
    else if (s.work == Installing) finish(true, false)
    else s' = s

  action heldReportStep = held(Report, 10, false, 3, false, false)
  action interruptReportStep = held(Report, 3, true, 0, false, false)
  action heldDiffStep = held(Diff, 10, false, 0, false, false)
  action heldSetupReportStep = held(SetupReport, 10, false, 2, false, false)
  action blocksOnPublicationStep = held(Report, 10, false, 0, true, false)
  action rollsBackUnconfirmedStep = held(Report, 3, true, 0, false, true)

  action completedReportAtStop(installed: bool, at: int, signal: bool): bool =
    if (s.work == Idle) queue(Report, true, 0)
    else if (s.work == Queued) admit
    else if (s.work == Installing) finish(installed, false)
    else if (s.outcome == Waiting) stop(at, signal, false)
    else s' = s

  action installedReportInterruptStep = completedReportAtStop(true, 3, true)
  action failedReportDeadlineStep = completedReportAtStop(false, 10, false)

  action aliasFailure(kind: Kind, prior: int, rejectAliasCleanup: bool): bool =
    if (s.work == Idle) queue(kind, kind == Report, prior)
    else if (s.work == Queued) admit
    else if (s.work == Installing) finish(true, true)
    else if (s.outcome == Waiting) receiveWithPolicy(rejectAliasCleanup)
    else if (rejectAliasCleanup and s.diff) rollback(false)
    else s' = s

  action reportAliasFailureStep = aliasFailure(Report, 0, false)
  action diffAliasFailureStep = aliasFailure(Diff, 0, false)
  action setupAliasFailureStep = aliasFailure(SetupReport, 2, false)
  action treatsAliasFailureAsRejectionStep = aliasFailure(Report, 0, true)

  action queuedReportStep =
    if (s.work == Idle) queue(Report, true, 0)
    else if (s.outcome == Waiting) stop(3, true, false)
    else if (s.work == Queued) skip
    else if (s.diff) rollback(false)
    else s' = s

  action rejectedReportStep =
    if (s.work == Idle) queue(Report, true, 3)
    else if (s.work == Queued) admit
    else if (s.work == Installing) finish(false, false)
    else if (s.outcome == Waiting) receive
    else if (s.diff) rollback(false)
    else s' = s

  val Safety = all {
    s.now >= cutoff or s.signal implies s.outcome != Waiting,
    (s.outcome != Waiting and s.prior != 0) implies s.exit == s.prior,
    s.rolledBack implies s.outcome == Rejected,
    (s.report and s.mentionsDiff) implies s.diff,
    s.outcome == Unconfirmed implies not(s.rolledBack),
  }
}

module ReduceFinalPublication {
  import ReduceFinalPublicationSpec(REJECT_UNOBSERVED_COMPLETION=false).*
}

module ReduceFinalPublicationRejectsUnobservedCompletion {
  import ReduceFinalPublicationSpec(REJECT_UNOBSERVED_COMPLETION=true).*
}
