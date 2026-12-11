module PlatformArtifactAssemblyTest {
  import PlatformArtifactAssembly.* from "./platform_artifact_assembly"

  action completeOtherPlatforms = receive(Linux, Valid).then(receive(MacOS, Valid))
  action swapped = receive(Windows, Swapped).then(receive(Linux, Swapped)).then(receive(MacOS, Valid))

  run verifiedArchivesAssembleTest =
    init.then(receive(Windows, Valid)).then(completeOtherPlatforms).then(finish(true, true))
      .expect(s.outcome == Assembled and Safety)

  run wrongOwnerIsRejectedEvenWithAllNamesTest =
    init.then(swapped).then(finish(true, true)).expect(legacyAccepts and s.outcome == Rejected and Safety)

  run sharedDestinationHidesSwappedBuildsTest =
    init.then(swapped).then(finish(false, true)).expect(s.outcome == Assembled and not(Safety))

  run missingProducerDigestRejectsCompleteArchiveTest =
    init.then(receive(Windows, NoDigest)).then(completeOtherPlatforms).then(finish(true, true))
      .expect(s.outcome == Rejected and Safety)

  run badChecksumsPreventVisibleReleaseTest =
    init.then(receive(Windows, Valid)).then(completeOtherPlatforms).then(finish(true, false))
      .expect(s.outcome == Rejected and Safety)

  run repeatedNamesRejectArchiveTest =
    init.then(receive(Windows, Duplicate)).then(completeOtherPlatforms).then(finish(true, true))
      .expect(s.outcome == Rejected and Safety)
}
