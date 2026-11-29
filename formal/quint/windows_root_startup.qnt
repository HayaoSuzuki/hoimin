module WindowsRootStartup {
  type Stage = New | AssigningRun | AssigningNested | Registering | Resuming | Done
  type Outcome = Pending | Attached | RunFailed | NestedFailed | RegisterFailed |
    ResumeFailed | AlreadyRunnable | StillSuspended
  type Input = { outer: bool, nested: bool, exitHandle: bool, count: int }
  type State = { stage: Stage, input: Input, retained: bool, resumeCalled: bool, outcome: Outcome }
  var s: State

  pure val normal = { outer: true, nested: true, exitHandle: true, count: 1 }
  pure val countFailure = 4294967295
  action init = s' = { stage: New, input: normal, retained: false, resumeCalled: false, outcome: Pending }

  action prepare(input: Input): bool = all {
    s.stage == New,
    s' = { ...s, stage: AssigningRun, input: input },
  }

  action assignRun = all {
    s.stage == AssigningRun,
    s' = if (s.input.outer) { ...s, stage: AssigningNested }
      else { ...s, stage: Done, outcome: RunFailed },
  }

  action assignNested(legacyOrder: bool): bool = all {
    s.stage == AssigningNested,
    s' = { ...s, stage: if (legacyOrder and s.input.nested) Resuming else Registering },
  }

  action register = all {
    s.stage == Registering,
    s' = if (not(s.input.nested)) { ...s, retained: true, stage: Done, outcome: NestedFailed }
      else if (not(s.input.exitHandle)) { ...s, retained: true, stage: Done, outcome: RegisterFailed }
      else if (s.resumeCalled) { ...s, retained: true, stage: Done }
      else { ...s, retained: true, stage: Resuming },
  }

  pure def resumeOutcome(count: int, legacyCount: bool): Outcome =
    if (count == countFailure) ResumeFailed
    else if (legacyCount or count == 1) Attached
    else if (count == 0) AlreadyRunnable else StillSuspended

  action resume(legacyOrder: bool, legacyCount: bool): bool = all {
    s.stage == Resuming,
    s' = { ...s, resumeCalled: true, stage: if (legacyOrder) Registering else Done,
      outcome: resumeOutcome(s.input.count, legacyCount) },
  }

  action scenario(input: Input, legacyOrder: bool, legacyCount: bool): bool = match s.stage {
    | New => prepare(input)
    | AssigningRun => assignRun
    | AssigningNested => assignNested(legacyOrder)
    | Registering => register
    | Resuming => resume(legacyOrder, legacyCount)
    | Done => s' = s
  }

  action attachedStep = scenario(normal, false, false)
  action runFailedStep = scenario({ ...normal, outer: false }, false, false)
  action nestedFailedStep = scenario({ ...normal, nested: false }, false, false)
  action bothFailedStep = scenario({ ...normal, nested: false, exitHandle: false }, false, false)
  action exitHandleFailedStep = scenario({ ...normal, exitHandle: false }, false, false)
  action apiFailedStep = scenario({ ...normal, count: countFailure }, false, false)
  action alreadyRunnableStep = scenario({ ...normal, count: 0 }, false, false)
  action stillSuspendedStep = scenario({ ...normal, count: 2 }, false, false)
  action legacyStep = scenario({ ...normal, exitHandle: false }, true, false)
  action legacyCountStep = scenario({ ...normal, count: 2 }, false, true)

  action step = any {
    {
      nondet outer = Bool.oneOf()
      nondet nested = Bool.oneOf()
      nondet exitHandle = Bool.oneOf()
      nondet count = Set(0, 1, 2, countFailure).oneOf()
      prepare({ outer: outer, nested: nested, exitHandle: exitHandle, count: count })
    },
    assignRun,
    assignNested(false),
    register,
    resume(false, false),
  }

  val Safety = all {
    s.resumeCalled implies s.input.outer and s.input.nested and s.input.exitHandle and s.retained,
    s.outcome == Attached implies s.resumeCalled and s.input.count == 1,
    s.stage == Done implies s.retained == s.input.outer,
    s.stage == Done and s.input.outer and not(s.input.nested) implies s.outcome == NestedFailed,
  }
}
