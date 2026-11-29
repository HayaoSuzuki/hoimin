module WindowsJobAccounting {
  type Consumer = RunRegistry | RootCleanup
  type Outcome = New | Pending | Empty | Live | InvalidLength | QueryFailed
  type Input = { queryOk: bool, written: int, active: int, consumer: Consumer }
  type State = { observation: Input, outcome: Outcome, countRead: bool,
    releaseRoots: bool, quiescent: bool }
  var s: State

  // The accounting buffer is 48 bytes and ActiveProcesses ends at byte 44.
  pure val fieldEnd = 44
  pure val bufferSize = 48
  pure val empty = { queryOk: true, written: bufferSize, active: 0, consumer: RunRegistry }
  action init = s' = { observation: empty, outcome: New, countRead: false,
    releaseRoots: false, quiescent: false }

  action prepare(observation: Input): bool = all {
    s.outcome == New,
    s' = { ...s, observation: observation, outcome: Pending },
  }

  pure def coversCount(observation: Input): bool =
    fieldEnd <= observation.written and observation.written <= bufferSize

  action classify(legacy: bool): bool = all {
    s.outcome == Pending,
    val observation = s.observation
    val readCount = observation.queryOk and (legacy or coversCount(observation))
    val foundEmpty = readCount and observation.active == 0
    s' = { ...s, countRead: readCount,
      outcome: if (not(observation.queryOk)) QueryFailed else if (not(readCount)) InvalidLength
        else if (foundEmpty) Empty else Live,
      releaseRoots: foundEmpty and observation.consumer == RunRegistry,
      quiescent: foundEmpty and observation.consumer == RootCleanup },
  }

  action scenario(observation: Input, legacy: bool): bool =
    if (s.outcome == New) prepare(observation)
    else if (s.outcome == Pending) classify(legacy)
    else s' = s

  action registryEmptyStep = scenario(empty, false)
  action cleanupEmptyStep = scenario({ ...empty, consumer: RootCleanup }, false)
  action liveStep = scenario({ ...empty, active: 3, consumer: RootCleanup }, false)
  action boundaryStep = scenario({ ...empty, written: fieldEnd }, false)
  action shortStep = scenario({ ...empty, written: fieldEnd - 1 }, false)
  action unwrittenStep = scenario({ ...empty, written: 0, consumer: RootCleanup }, false)
  action excessStep = scenario({ ...empty, written: bufferSize + 1 }, false)
  action failureStep = scenario({ ...empty, queryOk: false }, false)
  action legacyStep = scenario({ ...empty, written: 0 }, true)

  action step = any {
    {
      nondet queryOk = Bool.oneOf()
      nondet written = Set(0, fieldEnd - 1, fieldEnd, bufferSize, bufferSize + 1).oneOf()
      nondet active = Set(0, 1, 3).oneOf()
      nondet consumer = Set(RunRegistry, RootCleanup).oneOf()
      prepare({ queryOk: queryOk, written: written, active: active, consumer: consumer })
    },
    classify(false),
  }

  val Safety = all {
    s.countRead implies s.observation.queryOk and coversCount(s.observation),
    (s.releaseRoots or s.quiescent) implies s.countRead and s.observation.active == 0,
    s.releaseRoots == (s.outcome == Empty and s.observation.consumer == RunRegistry),
    s.quiescent == (s.outcome == Empty and s.observation.consumer == RootCleanup),
  }
}
