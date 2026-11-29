module ProjectedDiskStop {
  type Event = None | OwnedProjection | ReserveProjection | Observation | OtherFailure
  type Step = Initial | Recorded | Followup | Done
  type Report = { phase: Step, first: Event, later: Event, primary: Event,
    measured: bool, owned: int, available: int, secondary: Set[Event] }
  var s: Report

  action init = s' = { phase: Initial, first: None, later: None, primary: None,
    measured: false, owned: 0, available: 0, secondary: Set() }

  pure def disk(event: Event): bool = Set(OwnedProjection, ReserveProjection, Observation).contains(event)

  pure def appendFailure(primary: Event, previous: Set[Event], failure: Event): Set[Event] =
    if (primary != None and failure != None and failure != primary) previous.union(Set(failure))
    else previous

  action scenario(first: Event, later: Event, dropProjection: bool): bool = match s.phase {
    | Initial => {
      val primary = if (disk(first) and (first == Observation or not(dropProjection))) first else None
      s' = { ...s, phase: Recorded, first: first, later: later,
        primary: primary, measured: primary == Observation,
        owned: if (primary == Observation) 4096 else 0,
        available: if (primary == Observation) 1024 else 0 }
    }
    | Recorded => s' = { ...s, phase: Followup,
      secondary: appendFailure(s.primary, s.secondary, s.later) }
    | Followup => s' = { ...s, phase: Done,
      secondary: appendFailure(s.primary, s.secondary, s.later) }
    | _ => all { s.phase == Initial, s' = s }
  }

  action ownedStep = scenario(OwnedProjection, OwnedProjection, false)
  action reserveStep = scenario(ReserveProjection, OtherFailure, false)
  action sampledPrimaryStep = scenario(Observation, ReserveProjection, false)
  action projectionPrimaryStep = scenario(OwnedProjection, ReserveProjection, false)
  action ordinaryStep = scenario(OtherFailure, OtherFailure, false)
  action losesRefusalStep = scenario(OwnedProjection, OwnedProjection, true)

  action step = any { ownedStep, reserveStep, sampledPrimaryStep, projectionPrimaryStep, ordinaryStep }

  val Safety = all {
    disk(s.first) implies s.primary == s.first,
    s.first == OtherFailure implies s.primary == None,
    s.measured == (s.primary == Observation),
    not(s.measured) implies (s.owned == 0 and s.available == 0),
    not(s.secondary.contains(s.primary)),
    s.phase == Done implies s.secondary == appendFailure(s.primary, Set(), s.later),
  }
}
