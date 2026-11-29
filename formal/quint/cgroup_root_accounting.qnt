module CgroupRootAccountingSpec {
  const READ_SIBLING: bool
  type Sample = Stable | Memory | Processes | Both | Unreadable
  type Verdict = Pending | Exit | OutOfMemory | ProcessLimit | AccountingError
  type Stage = Fresh | Ready | Classified | Terminated
  type Input = { active: bool, cachedMemory: bool, cachedProcesses: bool, sample: Sample, siblingFault: bool }
  type State = { stage: Stage, input: Input, verdict: Verdict, terminationError: bool }
  var s: State

  pure val normal = { active: true, cachedMemory: false, cachedProcesses: false, sample: Stable, siblingFault: false }
  pure def ownFailure(input: Input): bool = input.active and input.sample == Unreadable
  pure def verdict(input: Input): Verdict = if (ownFailure(input)) AccountingError else
    (if (input.cachedMemory or (input.active and (input.sample == Memory or input.sample == Both))) OutOfMemory else
      (if (input.cachedProcesses or (input.active and input.sample == Processes)) ProcessLimit else Exit))
  action init = s' = { stage: Fresh, input: normal, verdict: Pending, terminationError: false }
  action prepare(input: Input): bool = all {
    s.stage == Fresh,
    s' = { ...s, stage: Ready, input: input },
  }
  action classify = all {
    s.stage == Ready,
    s' = { ...s, stage: Classified,
      verdict: if (READ_SIBLING and s.input.siblingFault) AccountingError else verdict(s.input) },
  }
  action terminate = all {
    s.stage == Classified,
    s' = { ...s, stage: Terminated, terminationError: ownFailure(s.input) or (READ_SIBLING and s.input.siblingFault) },
  }
  action scenario(input: Input): bool = any { prepare(input), classify, terminate }
  action siblingMemoryStep = scenario({ ...normal, sample: Memory, siblingFault: true })
  action siblingProcessesStep = scenario({ ...normal, sample: Processes, siblingFault: true })
  action ownFaultStep = scenario({ ...normal, sample: Unreadable })
  action inactiveCachedStep = scenario({ ...normal, active: false, cachedProcesses: true, sample: Unreadable, siblingFault: true })
  action bothStep = scenario({ ...normal, sample: Both })

  action step = any {
    all {
      nondet active = Bool.oneOf()
      nondet cachedMemory = Bool.oneOf()
      nondet cachedProcesses = Bool.oneOf()
      nondet sample = Set(Stable, Memory, Processes, Both, Unreadable).oneOf()
      nondet siblingFault = Bool.oneOf()
      prepare({ active: active, cachedMemory: cachedMemory, cachedProcesses: cachedProcesses,
        sample: sample, siblingFault: siblingFault }),
    },
    classify,
    terminate,
  }

  val Safety = all {
    (s.stage == Classified or s.stage == Terminated) implies s.verdict == verdict(s.input),
    s.stage == Terminated implies s.terminationError == ownFailure(s.input),
  }
}

module CgroupRootAccounting { import CgroupRootAccountingSpec(READ_SIBLING=false).* }
module CgroupRootAccountingReadsSibling { import CgroupRootAccountingSpec(READ_SIBLING=true).* }
