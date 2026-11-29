module ReduceDiffRollback {
  type Phase = Published | Inspected | Captured | Done
  type Entry = Absent | SessionDiff | Replacement | NewOccupant
  type State = { phase: Phase, publicEntry: Entry, captured: Entry, removed: Entry,
    replaced: bool, occupied: bool, retained: bool, primary: int, exit: int }

  var s: State

  action init = s' = { phase: Published, publicEntry: SessionDiff, captured: Absent,
    removed: Absent, replaced: false, occupied: false, retained: false, primary: 4, exit: 4 }

  action replaceEntry = all {
    s.phase.in(Set(Published, Inspected)),
    s.publicEntry == SessionDiff,
    s' = { ...s, publicEntry: Replacement, replaced: true },
  }

  action inspect = all {
    s.phase == Published,
    s' = { ...s, phase: if (s.publicEntry == SessionDiff) Inspected else Done },
  }

  action capture = all {
    s.phase == Inspected,
    s' = { ...s, phase: Captured, publicEntry: Absent, captured: s.publicEntry },
  }

  action occupy = all {
    s.phase == Captured and s.publicEntry == Absent,
    s' = { ...s, publicEntry: NewOccupant, occupied: true },
  }

  action finish = all {
    s.phase == Captured,
    s' = if (s.captured == SessionDiff)
      { ...s, phase: Done, captured: Absent, removed: SessionDiff }
    else if (s.publicEntry == Absent)
      { ...s, phase: Done, publicEntry: s.captured, captured: Absent }
    else { ...s, phase: Done, retained: true },
  }

  action blindUnlink = all {
    s.phase == Inspected,
    s' = { ...s, phase: Done, removed: s.publicEntry, publicEntry: Absent },
  }

  action step = any { inspect, replaceEntry, capture, occupy, finish }

  action ownedStep = match s.phase {
    | Published => inspect
    | Inspected => capture
    | Captured => finish
    | Done => s' = s
  }

  action beforeInspectionStep = if (s.phase == Published and not(s.replaced)) replaceEntry else ownedStep

  action afterInspectionStep = if (s.phase == Inspected and not(s.replaced)) replaceEntry else ownedStep

  action restoreCollisionStep =
    if (s.phase == Captured and s.publicEntry == Absent) occupy else afterInspectionStep

  action checkThenUnlinkStep =
    if (s.phase == Inspected and s.replaced) blindUnlink else afterInspectionStep

  val Safety = all {
    s.exit == s.primary,
    s.removed.in(Set(Absent, SessionDiff)),
    s.replaced implies (s.publicEntry == Replacement or s.captured == Replacement),
    s.occupied implies s.publicEntry == NewOccupant,
    (s.phase == Done and s.captured != Absent) implies s.retained,
  }
}
