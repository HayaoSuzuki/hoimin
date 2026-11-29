module CgroupTerminalCountersSpec {
  const DEFAULT_INVALID_COUNTS: bool
  type Shape = SingleZero | SinglePositive | Missing | Duplicate
  type Outcome = Pending | Recorded | Rejected
  type Evidence = { memory: Shape, processes: Shape }
  type State = { outcome: Outcome, evidence: Evidence, recordedMemory: int, recordedProcesses: int }
  var s: State

  pure val zero = { memory: SingleZero, processes: SingleZero }
  pure def valid(shape: Shape): bool = shape == SingleZero or shape == SinglePositive
  pure def value(shape: Shape): int = if (shape == SinglePositive) 1 else 0

  action init = s' = { outcome: Pending, evidence: zero, recordedMemory: 4, recordedProcesses: 5 }
  action read(evidence: Evidence): bool = all {
    s.outcome == Pending,
    val accepted = DEFAULT_INVALID_COUNTS or (valid(evidence.memory) and valid(evidence.processes))
    s' = { ...s, evidence: evidence, outcome: if (accepted) Recorded else Rejected,
      recordedMemory: if (accepted) value(evidence.memory) else s.recordedMemory,
      recordedProcesses: if (accepted) value(evidence.processes) else s.recordedProcesses },
  }

  action zeroStep = read(zero)
  action positiveStep = read({ memory: SinglePositive, processes: SinglePositive })
  action memoryMissingStep = read({ ...zero, memory: Missing })
  action processesMissingStep = read({ ...zero, processes: Missing })
  action memoryDuplicateStep = read({ ...zero, memory: Duplicate })
  action processesDuplicateStep = read({ ...zero, processes: Duplicate })
  action step = all {
    nondet memory = Set(SingleZero, SinglePositive, Missing, Duplicate).oneOf()
    nondet processes = Set(SingleZero, SinglePositive, Missing, Duplicate).oneOf()
    read({ memory: memory, processes: processes }),
  }
  val Safety = all {
    s.outcome == Recorded implies (valid(s.evidence.memory) and valid(s.evidence.processes)),
    s.outcome == Rejected implies (s.recordedMemory == 4 and s.recordedProcesses == 5),
  }
}

module CgroupTerminalCounters { import CgroupTerminalCountersSpec(DEFAULT_INVALID_COUNTS=false).* }
module CgroupTerminalCountersDefaultInvalid { import CgroupTerminalCountersSpec(DEFAULT_INVALID_COUNTS=true).* }
