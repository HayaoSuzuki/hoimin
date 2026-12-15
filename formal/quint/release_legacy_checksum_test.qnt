module ReleaseLegacyChecksumTest {
  import ReleaseLegacyChecksum.* from "./release_legacy_checksum"
  import ReleaseLegacyChecksumCases.* from "./release_legacy_checksum_cases"

  // Drive the real actions until the chosen exit, a refusal, or completion.
  // A missing file cannot trigger an exit. At most four removals are needed
  // including the surrounding asset. Pad shorter attempts with stuttering.
  action advance(stop: Stop): bool =
    if (s.phase != Removing) s' = s
    else removeOne(
      (stop == AfterPayload and s.nested == Partial) or
      (stop == AfterMarker and s.nested == Marker) or
      (stop == AfterDirectory and s.nested == Empty), false)

  run leanOutcomesTest = init.expect(all {
    outcomes.length() == 48,
    outcomes.indices().map(i => (outcomes[i]._1, outcomes[i]._2, outcomes[i]._3)).size() == 48,
  }).then(outcomes.length().reps(i => {
    val row = outcomes[i]
    init.then(openDraft(row._2, row._1)).then(inspect)
      .then(4.reps(_ => advance(row._3).expect(Safety)))
      .expect(s.phase == row._4 and s.nested == row._5 and s.asset == (row._4 != Cleared))
  }))

  run restartAfterEveryRemovalTest = init.then(retryStep).then(inspect)
    .then(retryStep).expect(s.phase == Inspect and s.nested == Marker and s.asset)
    .then(inspect).then(retryStep).expect(s.phase == Inspect and s.nested == Empty and s.asset)
    .then(inspect).then(retryStep).expect(s.phase == Inspect and s.nested == Absent and s.asset)
    .then(inspect).then(retryStep).expect(s.phase == Cleared and not(s.asset) and Safety)

  run outerInventoryTakesPriorityTest = init.then(openDraft(Unmarked, true))
    .then(inspect).expect(s.phase == BadOuter and Safety)
    .then(step).then(inspect).expect(s.phase == BadOuter and Safety)

  run unmarkedPayloadTest = init.then(openDraft(Unmarked, false))
    .then(inspect).expect(s.phase == MissingMarker and Safety)

  run malformedEntryTest = init.then(openDraft(Invalid, false))
    .then(inspect).expect(s.phase == BadEntry and Safety)

  run interruptedMarkerFirstTest = init.then(openDraft(Partial, false)).then(inspect)
    .then(removesMarkerFirstStep).expect(not(Safety))
    .then(inspect).expect(s.phase == MissingMarker)

  run prematureOuterRemovalTest = init.then(openDraft(Partial, false)).then(inspect)
    .then(s' = { ...s, asset: false }).expect(not(Safety))
}
