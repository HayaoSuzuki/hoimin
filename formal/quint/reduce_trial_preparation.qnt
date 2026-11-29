module ReduceTrialPreparation {
  type Stop = Running | Deadline | Interrupted
  type State = { started: bool, active: bool, returned: bool, joined: bool,
    launched: bool, marked: bool, stop: Stop, graceExpired: bool }
  var s: State

  action init = s' = { started: false, active: false, returned: false, joined: false,
    launched: false, marked: false, stop: Running, graceExpired: false }

  action begin = all {
    not(s.started) and s.stop == Running,
    s' = { ...s, started: true, active: true },
  }
  action settle = all {
    s.active,
    s' = { ...s, active: false },
  }
  action stop(cause: Stop, waitForOwner: bool): bool = all {
    s.started and s.stop == Running and not(s.launched),
    not(waitForOwner) or not(s.active),
    s' = { ...s, stop: cause, returned: true },
  }
  action launch = all {
    s.started and not(s.active) and s.stop == Running and not(s.launched),
    s' = { ...s, launched: true, returned: true },
  }
  action exhaust = all {
    s.stop != Running and not(s.graceExpired),
    s' = { ...s, graceExpired: true },
  }
  action join = all {
    not(s.active) and s.started and not(s.joined),
    s' = { ...s, joined: true },
  }
  action mark(ignoreOwner: bool): bool = all {
    s.returned and not(s.marked) and (s.joined or ignoreOwner),
    s' = { ...s, marked: true },
  }

  action held(cause: Stop, beyondGrace: bool, ignoreOwner: bool): bool =
    if (not(s.started)) begin
    else if (s.stop == Running) stop(cause, false)
    else if (beyondGrace and not(s.graceExpired)) exhaust
    else if (s.active and ignoreOwner) mark(true)
    else if (s.active) settle
    else if (not(s.joined)) join
    else if (not(s.marked) and not(beyondGrace)) mark(false)
    else s' = s

  action deadlineRetainedStep = held(Deadline, true, false)
  action interruptWithinGraceStep = held(Interrupted, false, false)
  action interruptRetainedStep = held(Interrupted, true, false)
  action prematureCleanupStep = held(Deadline, true, true)
  action step = any {
    begin, settle, stop(Deadline, false), stop(Interrupted, false), launch, exhaust, join, mark(false),
  }

  val Safety = all {
    s.launched implies (s.started and not(s.active) and s.stop == Running),
    s.stop != Running implies (s.returned and not(s.launched)),
    s.marked implies (s.joined and not(s.active)),
  }
}
