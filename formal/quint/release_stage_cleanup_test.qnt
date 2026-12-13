module ReleaseStageCleanupTest {
  import ReleaseStageCleanup.* from "./release_stage_cleanup"

  run unchangedStageCanBeRemovedTest =
    init.then(openStage).then(discardDraft).then(unlinkMarker(true)).then(authorizeRemoval(true))
      .expect(s.unlinkedMarker == Owned and s.authorizedRemoval == Owned and Safety)

  run removedDraftDoesNotAuthorizeReplacementStageTest =
    init.then(openStage).then(discardDraft).then(replaceStage)
      .then(unlinkMarker(true)).then(authorizeRemoval(true))
      .expect(s.unlinkedMarker == Owned and s.authorizedRemoval == Missing and Safety)

  run replacementBeforeChildAccessRefusesRecoveryTest =
    init.then(openStage).then(replaceStage).then(discardDraft)
      .expect(s.hasDraft and s.phase == Finished and Safety)

  run replacingMarkerDuringCleanupViolatesSafetyTest =
    init.then(openStage).then(discardDraft).then(replaceStage).then(unlinkMarker(false))
      .expect(s.unlinkedMarker == Foreign and not(Safety))

  run skippingNameCheckDuringCleanupViolatesSafetyTest =
    init.then(openStage).then(discardDraft).then(unlinkMarker(true)).then(replaceStage)
      .then(authorizeRemoval(false)).expect(s.authorizedRemoval == Foreign and not(Safety))
}
