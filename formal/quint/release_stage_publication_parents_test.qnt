module ReleaseStagePublicationParentsTest {
  import ReleaseStagePublicationParents.* from "./release_stage_publication_parents"

  run publishesDraftWithoutInterferenceTest =
    init.then(publish(true, true)).then(verifyAndReclaim)
      .expect(s.movedDraft == Approved and s.accepted and Safety)

  run movedStagePreservesReplacementDraftTest =
    init.then(replaceStage).then(publish(true, true)).then(verifyAndReclaim)
      .expect(s.movedDraft == Approved and s.movedFrom == Opened and not(s.accepted) and Safety)

  run replacedOutputParentRetainsTheMoveInTheOriginalParentTest =
    init.then(replaceOutputParent).then(publish(true, true)).then(verifyAndReclaim)
      .expect(s.movedDraft == Approved and s.movedTo == Opened and not(s.accepted) and Safety)

  run lateContenderInMovedParentPreventsPublicationTest =
    init.then(occupyOpenedDestination).then(replaceOutputParent).then(publish(true, true))
      .expect(s.movedDraft == Absent and s.phase == Finished and Safety)

  run reopeningStageMovesForeignDraftBeforeRejectingTest =
    init.then(replaceStage).then(publish(false, true)).then(verifyAndReclaim)
      .expect(s.movedDraft == Foreign and not(s.accepted) and not(Safety))

  run reopeningOutputParentMovesApprovedDraftIntoReplacementTest =
    init.then(replaceOutputParent).then(publish(true, false)).then(verifyAndReclaim)
      .expect(s.movedDraft == Approved and s.movedTo == Replacement and not(Safety))

  run changingTheNameInTheOpenedStageCanStillMoveTheReplacementTest =
    init.then(replaceDraftInOpenedStage).then(publish(true, true)).then(verifyAndReclaim)
      .expect(s.movedDraft == Foreign and s.movedFrom == Opened and not(s.accepted))
}
