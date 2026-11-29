module ReduceOutputCopyStop {
  type Phase = Idle | Copying | Returned | Joined | Finished
  type Stop = Running | Deadline | Interrupted
  type State = { phase: Phase, stop: Stop, graceExpired: bool, staged: bool,
    trialOutput: bool, cleanupReady: bool, report: bool }
  var s: State

  action init = s' = { phase: Idle, stop: Running, graceExpired: false,
    staged: false, trialOutput: false, cleanupReady: false, report: false }

  action begin = all {
    s.phase == Idle,
    s' = { ...s, phase: Copying, staged: true },
  }
  action stop(cause: Stop): bool = all {
    s.phase.in(Set(Copying, Returned)) and s.stop == Running,
    s' = { ...s, stop: cause },
  }
  action exhaust = all {
    s.stop != Running and not(s.graceExpired),
    s' = { ...s, graceExpired: true },
  }
  action completeCopy = all {
    s.phase == Copying,
    s' = { ...s, phase: Returned },
  }
  action joinCopy = all {
    s.phase == Returned,
    s' = { ...s, phase: Joined, staged: s.stop == Running },
  }
  action publishTrial = all {
    s.phase == Joined and s.stop == Running and s.staged,
    s' = { ...s, phase: Finished, staged: false, trialOutput: true },
  }
  action finish(ignoreCopy: bool): bool = all {
    s.stop != Running and (s.phase == Joined or ignoreCopy),
    s' = { ...s, phase: Finished, cleanupReady: not(s.graceExpired), report: true },
  }

  action held(cause: Stop, exceedsGrace: bool, ignoreCopy: bool): bool =
    if (s.phase == Idle) begin
    else if (s.stop == Running) stop(cause)
    else if (exceedsGrace and not(s.graceExpired)) exhaust
    else if (s.phase == Copying) {
      if (ignoreCopy) finish(true) else completeCopy
    }
    else if (s.phase == Returned) joinCopy
    else if (s.phase == Joined and not(exceedsGrace)) finish(false)
    else s' = s

  action deadlineRetainedStep = held(Deadline, true, false)
  action interruptWithinGraceStep = held(Interrupted, false, false)
  action interruptRetainedStep = held(Interrupted, true, false)
  action reportWithPendingCopyStep = held(Deadline, true, true)

  action step = any {
    begin, stop(Deadline), stop(Interrupted), exhaust, completeCopy, joinCopy,
    publishTrial, finish(false),
  }

  val Safety = all {
    s.stop != Running implies not(s.trialOutput),
    s.trialOutput implies (s.phase == Finished and not(s.staged)),
    (s.cleanupReady or s.report) implies (s.phase == Finished and not(s.staged)),
    s.cleanupReady implies s.report,
  }
}
