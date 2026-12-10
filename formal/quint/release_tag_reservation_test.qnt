module ReleaseTagReservationTest {
  import ReleaseTagReservation.* from "./release_tag_reservation"

  run sameCommitUsesSameTagTest = init
    .then(prepare(1, 1)).then(prepare(2, 1))
    .then(push(1, Receipt)).then(push(2, Receipt))
    .expect(s.frontier == 1 and s.workers.get(1).version == 2 and s.workers.get(2).version == 2 and Safety)

  run olderStaleProposalCannotRewindFrontierTest = init
    .then(prepare(1, 1)).then(prepare(2, 2))
    .then(push(2, Receipt)).then(push(1, Receipt)).then(prepare(1, 1))
    .expect(s.frontier == 2 and s.workers.get(1).phase == Superseded and s.tags.get(2) == 0 and Safety)

  run newerRetryChoosesTagAfterExistingMaximumTest = init
    .then(prepare(1, 1)).then(prepare(2, 2))
    .then(push(1, Receipt)).then(push(2, Receipt)).then(prepare(2, 2)).then(push(2, Receipt))
    .expect(s.frontier == 2 and s.tags.get(2) == 1 and s.tags.get(3) == 2 and Safety)

  run lostReceiptResolvesBeforeAncestryCheckTest = init
    .then(prepare(1, 1)).then(push(1, Lost))
    .then(prepare(2, 2)).then(push(2, Receipt))
    .then(prepare(1, 1))
    .expect(s.frontier == 2 and s.workers.get(1).phase == Done and s.workers.get(1).version == 2 and Safety)

  run finalReadCanRecoverLostReceiptTest = init
    .then(prepare(1, 1)).then(push(1, RemoteFailure))
    .then(prepare(1, 1)).then(push(1, Lost)).then(prepare(1, 1))
    .expect(s.workers.get(1).phase == Done and s.tags.get(2) == 1 and Safety)

  run finalReadRefusesMissingTagTest = init
    .then(prepare(1, 1)).then(push(1, RemoteFailure))
    .then(prepare(1, 1)).then(push(1, RemoteFailure)).then(prepare(1, 1))
    .expect(s.frontier == 0 and s.workers.get(1).phase == Failed and Safety)

  run timeoutWithoutWriteRetriesAndFinalReadRecoversAppliedTimeoutTest = init
    .then(timeoutThenFinalReadStep).then(timeoutThenFinalReadStep)
    .expect(s.frontier == 0 and s.workers.get(1).phase == Retry and Safety)
    .then(timeoutThenFinalReadStep).then(timeoutThenFinalReadStep)
    .expect(s.frontier == 1 and s.workers.get(1).phase == Retry and Safety)
    .then(timeoutThenFinalReadStep)
    .expect(s.workers.get(1).phase == Done and s.tags.get(2) == 1 and Safety)

  run unappliedTimeoutsExhaustTheBudgetTest = init
    .then(prepare(1, 1)).then(push(1, TimedOutUnapplied))
    .then(prepare(1, 1)).then(push(1, TimedOutUnapplied)).then(prepare(1, 1))
    .expect(s.frontier == 0 and s.workers.get(1).phase == Failed and Safety)

  run shaConcurrencyBlocksOverlappingReservationTest = init
    .then(prepareInWorkflow(1, 2)).expect(not(workflowAvailable(s, 3, 2)))
    .then(prepareInWorkflow(2, 1)).then(push(2, Receipt))
    .then(push(1, Receipt)).expect(not(workflowAvailable(s, 3, 2)))
    .then(prepareInWorkflow(1, 2)).then(push(1, Receipt))
    .then(prepareInWorkflow(3, 2))
    .expect(s.workers.get(3).phase == Done and s.workers.get(3).version == 3 and Safety)

  run interveningReleaseMakesTwoCleanProposalsDifferTest = init
    .then(prepare(1, 2)).then(prepare(2, 1)).then(push(2, Receipt))
    .then(prepare(3, 2)).then(push(3, Receipt)).then(push(1, Receipt))
    .expect(s.frontier == 2 and s.tags.get(1) == 2 and s.tags.get(3) == 2 and not(Safety))

  run mutableManifestCanAlsoGiveDifferentProposalsTest = init
    .then(mutableManifestStep).then(mutableManifestStep).then(mutableManifestStep).then(mutableManifestStep)
    .expect(s.frontier == 1 and s.tags.get(1) == 1 and s.tags.get(2) == 1 and not(Safety))

  run transmittedFrontierUpdateChecksOldValueEvenIfTargetIsReachedTest = init
    .then(prepare(1, 2)).then(advertisePush(1))
    .expect(s.workers.get(1).updateFrontier)
    .then(prepareWithFloor(2, 2, 2)).then(push(2, Receipt)).then(receivePush(1, Receipt))
    .expect(s.frontier == 2 and s.tags.get(1) == 0 and s.tags.get(2) == 2 and
      s.workers.get(1).phase == Retry and Safety)

  run omittedFrontierDoesNotRewindAnInterveningUpdateTest = init
    .then(prepareWithFloor(1, 1, 1)).then(prepare(2, 1)).then(push(2, Receipt))
    .then(advertisePush(1)).expect(not(s.workers.get(1).updateFrontier))
    .then(prepare(3, 2)).then(push(3, Receipt)).then(receivePush(1, Receipt))
    .expect(s.frontier == 2 and s.tags.get(1) == 1 and s.tags.get(2) == 1 and s.tags.get(3) == 2 and
      s.workers.get(1).phase == Done)

  run transmittedTagCreationChecksOldValueEvenIfTagNowMatchesTest = init
    .then(prepare(1, 2)).then(prepare(2, 2))
    .then(prepareWithFloor(3, 2, 2)).then(push(3, Receipt))
    .then(advertisePush(1)).expect(s.workers.get(1).createTag and not(s.workers.get(1).updateFrontier))
    .then(push(2, Receipt)).then(receivePush(1, Receipt))
    .expect(s.frontier == 2 and s.tags.get(1) == 2 and s.workers.get(1).phase == Retry)
}
