// Unix janitor inspection of one leased root and a child inheriting the descriptor.
module JanitorInspectionLease {
  type Phase = Available | Inspecting | Preserved | Removing
  // Only copies of the current file description can extend its lock lifetime.
  type State = { phase: Phase, locked: bool, inherited: bool, retry: bool }
  var s: State

  action init = s' = { phase: Available, locked: false, inherited: false, retry: false }

  action inspect = all {
    s.phase.in(Set(Available, Preserved)) and not(s.locked),
    // Each inspection opens a new file description.
    s' = { phase: Inspecting, locked: true, inherited: false, retry: s.phase == Preserved },
  }

  action forkChild = all {
    s.locked and not(s.inherited),
    s' = { ...s, inherited: true },
  }

  action childExits = all {
    s.inherited,
    s' = { ...s, inherited: false, locked: s.locked and s.phase != Preserved },
  }

  action preserve(unlock: bool): bool = all {
    s.phase == Inspecting,
    s' = { ...s, phase: Preserved, locked: s.inherited and not(unlock) },
  }

  action claim = all {
    s.phase == Inspecting and s.locked,
    s' = { ...s, phase: Removing },
  }

  action step = any { inspect, forkChild, childExits, preserve(true), claim, s' = s }

  action inheritedRetryStep = match s.phase {
    | Available => inspect
    | Inspecting => if (s.retry) claim else if (s.inherited) preserve(true) else forkChild
    | Preserved => inspect
    | Removing => s' = s
  }

  action closesWithoutUnlockStep = match s.phase {
    | Available => inspect
    | Inspecting => if (s.inherited) preserve(false) else forkChild
    | _ => s' = s
  }

  val Safety = s.locked == s.phase.in(Set(Inspecting, Removing))
}
