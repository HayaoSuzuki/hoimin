module ReleaseStageCreationTest {
  import ReleaseStageCreation.* from "./release_stage_creation"

  run unchangedStageIsAdmittedTest =
    init.then(openStage).then(createMarker(true)).then(createDraft(true))
      .then(writeReceipt).then(confirmStage).expect(s.admitted and Safety)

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
