// Each archive represents one release tag. Index verification abstracts
// remote bytes and provenance as valid when the existing release is visible.
module PyPIArtifactInspection {
  type Entry = Wheel(int) | Attestation(int) | OtherDistribution
  type Delivery = MatchingDigest | NoDigest | BadDigest | MissingArtifact
  type Index = Absent | Existing
  type BuildEvidence = Valid | Malformed | WrongWheel | WrongDigest | WrongPredicate |
    BadSignature | WrongCommit
  type Phase = Waiting | Received | Observed | Done
  type Inspection = Pending | Blocked | InvalidLayout | InvalidBuildAttestation |
    WrongWheelCount | Reuse | Upload
  type State = { phase: Phase, delivery: Delivery, entries: Set[Entry],
    index: Index, proofs: int -> BuildEvidence, inspection: Inspection }

  pure val platforms = Set(0, 1, 2)
  pure val validProofs = platforms.mapBy(_ => Valid)
  pure val proofOutcomes = Set(Valid, Malformed, WrongWheel, WrongDigest, WrongPredicate,
    BadSignature, WrongCommit)
  pure val complete: Set[Entry] = platforms.fold(Set(), (files, platform) =>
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
    index: Absent, proofs: validProofs, inspection: Pending }

  action receiveWithProofs(delivery: Delivery, entries: Set[Entry], proofs: int -> BuildEvidence): bool = all {
    s.phase == Waiting,
    s' = { ...s, delivery: delivery, proofs: proofs,
      entries: if (delivery == MissingArtifact) Set() else entries,
      phase: if (delivered(delivery)) Received else Done,
      inspection: if (delivered(delivery)) Pending else Blocked },
  }
  action receive(delivery: Delivery, entries: Set[Entry]): bool =
    receiveWithProofs(delivery, entries, validProofs)

  action observe(index: Index): bool = all {
    s.phase == Received,
    s' = { ...s, phase: Observed, index: index },
  }

  action inspectWithChecks(ignoreLayout: bool, ignoreProofs: bool): bool = all {
    s.phase == Observed,
    s' = { ...s, phase: Done, inspection:
      if (s.index == Existing) {
        if (wheelCount(s.entries) == 3) Reuse else WrongWheelCount
      } else if (not(ignoreLayout) and s.entries != complete) InvalidLayout
      else if (ignoreProofs or s.proofs == validProofs) Upload else InvalidBuildAttestation },
  }
  action inspect(ignoreLayout: bool): bool = inspectWithChecks(ignoreLayout, false)

  action step = match s.phase {
    | Waiting => {
      nondet delivery = deliveries.oneOf()
      nondet entries = inventories.oneOf()
      nondet platform = platforms.oneOf()
      nondet outcome = proofOutcomes.oneOf()
      receiveWithProofs(delivery, entries, validProofs.put(platform, outcome))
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

  action proofScenario(ignoreProofs: bool): bool = match s.phase {
    | Waiting => receiveWithProofs(MatchingDigest, complete, validProofs.put(2, WrongDigest))
    | Received => observe(Absent)
    | Observed => inspectWithChecks(false, ignoreProofs)
    | Done => s' = s
  }
  action wrongProofStep = proofScenario(false)
  action trustsProofNamesStep = proofScenario(true)

  val Safety = all {
    (s.inspection == Pending) iff (s.phase != Done),
    s.inspection.in(Set(Upload, InvalidLayout, InvalidBuildAttestation, Reuse, WrongWheelCount))
      implies delivered(s.delivery),
    s.inspection == Upload implies s.index == Absent and s.entries == complete and s.proofs == validProofs,
    s.inspection == Reuse implies s.index == Existing and wheelCount(s.entries) == 3,
    s.inspection == Blocked implies not(delivered(s.delivery)),
  }
}
