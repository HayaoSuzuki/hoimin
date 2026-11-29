module ReduceFinalArtifactStaging {
  type Phase = Idle | Writing | Returned | Done
  type Session = { phase: Phase, prior: int, observedStop: int, exit: int,
    staged: bool, accepted: bool, published: bool }
  var s: Session

  action init = s' = { phase: Idle, prior: 0, observedStop: 0, exit: 0,
    staged: false, accepted: false, published: false }
  action begin(prior: int): bool = all {
    s.phase == Idle,
    s' = { ...s, phase: Writing, prior: prior, exit: prior, staged: true },
  }
  action completeStage = all {
    s.phase == Writing,
    s' = { ...s, phase: Returned },
  }
  action stop(code: int): bool = all {
    s.phase.in(Set(Writing, Returned)),
    s.observedStop == 0,
    s' = { ...s, observedStop: code, exit: if (s.prior == 0) code else s.prior },
  }
  action dispose(allowLate: bool): bool = all {
    s.phase == Returned,
    s' = { ...s, phase: Done, staged: false, accepted: s.observedStop == 0,
      published: s.observedStop == 0 or allowLate },
  }
  action held(prior: int, reason: int, allowLate: bool): bool =
    match s.phase {
      | Idle => begin(prior)
      | Writing => if (reason != 0 and s.observedStop == 0) stop(reason) else completeStage
      | Returned => dispose(allowLate)
      | Done => s' = s
    }

  action deadlineStep = held(0, 4, false)
  action interruptStep = held(0, 130, false)
  action keepsPriorStep = held(130, 4, false)
  action completedStep = held(0, 0, false)
  action latePublicationStep = held(0, 4, true)

  action step = any {
    all {
      nondet prior = Set(0, 2, 3, 4, 130).oneOf()
      begin(prior)
    },
    completeStage, stop(4), stop(130), dispose(false),
  }

  val Safety = all {
    s.published implies (s.accepted and s.observedStop == 0 and not(s.staged)),
    s.prior != 0 implies s.exit == s.prior,
    (s.prior == 0 and s.observedStop != 0) implies s.exit == s.observedStop,
  }
}
