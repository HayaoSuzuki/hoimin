module ReleasePrivateDraftHandoffTest {
  import ReleasePrivateDraftHandoff.* from "./release_private_draft_handoff"

  run unchangedDraftIsPublishedTest =
    init.then(capture).then(verify).then(publish).then(confirm)
      .expect(s.accepted and s.output == Approved and Safety)

  run substitutedDraftNeverLeavesStagingTest =
    init.then(replaceDraft).then(capture).then(verify).then(restore)
      .expect(s.draft == DraftReplacement and s.privateDraft == Empty and s.output == Empty and Safety)

  run occupiedRollbackNamePreservesBothDraftsTest =
    init.then(replaceDraft).then(capture).then(verify).then(occupyDraft).then(restore)
      .expect(s.draft == Contender and s.privateDraft == DraftReplacement and s.output == Empty and Safety)

  run interruptedCapturedDraftWithMatchingReceiptIsReclaimedTest =
    init.then(capture).then(interrupt).then(recover(true))
      .expect(s.reclaimed == Approved and s.output == Empty and Safety)

  run interruptedSubstituteIsRetainedTest =
    init.then(replaceDraft).then(capture).then(interrupt).then(recover(true))
      .expect(s.phase == ChangedIdentity and s.privateDraft == DraftReplacement
        and s.reclaimed == Empty and Safety)

  run privateDraftWithoutReceiptIsRetainedTest =
    init.then(capture).then(interrupt).then(loseReceipt).then(recover(true))
      .expect(s.phase == MissingReceipt and s.privateDraft == Approved and s.reclaimed == Empty and Safety)

  run occupiedOldNameBlocksEvenAMatchingPrivateReceiptTest =
    init.then(capture).then(occupyDraft).then(interrupt).then(recover(true))
      .expect(s.phase == UnexpectedContents and s.draft == Contender and s.privateDraft == Approved
        and s.reclaimed == Empty and Safety)

  run interruptedCleanupCanFinishWithoutTheDraftOrMarkerTest =
    init.then(capture).then(interrupt).then(recover(true)).then(resume(true)).then(resume(true))
      .expect(cleaned and Safety)

  run staleReceiptDoesNotCoverNewDraftTest =
    init.then(capture).then(interrupt).then(recover(true)).then(reuseName(false)).then(resume(true))
      .expect(refusedReuse and s.phase == ChangedIdentity and s.draft == Contender and Safety)

  run staleReceiptDoesNotCoverNewPrivateNameTest =
    init.then(capture).then(interrupt).then(recover(true)).then(reuseName(true)).then(resume(true))
      .expect(refusedReuse and s.phase == ChangedIdentity and s.privateDraft == Contender and Safety)

  run twoNewNamesTakePrecedenceOverStaleReceiptTest =
    init.then(capture).then(interrupt).then(recover(true))
      .then(reuseName(false)).then(reuseName(true)).then(resume(true))
      .expect(refusedReuse and s.phase == UnexpectedContents and Safety)

  run unmarkedStageCannotAuthorizeEvenOnePrivateNameTest =
    init.then(capture).then(interrupt).then(recover(true)).then(resume(true))
      .then(reuseName(true)).then(resume(true))
      .expect(refusedReuse and s.phase == UnexpectedContents and s.privateDraft == Contender and Safety)

  run unmarkedStageCannotAuthorizeAnOriginalNameTest =
    init.then(capture).then(interrupt).then(recover(true)).then(resume(true))
      .then(reuseName(false)).then(resume(true))
      .expect(refusedReuse and s.phase == UnexpectedContents and s.draft == Contender and Safety)

  run unmarkedStageWithBothNamesIsRetainedTest =
    init.then(capture).then(interrupt).then(recover(true)).then(resume(true))
      .then(reuseName(true)).then(reuseName(false)).then(resume(true))
      .expect(refusedReuse and s.draft == Contender and s.privateDraft == Contender and Safety)

  run reusingPriorAuthorizationViolatesSafetyTest =
    init.then(capture).then(interrupt).then(recover(true)).then(reuseName(true)).then(resume(false))
      .expect(s.reclaimed == Contender and not(Safety))

  run lateOutputContenderIsNeverReplacedTest =
    init.then(capture).then(verify).then(occupyOutput).then(publish).then(recover(true))
      .expect(s.output == Contender and s.reclaimed == Approved and not(s.accepted) and Safety)

  run directlyPublishingTheReplacedDraftViolatesSafetyTest =
    init.then(replaceDraft).then(directPublish).then(confirm)
      .expect(s.output == DraftReplacement and not(s.accepted) and not(Safety))

  run emptyReceiptMustNotAuthorizePrivateCleanupTest =
    init.then(capture).then(interrupt).then(loseReceipt).then(recover(false))
      .expect(s.reclaimed == Approved and not(Safety))

  run replacingThePrivateNameAfterItsCheckStillMovesBeforeRejectionTest =
    init.then(capture).then(verify).then(replacePrivateName).then(publish).then(confirm)
      .expect(s.output == PrivateReplacement and not(s.accepted))
}
