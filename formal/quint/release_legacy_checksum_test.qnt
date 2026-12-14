module ReleaseLegacyChecksumTest {
  import ReleaseLegacyChecksum.* from "./release_legacy_checksum"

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
