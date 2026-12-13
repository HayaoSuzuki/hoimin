module ReleaseStageCleanupTest {
  import ReleaseStageCleanup.* from "./release_stage_cleanup"

  run unchangedStageCanBeRemovedTest =
    init.then(openStage).then(discardDraft).then(unlinkMarker(true))
      .then(authorizeRemoval(true)).then(removeName(true))
      .expect(s.unlinkedMarker == Owned and s.removed == Owned and Safety)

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

  run removalStaysInMovedParentTest =
    init.then(openStage).then(discardDraft).then(unlinkMarker(true))
      .then(authorizeRemoval(true)).then(moveParent).then(removeName(true))
      .expect(s.parentMoved and s.removed == Owned and Safety)

  run reopeningMovedParentViolatesSafetyTest =
    init.then(openStage).then(discardDraft).then(unlinkMarker(true))
      .then(authorizeRemoval(true)).then(moveParent).then(removeName(false))
      .expect(s.removed == Foreign and not(Safety))

  run removalCanStillFollowAReplacedNameWithinTheSameParentTest =
    init.then(openStage).then(discardDraft).then(unlinkMarker(true))
      .then(authorizeRemoval(true)).then(replaceStage).then(removeName(true))
      .expect(s.authorizedRemoval == Owned and s.removed == Foreign and
        not(s.removedFromReplacementParent))
}
