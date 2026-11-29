module WindowsRunClose {
  type Phase = Open | PendingTermination | TerminationRequested
  type Command = Prepare | Attach | FailClose | SucceedClose
  type Outcome = Initial | Prepared | Attached | Rejected | NotPrepared | Failed | Requested
  type State = { phase: Phase, prepared: bool, launches: int, launchCutoff: int,
    requests: int, successes: int, last: Outcome, history: List[Command] }
  var s: State

  action init = s' = {
    phase: Open, prepared: false, launches: 0, launchCutoff: 0,
    requests: 0, successes: 0, last: Initial, history: [],
  }

  pure def close(before: State, succeeds: bool, legacy: bool): State =
    if (before.phase == TerminationRequested) { ...before, last: Requested }
    else {
      ...before,
      phase: if (succeeds) TerminationRequested
        else if (legacy) Open else PendingTermination,
      launchCutoff: if (before.phase == Open) before.launches else before.launchCutoff,
      requests: before.requests + 1,
      successes: before.successes + (if (succeeds) 1 else 0),
      last: if (succeeds) Requested else Failed,
    }

  pure def execute(before: State, command: Command, legacy: bool): State =
    match command {
      | Prepare => if (before.phase == Open) { ...before, prepared: true, last: Prepared }
          else { ...before, last: Rejected }
      | Attach => if (before.phase != Open) { ...before, last: Rejected }
          else if (not(before.prepared)) { ...before, last: NotPrepared }
          else { ...before, prepared: false, last: Attached, launches: before.launches + 1 }
      | FailClose => close(before, false, legacy)
      | SucceedClose => close(before, true, legacy)
    }

  action apply(command: Command, legacy: bool): bool = {
    s' = execute({ ...s, history: s.history.append(command) }, command, legacy)
  }

  action scenario(commands: List[Command], legacy: bool): bool =
    if (s.history.length() == commands.length()) s' = s
    else apply(commands.nth(s.history.length()), legacy)

  action failAndRetryStep = scenario([Prepare, FailClose, Attach, Prepare, SucceedClose], false)
  action idempotentStep = scenario([Prepare, Attach, SucceedClose, FailClose, SucceedClose], false)
  action preparedBeforeCloseStep = scenario([Prepare, SucceedClose, Attach], false)
  action repeatedFailureStep = scenario([FailClose, FailClose, Prepare, Attach, SucceedClose], false)
  action legacyStep = scenario([Prepare, FailClose, Attach], true)

  action step = {
    nondet command = Set(Prepare, Attach, FailClose, SucceedClose).oneOf()
    apply(command, false)
  }

  val Safety = all {
    s.requests > 0 implies s.phase != Open,
    s.phase != Open implies s.launches == s.launchCutoff,
    (s.phase == TerminationRequested) == (s.successes == 1),
    s.successes <= 1 and s.successes <= s.requests,
    s.last == Failed implies s.phase == PendingTermination,
  }
}
