// A command holds the checksum lock until it returns or its process exits.
// Inputs stay stable and callers share the same temporary lock directory.
module ReleaseManifestRecovery {
  type File = Missing | Previous | Canonical
  type Stage = NoStage | Marked | Draft | Foreign
  type Phase = Setup | Idle | Claimed | Ready | Installed
  type State = { phase: Phase, file: File, initial: File, stage: Stage,
    foreignAtStart: bool, replaced: bool, interrupted: bool }

  var s: State

  action init = s' = { phase: Setup, file: Missing, initial: Missing,
    stage: NoStage, foreignAtStart: false, replaced: false, interrupted: false }

  action configure(initial: File, foreignAtStart: bool): bool = all {
    s.phase == Setup,
    s' = { ...s, phase: Idle, file: initial, initial: initial,
      stage: if (foreignAtStart) Foreign else NoStage, foreignAtStart: foreignAtStart },
  }

  val acceptsWrite = s.phase == Idle and s.stage != Foreign
  val verifies = acceptsWrite and s.file == Canonical

  action claim = all {
    acceptsWrite,
    s' = { ...s, phase: Claimed, stage: Marked },
  }

  action stageCandidate = all {
    s.phase == Claimed,
    s' = { ...s, phase: Ready, stage: Draft },
  }

  action replace = all {
    s.phase == Ready,
    s' = { ...s, phase: Installed, stage: Marked, file: Canonical, replaced: true },
  }

  action clean = all {
    s.phase == Installed,
    s' = { ...s, phase: Idle, stage: NoStage },
  }

  action interrupt = all {
    s.phase.in(Set(Claimed, Ready, Installed)),
    s' = { ...s, phase: Idle, interrupted: true },
  }

  action observe = all {
    s.phase == Idle,
    s' = s,
  }

  action step = if (s.phase == Setup) {
    nondet initial = Set(Missing, Previous).oneOf()
    nondet foreign = Bool.oneOf()
    configure(initial, foreign)
  } else any { claim, stageCandidate, replace, clean, interrupt, observe }

  action recover(cut: Phase): bool = if (s.phase == Setup) configure(Previous, false)
    else if (s.phase == cut and not(s.interrupted)) interrupt
    else if (s.phase == Idle and (not(s.replaced) or s.stage != NoStage)) claim
    else if (s.phase == Claimed) stageCandidate
    else if (s.phase == Ready) replace
    else if (s.phase == Installed) clean
    else observe

  action beforeReplaceStep = recover(Ready)
  action afterReplaceStep = recover(Installed)

  action losesStageMarkerStep =
    if (s.phase == Setup) configure(Previous, false)
    else if (s.phase == Idle and s.stage == NoStage) claim
    else if (s.phase == Claimed) stageCandidate
    else all { s.phase == Ready, s' = { ...s, phase: Idle, stage: Foreign } }

  val Safety = all {
    s.file == (if (s.replaced) Canonical else s.initial),
    (s.stage == Foreign) iff s.foreignAtStart,
    (s.phase == Claimed or s.phase == Installed) implies s.stage == Marked,
    (s.phase == Ready) implies s.stage == Draft,
    (s.phase == Idle and s.stage.in(Set(Marked, Draft))) implies acceptsWrite,
    (s.phase == Installed) implies s.replaced,
  }
}
