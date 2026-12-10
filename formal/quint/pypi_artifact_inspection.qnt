// Each archive represents one release tag. Index verification abstracts
// remote bytes and provenance as valid when the existing release is visible.
module PyPIArtifactInspection {
  type Entry = Wheel(int) | Attestation(int) | OtherDistribution
  type Delivery = MatchingDigest | NoDigest | BadDigest | MissingArtifact
  type Index = Absent | Existing
  type Phase = Waiting | Received | Observed | Done
  type Inspection = Pending | Blocked | InvalidLayout | WrongWheelCount | Reuse | Upload
  type State = { phase: Phase, delivery: Delivery, entries: Set[Entry],
    index: Index, inspection: Inspection }

  pure val complete: Set[Entry] = Set(0, 1, 2).fold(Set(), (files, platform) =>
    files.union(Set(Wheel(platform), Attestation(platform))))
  pure val missingWheel = complete.exclude(Set(Wheel(2)))
  pure val missingAttestation = complete.exclude(Set(Attestation(2)))
  pure val wrongPlatform = complete.exclude(Set(Wheel(2), Attestation(2)))
    .union(Set(Wheel(3), Attestation(3)))
  pure val extraDistribution = complete.union(Set(OtherDistribution))
  pure val inventories = Set(complete, missingWheel, missingAttestation, wrongPlatform, extraDistribution)
  pure val deliveries = Set(MatchingDigest, NoDigest, BadDigest, MissingArtifact)

  var s: State

  pure def delivered(delivery: Delivery): bool = delivery.in(Set(MatchingDigest, NoDigest))
  pure def wheelCount(entries: Set[Entry]): int = entries.filter(entry => match entry {
    | Wheel(_) => true
    | _ => false
  }).size()

  action init = s' = { phase: Waiting, delivery: MissingArtifact, entries: Set(),
    index: Absent, inspection: Pending }

  action receive(delivery: Delivery, entries: Set[Entry]): bool = all {
    s.phase == Waiting,
    s' = { ...s, delivery: delivery,
      entries: if (delivery == MissingArtifact) Set() else entries,
      phase: if (delivered(delivery)) Received else Done,
      inspection: if (delivered(delivery)) Pending else Blocked },
  }

  action observe(index: Index): bool = all {
    s.phase == Received,
    s' = { ...s, phase: Observed, index: index },
  }

  action inspect(ignoreLayout: bool): bool = all {
    s.phase == Observed,
    s' = { ...s, phase: Done, inspection:
      if (s.index == Existing) {
        if (wheelCount(s.entries) == 3) Reuse else WrongWheelCount
      } else if (ignoreLayout or s.entries == complete) Upload else InvalidLayout },
  }

  action step = match s.phase {
    | Waiting => {
      nondet delivery = deliveries.oneOf()
      nondet entries = inventories.oneOf()
      receive(delivery, entries)
    }
    | Received => {
      nondet index = Set(Absent, Existing).oneOf()
      observe(index)
    }
    | Observed => inspect(false)
    | Done => s' = s
  }

  action incompleteUploadStep = match s.phase {
    | Waiting => receive(MatchingDigest, missingWheel)
    | Received => observe(Absent)
    | Observed => inspect(true)
    | Done => s' = s
  }

  val Safety = all {
    (s.inspection == Pending) iff (s.phase != Done),
    s.inspection.in(Set(Upload, InvalidLayout, Reuse, WrongWheelCount)) implies delivered(s.delivery),
    s.inspection == Upload implies s.index == Absent and s.entries == complete,
    s.inspection == Reuse implies s.index == Existing and wheelCount(s.entries) == 3,
    s.inspection == Blocked implies not(delivered(s.delivery)),
  }
}
