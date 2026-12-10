module PypiWheelPreparationTest {
  import PypiWheelPreparation.* from "./pypi_wheel_preparation"

  action openStage = validate.then(claim(false))
  action copyAll = copyNext.then(copyNext).then(copyNext)
  action failOnSecond = begin(PartialSecond).then(openStage).then(copyNext).then(copyNext)

  run copiesVerifiedWheelsInFilenameOrderTest = init.then(begin(Canonical)).then(openStage).then(copyAll)
    .then(checkCopies(false))
    .expect(s.result == Prepared and s.attempted == inventory and s.directory == Claimed and Safety)

  run refusesPreviouslyOwnedDirectoryTest = init.then(begin(Occupied)).then(openStage)
    .expect(s.result == Exists and s.directory == Foreign and s.attempted == [] and Safety)

  run digestFailurePrecedesOccupiedDestinationTest = init.then(begin(InvalidWithOccupiedOutput)).then(validate)
    .expect(s.result == DigestFailed and s.directory == Foreign and not(s.claimAttempted) and Safety)

  run metadataFailureDoesNotClaimNewDestinationTest = init.then(begin(InvalidMetadata)).then(validate)
    .expect(s.result == MetadataFailed and s.directory == Absent and not(s.claimAttempted) and Safety)

  run failedCreateNeverCopiesTest = init.then(begin(RefusedClaim)).then(openStage)
    .expect(s.result == CreateFailed and s.directory == Absent and s.attempted == [] and Safety)

  run vanishedSourceLeavesClaimedDirectoryEmptyTest = init.then(begin(MissingFirst)).then(openStage).then(copyNext)
    .expect(s.result == SourceMissing and s.directory == Claimed and s.files == empty
      and s.attempted == [Macos] and Safety)

  run interruptedFirstCopyCanLeaveEmptyWheelTest = init.then(begin(EmptyFirst)).then(openStage).then(copyNext)
    .expect(s.result == CopyFailed and s.files.get(Macos) == Prefix(0)
      and s.files.get(Manylinux) == Missing and Safety)

  run interruptedSecondCopyKeepsItsPrefixAndFirstWheelTest = init.then(failOnSecond)
    .expect(s.result == CopyFailed and s.attempted == [Macos, Manylinux] and s.completed == [Macos]
      and s.files.get(Macos) == Complete and s.files.get(Manylinux) == Prefix(17)
      and s.files.get(Windows) == Missing and Safety)

  run sameDirectoryRetryRefusesEvenWithValidSourcesTest = init.then(failOnSecond).then(retry).then(openStage)
    .expect(s.result == Exists and s.directory == Claimed and s.attempted == []
      and s.files.get(Manylinux) == Prefix(17) and Safety)

  run allBytesCanBePresentWhenLastCopyFailsTest = init.then(begin(ErrorAfterFullLast)).then(openStage).then(copyAll)
    .expect(s.result == CopyFailed and s.completed == [Macos, Manylinux]
      and s.files.get(Windows) == Complete and Safety)

  run sourceChangeIsRejectedAfterCopyTest = init.then(begin(ChangedAfterValidation)).then(openStage).then(copyAll)
    .expect(s.phase == Checking and s.files.get(Windows) == Changed)
    .then(checkCopies(false))
    .expect(s.result == CopyDigestFailed and s.directory == Absent and s.files == empty and Safety)

  run reusingOccupiedOutputViolatesSafetyTest = init.then(begin(Occupied)).then(validate).then(claim(true))
    .expect(not(Safety))
}
