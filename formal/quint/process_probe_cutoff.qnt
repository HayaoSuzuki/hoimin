module ProcessProbeCutoffSpec {
  const ALLOW_LATE_PROBE: bool
  type Stage = Initial | Ready | Queued | Finished
  type Reply = Absent | Present | Failed
  type Verdict = Pending | Quiescent | Unproven | Error
  type Input = { submit: int, start: int, cutoff: int, reply: Reply }
  type State = { stage: Stage, input: Input, probed: bool, verdict: Verdict }
  var s: State

  pure val funded = { submit: 1, start: 2, cutoff: 3, reply: Absent }
  action init = s' = { stage: Initial, input: funded, probed: false, verdict: Pending }

  action scenario(input: Input): bool = match s.stage {
    | Initial => s' = { ...s, input: input, stage: Ready }
    | Ready => s' = if (s.input.submit < s.input.cutoff) { ...s, stage: Queued }
      else { ...s, stage: Finished, verdict: Unproven }
    | Queued => {
      val mayProbe = ALLOW_LATE_PROBE or s.input.start < s.input.cutoff
      val verdict = if (not(mayProbe)) Unproven
        else if (s.input.reply == Absent) Quiescent
        else if (s.input.reply == Failed) Error else Unproven
      s' = { ...s, stage: Finished, probed: mayProbe, verdict: verdict }
    }
    | _ => all { s.stage == Initial, s' = s }
  }

  action absenceStep = scenario(funded)
  action presentStep = scenario({ ...funded, reply: Present })
  action fundedErrorStep = scenario({ ...funded, reply: Failed })
  action expiredQueueStep = scenario({ ...funded, start: 3, reply: Failed })
  action expiredRetryStep = scenario({ ...funded, submit: 3, start: 3 })
  action step = any { absenceStep, presentStep, fundedErrorStep, expiredQueueStep, expiredRetryStep }

  val Safety = all {
    s.probed implies (s.input.submit < s.input.cutoff and s.input.start < s.input.cutoff),
    s.verdict == Quiescent implies (s.probed and s.input.reply == Absent),
    s.verdict == Error implies (s.probed and s.input.reply == Failed),
  }
}

module ProcessProbeCutoff { import ProcessProbeCutoffSpec(ALLOW_LATE_PROBE=false).* }
module ProcessProbeIgnoresQueueExpiry { import ProcessProbeCutoffSpec(ALLOW_LATE_PROBE=true).* }
