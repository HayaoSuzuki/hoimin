// Unix janitor ownership of one lease whose open file description can be inherited.
// Removal has a named lease until finishRemoval abstracts marker and root deletion.
module JanitorLeaseModel {
  const UNLOCK_ABANDONED_REMOVAL: bool
  type Phase = Available | Inspecting | Preserved | Removing | Pending | Abandoned | Removed
  type Name = Active | Deleting | Absent
  // Only copies of the current file description can extend its lock lifetime.
  type State = { phase: Phase, name: Name, locked: bool, inherited: bool, retry: bool }
  var s: State

  action init = s' = { phase: Available, name: Active, locked: false, inherited: false, retry: false }

  action inspect = all {
    s.phase.in(Set(Available, Preserved, Abandoned)) and not(s.locked),
    // Each inspection opens a new file description.
    s' = { ...s, phase: Inspecting, locked: true, inherited: false, retry: s.phase != Available },
  }

  action forkChild = all {
    s.locked and not(s.inherited),
    s' = { ...s, inherited: true },
  }

  action childExits = all {
    s.inherited,
    s' = { ...s, inherited: false,
      locked: s.locked and s.phase.in(Set(Inspecting, Removing, Pending)) },
  }

  action preserve(unlock: bool): bool = all {
    s.phase == Inspecting,
    s' = { ...s, phase: Preserved, locked: s.inherited and not(unlock) },
  }

  action claim = all {
    s.phase == Inspecting and s.locked,
    s' = { ...s, phase: Removing, name: Deleting },
  }

  action defer = all {
    s.phase == Removing,
    s' = { ...s, phase: Pending },
  }

  action resume = all {
    s.phase == Pending,
    s' = { ...s, phase: Removing },
  }

  action abandonRemoval = all {
    s.phase.in(Set(Removing, Pending)),
    s' = { ...s, phase: Abandoned, locked: s.inherited and not(UNLOCK_ABANDONED_REMOVAL) },
  }

  action finishRemoval = all {
    s.phase == Removing,
    s' = { ...s, phase: Removed, name: Absent, locked: false },
  }

  action step = any {
    inspect, forkChild, childExits, preserve(true), claim, defer, resume,
    abandonRemoval, finishRemoval, s' = s,
  }

  action inheritedRetryStep = match s.phase {
    | Available => inspect
    | Inspecting => if (s.retry) claim else if (s.inherited) preserve(true) else forkChild
    | Preserved => inspect
    | Removing => finishRemoval
    | _ => s' = s
  }

  action removalRetry(deferred: bool): bool = match s.phase {
    | Available => inspect
    | Inspecting => claim
    | Removing => if (s.retry) finishRemoval
      else if (not(s.inherited)) forkChild
      else if (deferred) defer
      else abandonRemoval
    | Pending => abandonRemoval
    | Abandoned => inspect
    | _ => s' = s
  }

  action removalFailureRetryStep = removalRetry(false)
  action removalDeadlineRetryStep = removalRetry(true)

  action closesWithoutUnlockStep = match s.phase {
    | Available => inspect
    | Inspecting => if (s.inherited) preserve(false) else forkChild
    | _ => s' = s
  }

  val Safety = all {
    s.locked == s.phase.in(Set(Inspecting, Removing, Pending)),
    s.phase.in(Set(Removing, Pending, Abandoned)) implies s.name == Deleting,
    (s.phase == Removed) == (s.name == Absent),
  }
}

module JanitorInspectionLease {
  import JanitorLeaseModel(UNLOCK_ABANDONED_REMOVAL = true).*
}

module JanitorClosesAbandonedRemoval {
  import JanitorLeaseModel(UNLOCK_ABANDONED_REMOVAL = false).*
}
