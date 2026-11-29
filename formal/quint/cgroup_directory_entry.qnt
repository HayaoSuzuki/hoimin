module CgroupDirectoryEntry {
  type Phase = New | Classifying | Confirming | Done
  type FileType = Directory | Other | Symlink | Missing | Failed
  type Probe = Exists | Gone | ProbeError
  type Outcome = Pending | Visit | Skip | Reject | TypeFailure | ProbeFailure | TimedOut
  type State = { phase: Phase, budget: int, entry: FileType, probe: Probe,
    classified: bool, probed: bool, outcome: Outcome }
  var s: State

  action init = s' = { phase: New, budget: 0, entry: Other, probe: Exists,
    classified: false, probed: false, outcome: Pending }

  action prepare(budget: int, entry: FileType, probe: Probe): bool = all {
    s.phase == New,
    s' = { ...s, phase: Classifying, budget: budget, entry: entry, probe: probe },
  }

  pure def finish(current: State, outcome: Outcome): State = {
    ...current, phase: Done, outcome: outcome,
  }

  action classify(legacy: bool): bool = all {
    s.phase == Classifying,
    s' = if (s.budget == 0 and not(legacy)) finish(s, TimedOut)
      else {
        val read = { ...s, classified: true }
        match s.entry {
          | Directory => finish(read, Visit)
          | Other => finish(read, Skip)
          | Symlink => finish(read, Reject)
          | Failed => finish(read, TypeFailure)
          | Missing => if (legacy) finish(read, TypeFailure) else { ...read, phase: Confirming }
        }
      },
  }

  action confirm = all {
    s.phase == Confirming,
    s' = if (s.budget < 2) finish(s, TimedOut) else {
      val observed = { ...s, probed: true }
      match s.probe {
        | Exists => finish(observed, TypeFailure)
        | Gone => finish(observed, Skip)
        | ProbeError => finish(observed, ProbeFailure)
      }
    },
  }

  action scenario(budget: int, entry: FileType, probe: Probe, legacy: bool): bool =
    match s.phase {
      | New => prepare(budget, entry, probe)
      | Classifying => classify(legacy)
      | Confirming => confirm
      | Done => s' = s
    }

  action directoryStep = scenario(1, Directory, Exists, false)
  action otherStep = scenario(1, Other, Exists, false)
  action symlinkStep = scenario(1, Symlink, Exists, false)
  action absentStep = scenario(2, Missing, Gone, false)
  action presentStep = scenario(2, Missing, Exists, false)
  action probeFailedStep = scenario(2, Missing, ProbeError, false)
  action beforeTypeStep = scenario(0, Directory, Exists, false)
  action beforeProbeStep = scenario(1, Missing, Gone, false)
  action legacyStep = scenario(0, Directory, Exists, true)

  action step = any {
    all {
      nondet budget = Set(0, 1, 2).oneOf()
      nondet entry = Set(Directory, Other, Symlink, Missing, Failed).oneOf()
      nondet probe = Set(Exists, Gone, ProbeError).oneOf()
      prepare(budget, entry, probe),
    },
    classify(false), confirm,
  }

  val Safety = all {
    s.classified implies s.budget >= 1,
    s.probed implies s.classified and s.entry == Missing and s.budget >= 2,
    s.outcome == Visit implies s.entry == Directory and s.classified,
    s.entry == Missing and s.outcome == Skip implies s.probed and s.probe == Gone,
  }
}
