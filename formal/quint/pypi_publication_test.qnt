module PyPIPublicationTest {
  import PyPIPublication.* from "./pypi_publication"

  run staleInspectionCanReconcileAfterAnotherJobPublishesTest = init
    .then(start(1, false)).then(start(2, false))
    .then(inspect(1, MetadataAbsent)).then(inspect(2, MetadataAbsent))
    .then(queue(1)).then(acquire(TestPyPI)).then(queue(2))
    .then(send(1, Acknowledged)).then(send(1, Acknowledged)).then(send(1, Acknowledged))
    .then(acquire(TestPyPI)).then(send(2, Acknowledged))
    .expect(s.runs.get(2).uploadResult == Duplicate and s.groups.get(TestPyPI).files == wheels and Safety)
    .then(verify(1, true)).then(verify(2, true))
    .expect(s.runs.get(1).phase == Done and s.runs.get(2).phase == Done and Safety)

  run newestPendingJobReplacesOnlyItsPredecessorTest = init
    .then(start(1, false)).then(start(2, false)).then(start(3, false))
    .then(inspect(1, MetadataAbsent)).then(queue(1)).then(acquire(TestPyPI))
    .then(inspect(2, MetadataAbsent)).then(queue(2))
    .then(inspect(3, MetadataAbsent)).then(queue(3))
    .expect(s.runs.get(2).phase == Cancelled and s.groups.get(TestPyPI).running == 1 and
      s.groups.get(TestPyPI).pending == 3 and Safety)

  run staleMetadataRequiresVerificationAfterDuplicateTest = init
    .then(start(1, false)).then(inspect(1, MetadataAbsent)).then(queue(1)).then(acquire(TestPyPI))
    .then(send(1, Acknowledged)).then(send(1, Acknowledged)).then(send(1, Acknowledged))
    .then(verify(1, true)).expect(s.runs.get(1).phase == Done)
    .then(start(2, false)).then(inspect(2, MetadataAbsent)).then(queue(2)).then(acquire(TestPyPI))
    .then(send(2, Acknowledged))
    .expect(s.runs.get(2).uploadResult == Duplicate and s.runs.get(2).phase == AwaitingVerify
      and s.groups.get(TestPyPI).files == wheels and Safety)
    .then(verify(2, false))
    .expect(s.runs.get(2).phase == Failed and s.runs.get(2).failure == VerificationFailed and Safety)

  run partialUploadPersistsAndFailsNextInspectionTest = init
    .then(start(1, false)).then(inspect(1, MetadataAbsent)).then(queue(1)).then(acquire(TestPyPI))
    .then(send(1, Acknowledged)).then(send(1, Refused))
    .then(verify(1, false))
    .then(start(2, false)).then(inspect(2, Invalid))
    .expect(s.groups.get(TestPyPI).files == Set(1) and s.runs.get(2).failure == InspectFailed and Safety)
    .then(queue(2).fail())

  run lostFinalReplyCanReconcileInTheSameRunTest = init
    .then(start(1, true)).then(inspect(1, MetadataAbsent)).then(queue(1)).then(acquire(TestPyPI))
    .then(send(1, Acknowledged)).then(send(1, Acknowledged)).then(send(1, CommittedWithoutReply))
    .expect(s.groups.get(TestPyPI).files == wheels and s.runs.get(1).phase == AwaitingVerify
      and s.runs.get(1).uploadResult == UploadFailed and Safety)
    .then(verify(1, true))
    .expect(s.runs.get(1).index == Production and s.runs.get(1).testVerified and Safety)

  run publisherFailureBeforeUploadBlocksVerificationTest = init
    .then(start(1, true)).then(inspect(1, MetadataAbsent)).then(queue(1)).then(acquire(TestPyPI))
    .then(failPublisher(1))
    .expect(s.runs.get(1).phase == Failed and s.runs.get(1).failure == PublisherFailed and Safety)
    .then(verify(1, false).fail())

  run completedUploadRequiresSuccessfulPostUploadVerificationTest = init
    .then(start(1, true)).then(inspect(1, MetadataAbsent)).then(queue(1)).then(acquire(TestPyPI))
    .then(send(1, Acknowledged)).then(send(1, Acknowledged)).then(send(1, Acknowledged))
    .then(verify(1, false))
    .expect(s.runs.get(1).index == TestPyPI and s.runs.get(1).failure == VerificationFailed and Safety)

  run reuseHasItsOwnVerificationGateTest = init
    .then(start(1, true)).then(inspect(1, MetadataAbsent)).then(queue(1)).then(acquire(TestPyPI))
    .then(send(1, Acknowledged)).then(send(1, Acknowledged)).then(send(1, Acknowledged))
    .then(start(2, true)).then(inspect(2, ExistingVerified)).then(queue(2)).then(acquire(TestPyPI))
    .then(skipUpload(2)).then(verify(2, false))
    .expect(s.runs.get(2).index == TestPyPI and s.runs.get(2).failure == VerificationFailed and Safety)

  run testAndProductionUseDifferentUploadGroupsTest = init
    .then(start(1, true)).then(start(2, false))
    .then(inspect(1, MetadataAbsent)).then(inspect(2, MetadataAbsent))
    .then(queue(1)).then(acquire(TestPyPI)).then(queue(2))
    .then(send(1, Acknowledged)).then(send(1, Acknowledged)).then(send(1, Acknowledged))
    .then(verify(1, true)).then(inspect(1, MetadataAbsent)).then(queue(1)).then(acquire(Production))
    .then(acquire(TestPyPI))
    .expect(s.groups.get(TestPyPI).running == 2 and s.groups.get(Production).running == 1 and Safety)
    .then(send(2, Acknowledged)).then(send(1, Acknowledged))
    .then(send(1, Acknowledged)).then(send(1, Acknowledged)).then(verify(1, true))
    .expect(s.runs.get(1).phase == Done and s.runs.get(2).uploadResult == Duplicate and Safety)

  run earlierSubmissionCanCommitAfterTheNextPublisherStartsTest = init
    .then(start(1, false)).then(inspect(1, MetadataAbsent)).then(queue(1)).then(acquire(TestPyPI))
    .then(send(1, Unresolved))
    .then(start(2, false)).then(inspect(2, MetadataAbsent)).then(queue(2)).then(acquire(TestPyPI))
    .then(settleUpload(TestPyPI, 1, 1, true))
    .expect(s.groups.get(TestPyPI).running == 2 and s.groups.get(TestPyPI).files == Set(1))
    .then(send(2, Acknowledged))
    .expect(s.runs.get(2).uploadResult == Duplicate and s.runs.get(1).uploadResult == UploadFailed and Safety)

  run twoUnresolvedSubmissionsOfTheSameWheelStayDistinctTest = init
    .then(start(1, false)).then(inspect(1, MetadataAbsent)).then(queue(1)).then(acquire(TestPyPI))
    .then(send(1, Unresolved))
    .then(start(2, false)).then(inspect(2, MetadataAbsent)).then(queue(2)).then(acquire(TestPyPI))
    .then(send(2, Unresolved))
    .then(settleUpload(TestPyPI, 1, 1, false))
    .expect(s.groups.get(TestPyPI).unresolved == Set({ job: 2, wheel: 1 }))
    .then(settleUpload(TestPyPI, 2, 1, true))
    .expect(s.groups.get(TestPyPI).files == Set(1) and s.groups.get(TestPyPI).unresolved == Set() and Safety)
}
