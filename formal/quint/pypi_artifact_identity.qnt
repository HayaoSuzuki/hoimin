// Inspect and publish each consume the receipt of the same preparation job.
module PyPIArtifactIdentity {
  type Phase = Pending | Prepared | Inspected | Finished
  type Available = Missing | Original | Recreated
  type Selection = Blocked | PreparedArtifact | DifferentArtifact
  type State = { phase: Phase, available: Available, receipt: bool,
    inspection: Selection, upload: Selection }

  var s: State
  action init = s' = { phase: Pending, available: Missing, receipt: false,
    inspection: Blocked, upload: Blocked }

  action prepare(receipt: bool): bool = all {
    s.phase == Pending,
    s' = { ...s, phase: Prepared, available: Original, receipt: receipt },
  }

  def choose(useName: bool): Selection = if (useName) match s.available {
      | Original => PreparedArtifact
      | Recreated => DifferentArtifact
      | Missing => Blocked
    } else if (s.receipt and s.available == Original) PreparedArtifact else Blocked

  action inspect = all {
    s.phase == Prepared,
    s' = { ...s, phase: Inspected, inspection: choose(false) },
  }

  action replaceArtifact = all {
    s.phase.in(Set(Prepared, Inspected)) and s.available != Recreated,
    s' = { ...s, available: Recreated },
  }

  action expireArtifact = all {
    s.phase.in(Set(Prepared, Inspected)) and s.available != Missing,
    s' = { ...s, available: Missing },
  }

  action publish(useName: bool): bool = all {
    s.phase == Inspected,
    s' = { ...s, phase: Finished,
      upload: if (s.inspection == PreparedArtifact) choose(useName) else Blocked },
  }

  action step = {
    nondet receipt = Bool.oneOf()
    any { prepare(receipt), inspect, replaceArtifact, expireArtifact, publish(false), s' = s }
  }

  action recreatedArtifactStep(useName: bool): bool = match s.phase {
    | Pending => prepare(true)
    | Prepared => inspect
    | Inspected => if (s.available == Original) replaceArtifact else publish(useName)
    | Finished => s' = s
  }

  action refusesRecreatedStep = recreatedArtifactStep(false)
  action downloadsByNameStep = recreatedArtifactStep(true)

  val Safety = all {
    s.inspection != DifferentArtifact,
    s.upload != Blocked implies
      (s.receipt and s.inspection == PreparedArtifact and s.upload == PreparedArtifact),
  }
}
