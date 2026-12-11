module PyPIWheelFileAccessTest {
  import PyPIWheelFileAccess.* from "./pypi_wheel_file_access"

  action validate = readFile.then(readFile).then(readFile).then(readFile).then(readFile).then(readFile)
  action writeDraft = validate.then(claim).then(readFile).then(createDraft(true))
  action verifyDraft = readFile.then(readFile)
  action finish = verifyDraft.then(inspectDraft(true)).then(publish)

  run rejectsManifestBeforeClaimingTest = init.then(begin(Fifo(Manifest), Prior))
    .then(readFile).then(readFile).expect(s.result == NonRegular and s.stage == NoStage and Safety)

  run rejectsReplacedSourceAndCleansOwnedStageTest = init.then(begin(Fifo(CopySource), Absent))
    .then(validate).then(claim).then(readFile)
    .expect(s.result == NonRegular and s.stage == NoStage and Safety)

  run copiedBytesMustMatchBeforePublicationTest = init.then(begin(ChangedCopy, Absent))
    .then(writeDraft).then(readFile).expect(s.result == DigestMismatch and s.stage == NoStage and Safety)

  run rejectsLinkedDraftAndPreservesForeignStageTest = init.then(begin(LinkedDraft, Absent))
    .then(writeDraft).expect(s.result == ForeignStage and s.stage == ForeignDraft and Safety)
    .then(retry).then(validate).then(claim)
    .expect(s.result == ForeignStage and s.stage == ForeignDraft and Safety)

  run fifoInDraftIsRetainedUntilAnOrdinaryRetryTest = init.then(begin(Fifo(DraftMetadata), Absent))
    .then(writeDraft).then(readFile).then(readFile)
    .expect(s.result == ForeignStage and s.stage == ForeignDraft and Safety)
    .then(removeForeignEntry).then(retry).then(writeDraft).then(finish)
    .expect(s.result == Prepared and s.stage == NoStage and Safety)

  run blockingManifestViolatesSafetyTest = init.then(begin(Fifo(Manifest), Absent))
    .then(readFile).then(blocksOpeningManifestStep).expect(s.phase == Waiting and not(Safety))

  run overwritingLinkedDraftViolatesSafetyTest = init.then(begin(LinkedDraft, Absent))
    .then(validate).then(claim).then(readFile).then(overwritesLinkedDraftStep)
    .expect(s.peerChanged and not(Safety))

  run discardingForeignDraftViolatesSafetyTest = init.then(begin(Fifo(DraftDigest), Absent))
    .then(writeDraft).then(discardsForeignDraftStep)
    .expect(s.result == ForeignStage and s.stage == NoStage and not(Safety))

  run extraWheelAbortsPublicationTest = init.then(begin(ExtraDraft, Absent))
    .then(writeDraft).then(verifyDraft).then(inspectDraft(true))
    .expect(s.result == InventoryMismatch and s.stage == NoStage and Safety)

  run linkedWheelIsRetainedAfterReadbackTest = init.then(begin(LinkedReadback, Absent))
    .then(writeDraft).then(verifyDraft).then(inspectDraft(true))
    .expect(s.result == ForeignStage and s.stage == ForeignDraft and Safety)

  run skippingInventoryCheckViolatesSafetyTest = init.then(begin(ExtraDraft, Absent))
    .then(writeDraft).then(verifyDraft).then(bypassesDraftInspectionStep).then(publish)
    .expect(s.result == Prepared and not(Safety))
}
