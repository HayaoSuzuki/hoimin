module ReleaseManifestRecoveryTest {
  import ReleaseManifestRecovery.* from "./release_manifest_recovery"

  run rejectsOldManifestBeforeReclaimingDraftTest =
    init.then(configure(Previous, false)).then(claim).then(stageCandidate)
      .then(interrupt).expect(and { s.file == Previous, s.stage == Draft, not(verifies) })
      .then(observe).expect(s.stage == Draft)
      .then(claim).then(stageCandidate).then(replace).then(clean)
      .expect(and { verifies, s.stage == NoStage })

  run verifiesInstalledManifestBeforeReclaimingMarkerTest =
    init.then(configure(Missing, false)).then(claim).then(stageCandidate).then(replace)
      .expect(not(verifies))
      .then(interrupt).expect(and { verifies, s.stage == Marked })
      .then(observe).expect(s.stage == Marked)
      .then(claim).then(stageCandidate).then(replace).then(clean)
      .expect(and { verifies, s.stage == NoStage })

  run reclaimsMarkerBeforeAnyCandidateTest =
    init.then(configure(Missing, false)).then(claim).then(interrupt)
      .expect(and { s.file == Missing, s.stage == Marked, acceptsWrite })
      .then(claim).then(stageCandidate).then(replace).then(clean)
      .expect(and { verifies, s.stage == NoStage })

  run rejectsForeignStageTest =
    init.then(configure(Previous, true)).then(observe)
      .expect(and { s.stage == Foreign, s.file == Previous, not(acceptsWrite), not(verifies) })
}
