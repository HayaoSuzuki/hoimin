module ReleaseStageCleanupTest {
  import ReleaseStageCleanup.* from "./release_stage_cleanup"

  run unchangedStageCanBeRemovedTest =
    init.then(openStage).then(discardDraft(true)).then(unlinkMarker(true))
      .then(authorizeRemoval(true)).then(removeName(true))
      .expect(s.unlinkedMarker == Owned and s.removed == Owned and Safety)

  run removedDraftDoesNotAuthorizeReplacementStageTest =
    init.then(openStage).then(discardDraft(true)).then(replaceStage)
      .then(unlinkMarker(true)).then(authorizeRemoval(true))
      .expect(s.unlinkedMarker == Owned and s.authorizedRemoval == Missing and Safety)

  run replacementBeforeChildAccessStillReclaimsOpenedDraftTest =
    init.then(openStage).then(replaceStage).then(discardDraft(true))
      .then(unlinkMarker(true)).then(authorizeRemoval(true))
      .expect(not(s.hasDraft) and s.unlinkedMarker == Owned and s.removed == Missing and Safety)

  run replacingMarkerDuringCleanupViolatesSafetyTest =
    init.then(openStage).then(discardDraft(true)).then(replaceStage).then(unlinkMarker(false))
      .expect(s.unlinkedMarker == Foreign and not(Safety))

  run skippingNameCheckDuringCleanupViolatesSafetyTest =
    init.then(openStage).then(discardDraft(true)).then(unlinkMarker(true)).then(replaceStage)
      .then(authorizeRemoval(false)).expect(s.authorizedRemoval == Foreign and not(Safety))

  run removalStaysInMovedParentTest =
    init.then(openStage).then(discardDraft(true)).then(unlinkMarker(true))
      .then(authorizeRemoval(true)).then(moveParent).then(removeName(true))
      .expect(s.parentMoved and s.removed == Owned and Safety)

  run reopeningMovedParentViolatesSafetyTest =
    init.then(openStage).then(discardDraft(true)).then(unlinkMarker(true))
      .then(authorizeRemoval(true)).then(moveParent).then(removeName(false))
      .expect(s.removed == Foreign and not(Safety))

  run removalCanStillFollowAReplacedNameWithinTheSameParentTest =
    init.then(openStage).then(discardDraft(true)).then(unlinkMarker(true))
      .then(authorizeRemoval(true)).then(replaceStage).then(removeName(true))
      .expect(s.authorizedRemoval == Owned and s.removed == Foreign and
        not(s.removedFromReplacementParent))

  run movedParentStillReportsOriginalCollisionTest =
    init.then(collideAndMoveParent).then(openStage).then(discardDraft(true))
      .then(unlinkMarker(true)).then(authorizeRemoval(true)).then(removeName(true))
      .expect(s.outcome == PublicationCollision and not(s.hasDraft) and Safety)

  run reopeningDraftAfterParentMoveMasksOriginalCollisionTest =
    init.then(collideAndMoveParent).then(openStage).then(discardDraft(false))
      .expect(s.outcome == CleanupFailed and s.hasDraft and not(Safety))

  run respectingBusyDraftCanStillReportCleanupFailureTest =
    init.then(collideAndMoveParent).then(openStage).then(holdDraftLock).then(discardDraft(true))
      .expect(s.outcome == CleanupFailed and s.hasDraft and s.unlinkedMarker == Missing and Safety)
}
