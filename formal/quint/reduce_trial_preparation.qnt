module ReduceTrialPreparationModel {
  const DROPPED_WAIT_KEEPS_ADMITTING: bool

  type Stop = Running | Deadline | Interrupted | Abandoned | PreparationFailed
  type Worker = Idle | Queued | Resetting | BetweenEdits | Editing | Settled | Panicked
    | Joined | JoinedAfterPanic
  type State = { worker: Worker, launched: bool, marked: bool, stop: Stop,
    graceExpired: bool, edits: int, admittedAfterStop: bool, published: bool }
  var s: State

  action init = s' = { worker: Idle, launched: false, marked: false, stop: Running,
    graceExpired: false, edits: 0, admittedAfterStop: false, published: false }

  val mayAdmit = s.stop == Running or (s.stop == Abandoned and DROPPED_WAIT_KEEPS_ADMITTING)
  val joined = s.worker.in(Set(Joined, JoinedAfterPanic))

  action begin = all {
    s.worker == Idle,
    s' = { ...s, worker: Queued },
  }
  action admitReset = all {
    s.worker == Queued and mayAdmit,
    s' = { ...s, worker: Resetting, admittedAfterStop: s.stop != Running },
  }
  action completeReset = all {
    s.worker == Resetting,
    s' = { ...s, worker: BetweenEdits },
  }
  action admitEdit = all {
    s.worker == BetweenEdits and s.edits < 2 and mayAdmit,
    s' = { ...s, worker: Editing, admittedAfterStop: s.stop != Running },
  }
  action completeEdit = all {
    s.worker == Editing,
    s' = { ...s, worker: BetweenEdits, edits: s.edits + 1 },
  }
  action panic = all {
    s.worker.in(Set(Resetting, Editing)),
    s' = { ...s, worker: Panicked },
  }
  action settle = all {
    (s.worker == BetweenEdits and s.edits == 2)
      or (s.stop != Running and s.worker.in(Set(Queued, Resetting, BetweenEdits))),
    s' = { ...s, worker: Settled },
  }
  action stop(cause: Stop): bool = all {
    s.worker != Idle and s.stop == Running and not(s.launched),
    s' = { ...s, stop: cause },
  }
  action launch = all {
    s.worker == Joined and s.stop == Running and not(s.launched),
    s' = { ...s, launched: true },
  }
  action exhaust = all {
    s.stop != Running and not(s.graceExpired),
    s' = { ...s, graceExpired: true },
  }
  action join = all {
    s.worker.in(Set(Settled, Panicked)),
    s' = if (s.worker == Panicked) { ...s, worker: JoinedAfterPanic,
      stop: if (s.stop == Running) PreparationFailed else s.stop }
      else { ...s, worker: Joined },
  }
  action mark(ignoreOwner: bool): bool = all {
    (s.stop != Running or s.launched) and not(s.marked) and (joined or ignoreOwner),
    s' = { ...s, marked: true },
  }
  action publish = all {
    (s.stop != Running or s.launched) and joined and not(s.published),
    s' = { ...s, published: true },
  }

  action held(cause: Stop, beyondGrace: bool, ignoreOwner: bool): bool =
    if (s.worker == Idle) begin
    else if (s.worker == Queued) admitReset
    else if (s.worker == Resetting) completeReset
    else if (s.stop == Running and s.worker == BetweenEdits) admitEdit
    else if (s.stop == Running) stop(cause)
    else if (beyondGrace and not(s.graceExpired)) exhaust
    else if (s.worker == Editing and ignoreOwner) mark(true)
    else if (s.worker == Editing) completeEdit
    else if (s.worker == BetweenEdits) settle
    else if (s.worker == Settled) join
    else if (not(s.marked) and not(beyondGrace)) mark(false)
    else s' = s

  action deadlineRetainedStep = held(Deadline, true, false)
  action interruptWithinGraceStep = held(Interrupted, false, false)
  action interruptRetainedStep = held(Interrupted, true, false)
  action droppedEditStep = held(Abandoned, false, false)
  action prematureCleanupStep = held(Deadline, true, true)

  action droppedQueuedStep = match s.worker {
    | Idle => begin
    | Queued => if (s.stop == Running) stop(Abandoned) else settle
    | Settled => join
    | Joined => if (s.marked) s' = s else mark(false)
    | _ => s' = s
  }

  action panicScenario(abandoned: bool): bool = match s.worker {
    | Idle => begin
    | Queued => admitReset
    | Resetting => completeReset
    | BetweenEdits => admitEdit
    | Editing => if (abandoned and s.stop == Running) stop(Abandoned) else panic
    | Panicked => join
    | JoinedAfterPanic => if (not(s.marked)) mark(false)
      else if (not(s.published)) publish else s' = s
    | _ => s' = s
  }
  action attachedPanicStep = panicScenario(false)
  action abandonedPanicStep = panicScenario(true)

  action step = any {
    begin, admitReset, completeReset, admitEdit, completeEdit, settle,
    stop(Deadline), stop(Interrupted), stop(Abandoned), launch, exhaust, panic, join, mark(false),
    publish,
  }

  val Safety = all {
    not(s.admittedAfterStop),
    s.launched implies (s.worker == Joined and s.stop == Running and s.edits == 2),
    (s.marked or s.published) implies (s.worker == Joined or s.worker == JoinedAfterPanic),
    s.worker == JoinedAfterPanic implies (s.stop != Running and not(s.launched)),
  }
}

module ReduceTrialPreparation {
  import ReduceTrialPreparationModel(DROPPED_WAIT_KEEPS_ADMITTING = false).*
}

module ReduceTrialPreparationLateAdmission {
  import ReduceTrialPreparationModel(DROPPED_WAIT_KEEPS_ADMITTING = true).*
}
