module CgroupControlFileDeadline {
  type Phase = New | Opening | Reading | CheckingPath | Done
  type Reply = Opened | Missing | Data | Interrupted | Eof | Failed | Exists | Gone
  type Outcome = Pending | Contents | Absent | MissingFile | Unreadable | TimedOut
  type State = { phase: Phase, script: List[Reply], limit: int, attempts: int, outcome: Outcome }
  var s: State

  pure val available = [Opened, Data, Eof]
  pure val interrupted = [Opened, Interrupted, Data, Eof]
  pure val missing = [Missing, Exists]
  pure val removed = [Opened, Missing, Gone]
  pure val statFailed = [Missing, Failed]

  action init = s' = { phase: New, script: [], limit: 0, attempts: 0, outcome: Pending }

  action prepare(script: List[Reply], limit: int): bool = all {
    s.phase == New,
    s' = { ...s, phase: Opening, script: script, limit: limit },
  }

  pure def consume(current: State, reply: Reply): State = match reply {
    | Opened => { ...current, phase: Reading }
    | Missing => { ...current, phase: CheckingPath }
    | Data => current
    | Interrupted => current
    | Eof => { ...current, phase: Done, outcome: Contents }
    | Failed => { ...current, phase: Done, outcome: Unreadable }
    | Exists => { ...current, phase: Done, outcome: MissingFile }
    | Gone => { ...current, phase: Done, outcome: Absent }
  }

  action advance(legacy: bool): bool = all {
    s.phase.in(Set(Opening, Reading, CheckingPath)),
    s.attempts < s.script.length(),
    s' = if (s.attempts >= s.limit and (not(legacy) or s.phase == Opening))
      { ...s, phase: Done, outcome: TimedOut }
      else consume({ ...s, attempts: s.attempts + 1 }, s.script.nth(s.attempts)),
  }

  action scenario(script: List[Reply], limit: int, legacy: bool): bool =
    if (s.phase == New) prepare(script, limit)
    else if (s.phase == Done) s' = s
    else advance(legacy)

  action afterOpenStep = scenario(available, 1, false)
  action beforeEofStep = scenario(available, 2, false)
  action afterInterruptStep = scenario(interrupted, 2, false)
  action afterMissingStep = scenario(missing, 1, false)
  action existingStep = scenario(missing, 2, false)
  action removedStep = scenario(removed, 3, false)
  action probeFailedStep = scenario(statFailed, 2, false)
  action completeStep = scenario(available, 3, false)
  action legacyStep = scenario(missing, 1, true)

  action step = any {
    all {
      nondet script = Set(available, interrupted, missing, removed, statFailed).oneOf()
      nondet limit = Set(0, 1, 2, 3, 4).oneOf()
      prepare(script, limit),
    },
    advance(false),
  }

  val Safety = all {
    s.attempts <= s.limit,
    s.outcome == Absent implies s.script.nth(s.attempts - 1) == Gone,
    s.outcome == Contents implies s.script.nth(s.attempts - 1) == Eof,
  }
}
