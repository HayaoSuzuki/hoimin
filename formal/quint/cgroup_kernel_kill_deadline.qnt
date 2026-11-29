module CgroupKernelKillDeadline {
  type Phase = New | Opening | Writing | Done
  type Reply = Opened | OpenFailed | Written | Interrupted | WriteFailed | NoProgress
  type Outcome = Pending | Applied | Fallback | TimedOut
  type State = { phase: Phase, script: List[Reply], budget: int, attempts: int, outcome: Outcome }
  var s: State

  pure val direct = [Opened, Written]
  pure val interrupted = [Opened, Interrupted, Written]
  pure val unavailable = [OpenFailed]
  pure val denied = [Opened, WriteFailed]
  pure val noProgress = [Opened, NoProgress]

  action init = s' = { phase: New, script: [], budget: 0, attempts: 0, outcome: Pending }

  action prepare(script: List[Reply], budget: int): bool = all {
    s.phase == New,
    s' = { ...s, phase: Opening, script: script, budget: budget },
  }

  pure def consume(current: State, reply: Reply): State = match reply {
    | Opened => { ...current, phase: Writing }
    | OpenFailed => { ...current, phase: Done, outcome: Fallback }
    | Written => { ...current, phase: Done, outcome: Applied }
    | Interrupted => current
    | WriteFailed => { ...current, phase: Done, outcome: Fallback }
    | NoProgress => { ...current, phase: Done, outcome: Fallback }
  }

  action advance(legacy: bool): bool = all {
    s.phase.in(Set(Opening, Writing)),
    s.attempts < s.script.length(),
    s' = if (s.attempts >= s.budget and (not(legacy) or s.phase == Opening))
      { ...s, phase: Done, outcome: TimedOut }
      else consume({ ...s, attempts: s.attempts + 1 }, s.script.nth(s.attempts)),
  }

  action scenario(script: List[Reply], budget: int, legacy: bool): bool =
    if (s.phase == New) prepare(script, budget)
    else if (s.phase == Done) s' = s
    else advance(legacy)

  action beforeOpenStep = scenario(direct, 0, false)
  action afterOpenStep = scenario(direct, 1, false)
  action afterInterruptStep = scenario(interrupted, 2, false)
  action retriedStep = scenario(interrupted, 3, false)
  action openFailedStep = scenario(unavailable, 1, false)
  action writeFailedStep = scenario(denied, 2, false)
  action zeroWriteStep = scenario(noProgress, 2, false)
  action legacyStep = scenario(direct, 1, true)

  action step = any {
    all {
      nondet script = Set(direct, interrupted, unavailable, denied, noProgress).oneOf()
      nondet budget = Set(0, 1, 2, 3).oneOf()
      prepare(script, budget),
    },
    advance(false),
  }

  val Safety = all {
    s.attempts <= s.budget,
    s.outcome == Applied implies
      s.attempts >= 2 and s.script.nth(s.attempts - 1) == Written,
    s.outcome == Fallback implies
      s.script.nth(s.attempts - 1).in(Set(OpenFailed, WriteFailed, NoProgress)),
  }
}
