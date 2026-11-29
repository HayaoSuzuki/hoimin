module ReduceFinalIntegrity {
  type Phase = Initial | Checking | Resolved | Published
  type Integrity = Pending | Verified | Changed | Unconfirmed
  type Session = { phase: Phase, proposal: bool, integrity: Integrity, prior: int,
    stop: int, cutoff: int, acceptedAt: int, diff: bool }
  var s: Session

  action init = s' = { phase: Initial, proposal: false, integrity: Pending, prior: 0,
    stop: 0, cutoff: 12, acceptedAt: 0, diff: false }
  action begin(prior: int, proposal: bool): bool = all {
    s.phase == Initial,
    s' = { ...s, phase: Checking, prior: prior, stop: prior, proposal: proposal,
      cutoff: if (prior == 0) 12 else 10 },
  }
  action observe(at: int, changed: bool): bool = all {
    s.phase == Checking,
    s' = if (at >= s.cutoff)
      { ...s, phase: Resolved, integrity: Unconfirmed, stop: if (s.prior == 0) 4 else s.prior }
    else
      { ...s, phase: Resolved, integrity: if (changed) Changed else Verified,
        acceptedAt: at, stop: if (changed) 3 else s.prior },
  }
  action interrupt = all {
    s.phase == Checking,
    s' = { ...s, phase: Resolved, integrity: Unconfirmed,
      cutoff: 10, stop: if (s.prior == 0) 130 else s.prior },
  }
  action publish(skipCheck: bool): bool = all {
    s.phase == Resolved,
    s' = { ...s, phase: Published, diff: s.proposal and (skipCheck or s.integrity == Verified) },
  }
  action scenario(prior: int, at: int, changed: bool, cancelled: bool, skipCheck: bool): bool =
    match s.phase {
      | Initial => begin(prior, true)
      | Checking => if (cancelled) interrupt else observe(at, changed)
      | Resolved => publish(skipCheck)
      | Published => s' = s
    }

  action verifiedAfterStopStep = scenario(4, 9, false, false, false)
  action changedAfterStopStep = scenario(4, 9, true, false, false)
  action expiryStep = scenario(4, 10, false, false, false)
  action interruptStep = scenario(0, 9, false, true, false)
  action preservePriorStep = scenario(4, 9, false, true, false)
  action unverifiedDiffStep = scenario(4, 10, false, false, true)

  action step = any {
    all {
      nondet prior = Set(0, 4, 130).oneOf()
      nondet proposal = Bool.oneOf()
      begin(prior, proposal)
    },
    all {
      nondet at = Set(8, 9, 10, 11, 12).oneOf()
      nondet changed = Bool.oneOf()
      observe(at, changed)
    },
    interrupt, publish(false),
  }

  val Safety = all {
    s.diff implies (s.proposal and s.integrity == Verified),
    s.integrity.in(Set(Verified, Changed)) implies s.acceptedAt < s.cutoff,
    (s.integrity == Unconfirmed and s.prior != 0) implies s.stop == s.prior,
    (s.integrity == Changed) implies s.stop == 3,
  }
}
