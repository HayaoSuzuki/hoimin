module CleanupThreadAdmission {
  type Stage = Initial | Ready | Queued | Finished
  type Input = { deadline: int, submit: int, start: int, waiting: bool }
  type State = { stage: Stage, input: Input, spawned: bool, ran: bool, timedOut: bool }
  var s: State

  action init = s' = { stage: Initial, input: { deadline: 5, submit: 0, start: 0, waiting: true },
    spawned: false, ran: false, timedOut: false }

  action scenario(input: Input, ignoresCutoff: bool): bool = match s.stage {
    | Initial => s' = { ...s, stage: Ready, input: input }
    | Ready => {
      val maySpawn = ignoresCutoff or s.input.submit < s.input.deadline
      s' = { ...s, stage: if (maySpawn) Queued else Finished, spawned: maySpawn,
        timedOut: not(maySpawn) }
    }
    | Queued => {
      val mayRun = ignoresCutoff or (s.input.start < s.input.deadline and s.input.waiting)
      s' = { ...s, stage: Finished, ran: mayRun, timedOut: s.input.waiting and not(mayRun) }
    }
    | _ => all { s.stage == Initial, s' = s }
  }

  pure val normal = { deadline: 5, submit: 2, start: 3, waiting: true }
  action beforeCutoffStep = scenario(normal, false)
  action expiredBeforeSpawnStep = scenario({ ...normal, submit: 5, start: 5 }, false)
  action expiredInQueueStep = scenario({ ...normal, start: 5 }, false)
  action cancelledInQueueStep = scenario({ ...normal, waiting: false }, false)
  action startsAfterCutoffStep = scenario({ ...normal, start: 5 }, true)

  action step = any { beforeCutoffStep, expiredBeforeSpawnStep, expiredInQueueStep, cancelledInQueueStep }

  val Safety = all {
    s.spawned implies s.input.submit < s.input.deadline,
    s.ran implies (s.spawned and s.input.waiting and s.input.start < s.input.deadline),
    s.timedOut implies not(s.ran),
  }
}
