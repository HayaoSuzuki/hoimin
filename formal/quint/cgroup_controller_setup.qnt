module CgroupControllerSetup {
  type Controllers = { memory: bool, pids: bool }
  type Phase = New | Configure | Verify | Finished
  type Outcome = Pending | Unavailable | WriteFailed | VerifyFailed | Missing | Enabled
  type State = { phase: Phase, available: Controllers, initial: Controllers,
    enabled: Controllers, outcome: Outcome, corrected: bool, reads: List[Controllers],
    writes: List[Controllers], accepted: int, reported: int }
  var s: State

  pure val neither = { memory: false, pids: false }
  pure val both = { memory: true, pids: true }
  pure val memory = { memory: true, pids: false }
  pure val pids = { memory: false, pids: true }

  action init = s' = { phase: New, available: neither, initial: neither, enabled: neither,
    outcome: Pending, corrected: false, reads: [], writes: [], accepted: 0, reported: 0 }

  action start(available: Controllers, initial: Controllers): bool = all {
    s.phase == New,
    s' = { ...s, available: available, initial: initial, enabled: initial,
      phase: if (available == both) Configure else Finished,
      outcome: if (available == both) Pending else Unavailable },
  }

  action configure(accept: bool): bool = all {
    s.phase == Configure,
    val missing = { memory: not(s.enabled.memory), pids: not(s.enabled.pids) }
    val writes = missing != neither
    val ok = not(writes) or accept
    s' = { ...s, phase: if (ok) Verify else Finished, outcome: if (ok) Pending else WriteFailed,
      writes: if (writes) s.writes.append(missing) else s.writes,
      accepted: s.accepted + (if (writes and accept) 1 else 0) },
  }

  action verify(readOk: bool, observed: Controllers, legacy: bool): bool = all {
    s.phase == Verify,
    val complete = readOk and observed == both
    val repair = readOk and not(complete) and not(s.corrected) and not(legacy)
    s' = { ...s, enabled: observed, reads: if (readOk) s.reads.append(observed) else s.reads,
      phase: if (repair) Configure else Finished, corrected: s.corrected or repair,
      outcome: if (repair) Pending else if (complete) Enabled else if (readOk) Missing else VerifyFailed,
      reported: if (complete or legacy) s.accepted else 0 },
  }

  action scenario(available: Controllers, initial: Controllers, first: Controllers,
      accept: bool, readOk: bool, second: Controllers, legacy: bool): bool = match s.phase {
    | New => start(available, initial)
    | Configure => configure(accept)
    | Verify => verify(readOk, if (s.corrected) second else first, legacy)
    | Finished => s' = s
  }

  action alreadyEnabledStep = scenario(both, both, both, true, true, both, false)
  action lostBeforeVerifyStep = scenario(both, both, pids, true, true, both, false)
  action repairStep = scenario(both, memory, pids, true, true, both, false)
  action persistentStep = scenario(both, memory, pids, true, true, pids, false)
  action unavailableStep = scenario(memory, neither, neither, true, true, neither, false)
  action writeFailedStep = scenario(both, neither, both, false, true, both, false)
  action verifyFailedStep = scenario(both, neither, both, true, false, both, false)
  action legacyStep = scenario(both, memory, pids, true, true, both, true)

  action step = any {
    all {
      nondet available = Set(neither, memory, pids, both).oneOf()
      nondet initial = Set(neither, memory, pids, both).oneOf()
      start(available, initial),
    },
    all { nondet accept = Bool.oneOf(); configure(accept) },
    all {
      nondet readOk = Bool.oneOf()
      nondet observed = Set(neither, memory, pids, both).oneOf()
      verify(readOk, observed, false),
    },
  }

  val Safety = all {
    s.writes.length() <= 2,
    s.reads.length() <= 2,
    s.available != both implies s.writes.length() == 0,
    s.outcome == Enabled implies (s.enabled == both and s.reported == s.accepted),
    s.outcome != Enabled implies s.reported == 0,
    s.outcome == Missing implies s.corrected,
  }
}
