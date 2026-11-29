module WindowsThreadOwner {
  type Phase = New | Opening | CheckingOwner | Resuming | Done
  type Owner = Owned | OtherProcess | Unreadable
  type Outcome = Pending | OpenFailed | ForeignThread | OwnerFailed | Resumed | ResumeFailed
  type Input = { opens: bool, owner: Owner, resumeOk: bool }
  type State = { phase: Phase, input: Input, opened: bool, checked: bool,
    resumeCalled: bool, outcome: Outcome }
  var s: State

  pure val normal = { opens: true, owner: Owned, resumeOk: true }
  action init = s' = { phase: New, input: normal, opened: false, checked: false,
    resumeCalled: false, outcome: Pending }

  action prepare(input: Input): bool = all {
    s.phase == New,
    s' = { ...s, input: input, phase: Opening },
  }

  action open(legacy: bool): bool = all {
    s.phase == Opening,
    s' = if (not(s.input.opens)) { ...s, phase: Done, outcome: OpenFailed }
      else { ...s, opened: true, phase: if (legacy) Resuming else CheckingOwner },
  }

  action verifyOwner = all {
    s.phase == CheckingOwner,
    val observed = { ...s, checked: true }
    s' = match s.input.owner {
      | Owned => { ...observed, phase: Resuming }
      | OtherProcess => { ...observed, phase: Done, outcome: ForeignThread }
      | Unreadable => { ...observed, phase: Done, outcome: OwnerFailed }
    },
  }

  action resume = all {
    s.phase == Resuming,
    s' = { ...s, phase: Done, resumeCalled: true,
      outcome: if (s.input.resumeOk) Resumed else ResumeFailed },
  }

  action scenario(input: Input, legacy: bool): bool = match s.phase {
    | New => prepare(input)
    | Opening => open(legacy)
    | CheckingOwner => verifyOwner
    | Resuming => resume
    | Done => s' = s
  }

  action ownedStep = scenario(normal, false)
  action foreignStep = scenario({ ...normal, owner: OtherProcess }, false)
  action ownerErrorStep = scenario({ ...normal, owner: Unreadable }, false)
  action openErrorStep = scenario({ ...normal, opens: false }, false)
  action resumeErrorStep = scenario({ ...normal, resumeOk: false }, false)
  action legacyStep = scenario({ ...normal, owner: OtherProcess }, true)

  action step = any {
    {
      nondet opens = Bool.oneOf()
      nondet owner = Set(Owned, OtherProcess, Unreadable).oneOf()
      nondet resumeOk = Bool.oneOf()
      prepare({ opens: opens, owner: owner, resumeOk: resumeOk })
    },
    open(false),
    verifyOwner,
    resume,
  }

  val Safety = all {
    s.checked implies s.opened,
    s.resumeCalled implies s.checked and s.input.owner == Owned,
    s.outcome == Resumed implies s.resumeCalled and s.input.resumeOk,
    s.outcome == ForeignThread implies s.checked and s.input.owner == OtherProcess,
    s.outcome == OwnerFailed implies s.checked and s.input.owner == Unreadable,
  }
}
