// Capture opens shared Cargo.lock and generated member files within one lease.
module SbomCheckoutLease {
  type Writer = First | Second
  type Sidecar = Missing | Produced(Writer)
  type Holder = Idle | Capturing({ who: Writer, snapshot: int, generated: bool })
  type State = { holder: Holder, sidecar: Sidecar, version: int }

  var s: State
  pure val writers = Set(First, Second)
  action init = s' = { holder: Idle, sidecar: Missing, version: 0 }

  def free: bool = s.holder == Idle

  action start(who: Writer): bool = all {
    free,
    s' = { ...s, holder: Capturing({ who: who, snapshot: s.version, generated: false }), sidecar: Missing },
  }

  action generate(who: Writer): bool = match s.holder {
    | Capturing(active) => all {
        active.who == who,
        s' = { ...s, holder: Capturing({ ...active, generated: true }), sidecar: Produced(who) },
      }
    | Idle => all { false, s' = s }
  }

  action finish(who: Writer): bool = match s.holder {
    | Capturing(active) => all {
        active.who == who and active.generated,
        s' = { ...s, holder: Idle, sidecar: Missing },
      }
    | Idle => all { false, s' = s }
  }

  action stamp(ignoreLease: bool): bool = all {
    free or ignoreLease,
    s.version == 0,
    s' = { ...s, version: 1 },
  }

  action step = {
    nondet who = writers.oneOf()
    any { start(who), generate(who), finish(who), stamp(false), s' = s }
  }

  action precleanWithoutLease = s' = { ...s, sidecar: Missing }

  action removeLiveSidecarStep = if (free) start(First)
    else if (s.sidecar == Missing) generate(First)
    else precleanWithoutLease

  action stampDuringCaptureStep = if (free) start(First)
    else if (s.sidecar == Missing) generate(First)
    else stamp(true)

  val Safety = match s.holder {
    | Idle => s.sidecar == Missing
    | Capturing(active) => all {
        s.version == active.snapshot,
        s.sidecar == (if (active.generated) Produced(active.who) else Missing),
      }
  }
}
