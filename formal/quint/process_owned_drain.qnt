module ProcessOwnedDrainSpec {
  const TRACK_SETUP: bool
  type Stage = Idle | Queued | Preparing | Running | Output | Settled
  type State = { stage: Stage, waiting: bool, inspected: bool, observed: Stage,
    allReaped: bool, outputJoined: bool }
  var s: State

  action init = s' = { stage: Idle, waiting: false, inspected: false, observed: Idle,
    allReaped: false, outputJoined: false }
  action submit = all { s.stage == Idle, s' = { ...s, stage: Queued, waiting: true } }
  action prepare = all { s.stage == Queued, s' = { ...s, stage: Preparing } }
  action spawnChild = all { s.stage == Preparing, s' = { ...s, stage: Running } }
  action reapChild = all { s.stage == Running, s' = { ...s, stage: Output } }
  action loseWaiter = all { s.waiting, s' = { ...s, waiting: false } }
  action settle = all { Set(Queued, Preparing, Output).contains(s.stage), s' = { ...s, stage: Settled } }

  pure def proved(stage: Stage): bool =
    Set(Idle, Settled).contains(stage) or (not(TRACK_SETUP) and Set(Queued, Preparing).contains(stage))

  action inspect = all {
    not(s.inspected) or s.observed != s.stage,
    s' = { ...s, inspected: true, observed: s.stage,
      allReaped: proved(s.stage), outputJoined: proved(s.stage) },
  }

  action step = any { submit, prepare, spawnChild, reapChild, loseWaiter, settle, inspect }

  action detached(waitInSetup: bool): bool =
    if (s.stage == Idle) submit
    else if (s.stage == Queued and waitInSetup) prepare
    else if (s.waiting) loseWaiter
    else if (not(s.inspected)) inspect
    else if (s.stage != Settled) settle
    else inspect

  action queuedStep = detached(false)
  action preparingStep = detached(true)

  val Safety = all {
    s.inspected implies (s.allReaped == Set(Idle, Settled).contains(s.observed)),
    s.allReaped == s.outputJoined,
  }
}

module ProcessOwnedDrain { import ProcessOwnedDrainSpec(TRACK_SETUP=true).* }
module ProcessDrainForgetsSetup { import ProcessOwnedDrainSpec(TRACK_SETUP=false).* }
