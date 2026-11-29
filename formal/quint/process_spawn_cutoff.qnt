module ProcessSpawnCutoffSpec {
  const IGNORE_DEADLINE: bool
  type Stage = Initial | Ready | Preparing | Finished
  type Outcome = Waiting | Attempted | Expired | Cancelled
  type Input = { entry: int, admission: int, cutoff: int, cancelled: bool }
  type State = { stage: Stage, input: Input, prepared: bool, outcome: Outcome }
  var s: State

  pure val normal = { entry: 0, admission: 1, cutoff: 2, cancelled: false }
  action init = s' = { stage: Initial, input: normal, prepared: false, outcome: Waiting }

  action scenario(input: Input): bool = match s.stage {
    | Initial => s' = { ...s, stage: Ready, input: input }
    | Ready => {
      val prepare = IGNORE_DEADLINE or s.input.entry < s.input.cutoff
      s' = { ...s, stage: if (prepare) Preparing else Finished, prepared: prepare,
        outcome: if (prepare) Waiting else Expired }
    }
    | Preparing => {
      val result = if (s.input.cancelled) Cancelled
        else if (not(IGNORE_DEADLINE) and s.input.admission >= s.input.cutoff) Expired
        else Attempted
      s' = { ...s, stage: Finished, outcome: result }
    }
    | _ => all { s.stage == Initial, s' = s }
  }

  action fundedStep = scenario(normal)
  action expiredAtEntryStep = scenario({ ...normal, entry: 2, admission: 2 })
  action expiresInSetupStep = scenario({ ...normal, admission: 2 })
  action cancelledAtCutoffStep = scenario({ ...normal, admission: 2, cancelled: true })
  action step = any { fundedStep, expiredAtEntryStep, expiresInSetupStep, cancelledAtCutoffStep }

  val Safety = all {
    s.prepared implies s.input.entry < s.input.cutoff,
    s.outcome == Attempted implies (s.prepared and s.input.admission < s.input.cutoff and not(s.input.cancelled)),
    (s.stage == Finished and s.prepared and s.input.cancelled) implies s.outcome == Cancelled,
  }
}

module ProcessSpawnCutoff { import ProcessSpawnCutoffSpec(IGNORE_DEADLINE=false).* }
module ProcessSpawnIgnoresDeadline { import ProcessSpawnCutoffSpec(IGNORE_DEADLINE=true).* }
