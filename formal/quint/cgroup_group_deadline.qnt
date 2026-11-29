module CgroupGroupDeadline {
  type Phase = New | CheckingMembership | CheckingAuthority | Sending | Sweeping | Done
  type Call = ReadMembership | CheckAuthority | SendSignal | ScanMembers
  type Outcome = Pending | Settled | TimedOut
  type State = { phase: Phase, budget: int, member: bool, authorized: bool,
    calls: List[Call], outcome: Outcome }
  var s: State

  action init = s' = { phase: New, budget: 0, member: false, authorized: false,
    calls: [], outcome: Pending }

  action prepare(budget: int, member: bool, authorized: bool): bool = all {
    s.phase == New,
    s' = { ...s, phase: CheckingMembership, budget: budget, member: member, authorized: authorized },
  }

  pure def start(current: State, call: Call, following: Phase, guarded: bool): State =
    if (guarded and current.calls.length() >= current.budget)
      { ...current, phase: Done, outcome: TimedOut }
    else { ...current, phase: following, calls: current.calls.append(call),
      outcome: if (following == Done) Settled else Pending }

  action advance(legacy: bool): bool = all {
    s.phase.in(Set(CheckingMembership, CheckingAuthority, Sending, Sweeping)),
    s' = match s.phase {
      | CheckingMembership => start(s, ReadMembership, if (s.member) CheckingAuthority else Sweeping, true)
      | CheckingAuthority => start(s, CheckAuthority, if (s.authorized) Sending else Sweeping, not(legacy))
      | Sending => start(s, SendSignal, Sweeping, not(legacy))
      | Sweeping => start(s, ScanMembers, Done, true)
      | _ => s
    },
  }

  action scenario(budget: int, member: bool, authorized: bool, legacy: bool): bool =
    if (s.phase == New) prepare(budget, member, authorized)
    else if (s.phase == Done) s' = s
    else advance(legacy)

  action beforeMembershipStep = scenario(0, true, true, false)
  action afterMembershipStep = scenario(1, true, true, false)
  action afterAuthorityStep = scenario(2, true, true, false)
  action completeStep = scenario(4, true, true, false)
  action revokedStep = scenario(4, true, false, false)
  action legacyStep = scenario(2, true, true, true)

  action step = any {
    all {
      nondet budget = Set(0, 1, 2, 4).oneOf()
      nondet member = Set(true, false).oneOf()
      nondet authorized = Set(true, false).oneOf()
      prepare(budget, member, authorized),
    },
    advance(false),
  }

  val Safety = all {
    s.calls.length() <= s.budget,
    s.calls.indices().exists(i => s.calls.nth(i) == SendSignal) implies s.member and s.authorized,
    s.outcome == TimedOut implies s.phase == Done,
    s.outcome == Settled implies s.calls.nth(s.calls.length() - 1) == ScanMembers,
  }
}
