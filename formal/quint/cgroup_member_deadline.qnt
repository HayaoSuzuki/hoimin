module CgroupMemberDeadline {
  type Phase = New | Opening | Rechecking | Signaling | Done
  type Outcome = Pending | Settled | TimedOut
  type Call = Open | Read | Signal | Release
  type State = { phase: Phase, budget: int, present: bool, calls: List[Call], outcome: Outcome }
  var s: State

  action init = s' = { phase: New, budget: 0, present: false, calls: [], outcome: Pending }

  action prepare(budget: int, present: bool): bool = all {
    s.phase == New,
    s' = { ...s, phase: Opening, budget: budget, present: present },
  }

  pure def settle(current: State, outcome: Outcome): State = {
    ...current, phase: Done, outcome: outcome, calls: current.calls.append(Release),
  }

  action advance(legacy: bool): bool = all {
    s.phase.in(Set(Opening, Rechecking, Signaling)),
    s' = if (s.phase == Opening) { ...s, phase: Rechecking, calls: s.calls.append(Open) }
      else if (s.phase == Rechecking) {
        if (s.budget == 0 and not(legacy)) settle(s, TimedOut)
        else {
          val checked = { ...s, phase: Signaling, calls: s.calls.append(Read) }
          if (s.present) checked else settle(checked, Settled)
        }
      } else if (s.budget < 2 and not(legacy)) settle(s, TimedOut)
      else settle({ ...s, calls: s.calls.append(Signal) }, Settled),
  }

  action scenario(budget: int, present: bool, legacy: bool): bool =
    if (s.phase == New) prepare(budget, present)
    else if (s.phase == Done) s' = s
    else advance(legacy)

  action afterOpenStep = scenario(0, true, false)
  action afterReadStep = scenario(1, true, false)
  action completeStep = scenario(2, true, false)
  action absentStep = scenario(1, false, false)
  action legacyStep = scenario(1, true, true)

  action step = any {
    all {
      nondet budget = Set(0, 1, 2).oneOf()
      nondet present = Set(true, false).oneOf()
      prepare(budget, present),
    },
    advance(false),
  }

  val Safety = all {
    s.calls.indices().exists(i => s.calls.nth(i) == Read) implies s.budget >= 1,
    s.calls.indices().exists(i => s.calls.nth(i) == Signal) implies s.budget == 2 and s.present,
    s.phase == Done implies s.calls.nth(s.calls.length() - 1) == Release,
    s.phase == Done and s.budget < 2 and s.present implies s.outcome == TimedOut,
  }
}
