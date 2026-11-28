module ReduceFinalArtifacts {
  type Phase = Initial | Settled | DiffHandled | Done
  type Artifact = Absent | Existing | Published
  type Session = { phase: Phase, stop: int, certified: bool, diff: Artifact, report: Artifact,
    hadDiff: bool, hadReport: bool, diffError: int, reportError: int, exit: int, rollbackFailed: bool }

  var s: Session

  action init = s' = { phase: Initial, stop: 0, certified: false, diff: Absent, report: Absent,
    hadDiff: false, hadReport: false, diffError: 0, reportError: 0, exit: 0, rollbackFailed: false }

  action settle(stop: int, certified: bool, hadDiff: bool, hadReport: bool): bool = all {
    s.phase == Initial,
    s' = { ...s, phase: Settled, stop: stop, certified: certified, hadDiff: hadDiff, hadReport: hadReport,
      diff: if (hadDiff) Existing else Absent, report: if (hadReport) Existing else Absent },
  }

  action handleDiff(error: int): bool = {
    val failure = if (not(s.certified)) 0 else if (s.hadDiff) 3 else error
    all {
      s.phase == Settled,
      s' = { ...s, phase: DiffHandled, diffError: failure,
        diff: if (s.certified and failure == 0) Published else s.diff },
    }
  }

  action handleReport(error: int, unlink: bool, overrideStop: bool): bool = {
    val failure = if (s.hadReport) 3 else error
    val rollback = failure != 0 and s.diff == Published
    val primary = if (s.stop != 0) s.stop else s.diffError
    all {
      s.phase == DiffHandled,
      s' = { ...s, phase: Done, reportError: failure,
        report: if (failure == 0) Published else s.report,
        diff: if (rollback and unlink) Absent else s.diff,
        rollbackFailed: rollback and not(unlink),
        exit: if (primary == 0 or (overrideStop and failure != 0)) failure else primary },
    }
  }

  action chooseSession = {
    nondet stop = Set(0, 2, 3, 4, 130).oneOf()
    nondet certified = Set(false, true).oneOf()
    nondet hadDiff = Set(false, true).oneOf()
    nondet hadReport = Set(false, true).oneOf()
    all { certified implies stop != 2, settle(stop, certified, hadDiff, hadReport) }
  }

  action chooseReport = {
    nondet error = Set(0, 3, 4).oneOf()
    nondet unlink = Set(false, true).oneOf()
    handleReport(error, unlink, false)
  }

  action step = any { chooseSession, handleDiff(0), handleDiff(3), handleDiff(4), chooseReport }

  action scenario(stop: int, certified: bool, hadDiff: bool, hadReport: bool,
      reportError: int, unlink: bool, overrideStop: bool): bool = match s.phase {
    | Initial => settle(stop, certified, hadDiff, hadReport)
    | Settled => handleDiff(0)
    | _ => handleReport(reportError, unlink, overrideStop)
  }

  action completeStep = scenario(0, true, false, false, 0, true, false)
  action baselineCollisionStep = scenario(2, false, false, true, 0, true, false)
  action interruptedDiffCollisionStep = scenario(130, true, true, false, 0, true, false)
  action bothCollideStep = scenario(0, true, true, true, 0, true, false)
  action timedOutRollbackStep = scenario(4, true, false, true, 0, true, false)
  action failedRollbackStep = scenario(0, true, false, true, 0, false, false)
  action reportErrorStep = scenario(0, false, false, false, 3, true, false)
  action replacesStopStep = scenario(2, false, false, true, 0, true, true)

  val Safety = all {
    (s.phase == Done and s.stop != 0) implies s.exit == s.stop,
    (s.phase == Done and s.stop == 0) implies s.exit == (if (s.diffError != 0) s.diffError else s.reportError),
    (s.diff == Existing) == s.hadDiff,
    (s.report == Existing) == s.hadReport,
    (s.diff == Published) implies s.certified,
    (s.phase == Done and s.diff == Published and s.report != Published) implies s.rollbackFailed,
  }
}
