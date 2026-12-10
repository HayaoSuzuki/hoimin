module PyPIArtifactInspectionTest {
  import PyPIArtifactInspection.* from "./pypi_artifact_inspection"

  action absentRelease = observe(Absent).then(inspect(false))
  action existingRelease = observe(Existing).then(inspect(false))

  run completeArchiveAuthorizesUploadTest = init.then(receive(MatchingDigest, complete)).then(absentRelease)
    .expect(s.inspection == Upload and Safety)

  run archiveWithoutDigestStillRequiresAllWheelsTest = init.then(receive(NoDigest, missingWheel)).then(absentRelease)
    .expect(s.inspection == InvalidLayout and Safety)

  run missingAttestationBlocksUploadTest = init.then(receive(MatchingDigest, missingAttestation)).then(absentRelease)
    .expect(s.inspection == InvalidLayout and Safety)

  run wrongPlatformBlocksUploadTest = init.then(receive(MatchingDigest, wrongPlatform)).then(absentRelease)
    .expect(s.inspection == InvalidLayout and Safety)

  run extraDistributionBlocksUploadTest = init.then(receive(MatchingDigest, extraDistribution)).then(absentRelease)
    .expect(s.inspection == InvalidLayout and Safety)

  run proofForDifferentBytesBlocksUploadTest = init
    .then(receiveWithProofs(MatchingDigest, complete, validProofs.put(2, WrongDigest)))
    .then(absentRelease).expect(s.inspection == InvalidBuildAttestation and Safety)

  run validExistingReleaseUsesTheIndexProofsTest = init
    .then(receiveWithProofs(MatchingDigest, complete, validProofs.put(2, Malformed)))
    .then(existingRelease).expect(s.inspection == Reuse and Safety)

  run treatingFilenamesAsProofViolatesSafetyTest = init
    .then(receiveWithProofs(MatchingDigest, complete, validProofs.put(2, BadSignature)))
    .then(observe(Absent)).then(inspectWithChecks(false, true))
    .expect(s.inspection == Upload and not(Safety))

  run bypassingLayoutStillViolatesSafetyTest = init
    .then(receive(MatchingDigest, missingWheel)).then(observe(Absent)).then(inspect(true))
    .expect(s.inspection == Upload and not(Safety))

  run reuseCanVerifyIndexAttestationsTest = init.then(receive(MatchingDigest, missingAttestation)).then(existingRelease)
    .expect(s.inspection == Reuse and Safety)

  run reuseRequiresLocalWheelsTest = init.then(receive(MatchingDigest, missingWheel)).then(existingRelease)
    .expect(s.inspection == WrongWheelCount and Safety)

  run digestMismatchBlocksInspectionTest = init.then(receive(BadDigest, complete))
    .expect(s.inspection == Blocked and s.entries == complete and Safety)

  run missingArchiveBlocksInspectionTest = init.then(receive(MissingArtifact, complete))
    .expect(s.inspection == Blocked and s.entries == Set() and Safety)
}
