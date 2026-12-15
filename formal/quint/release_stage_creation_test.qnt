module ReleaseStageCreationTest {
  import ReleaseStageCreation.* from "./release_stage_creation"

  action startDraft = openStage.then(createMarker(true)).then(createDraft(true))
  action acceptDraft = startDraft.then(writeReceipt).then(confirmStage)

  run unchangedStageIsAdmittedTest =
    init.then(acceptDraft).expect(s.admitted and Safety)

  run interruptedBeforeReceiptAllowsOnlyTheOriginalNameTest =
    init.then(startDraft).then(interrupt)
      .expect(liveClaim == Missing and s.recordedAt == Missing and
        canDiscard(liveClaim, Missing, Owned, false) and
        not(canDiscard(liveClaim, Missing, Owned, true)) and Safety)

  run writtenReceiptDoesNotEstablishALiveClaimTest =
    init.then(startDraft).then(writeReceipt).then(interrupt)
      .expect(s.recordedAt == Owned and liveClaim == Missing and
        not(canDiscard(liveClaim, Owned, Foreign, false)) and Safety)

  run matchingClaimCannotOverrideAnotherReceiptTest =
    init.then(acceptDraft)
      .expect(not(canDiscard(liveClaim, Foreign, Owned, false)) and Safety)

  run legacyMarkerCannotOverrideALiveClaimTest =
    init.then(acceptDraft)
      .expect(not(canDiscard(liveClaim, Missing, Foreign, false)) and
        canDiscard(Missing, Missing, Foreign, false) and Safety)

  run rewrittenMatchingReceiptOnlyAllowsRecoveryAfterRestartTest =
    init.then(acceptDraft).expect(lostClaimChangesRecovery and Safety)

  run forgettingAnActiveClaimViolatesCleanupSafetyTest =
    init.then(acceptDraft).expect(not(cleanupSafety(Missing)) and Safety)

  run replacedStageCannotBeOpenedTest =
    init.then(replaceStage).then(openStage)
      .expect(s.phase == Finished and s.markedAt == Missing and Safety)

  run movedStageKeepsBothChildrenButIsRefusedTest =
    init.then(openStage).then(replaceStage).then(createMarker(true)).then(createDraft(true))
      .then(writeReceipt).then(confirmStage)
      .expect(not(s.admitted) and s.recordedAt == Owned and s.draftedAt == Owned and Safety)

  run markerByPathChangesReplacementTest =
    init.then(openStage).then(replaceStage).then(createMarker(false))
      .expect(s.markedAt == Foreign and not(Safety))

  run draftByPathChangesReplacementTest =
    init.then(openStage).then(createMarker(true)).then(replaceStage).then(createDraft(false))
      .expect(s.draftedAt == Foreign and not(Safety))
}
