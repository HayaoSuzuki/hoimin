module ReleaseAttestationTest {
  import ReleaseAttestation.* from "./release_attestation"

  action captured = init.then(capture)
  action aggregateSigned = captured.then(signAggregate(true))
  action allSigned = aggregateSigned.then(signWheel(WindowsWheel, true))
    .then(signWheel(LinuxWheel, true)).then(signWheel(MacOSWheel, true))

  run verifiedInputsSignManifestAndEveryWheelTest = allSigned.then(verify(true))
    .expect(s.phase == Verified and Safety)

  run changedBytesBeforeCaptureBlockSigningTest = init.then(edit(Archive, Changed)).then(capture)
    .expect(s.phase == Failed and s.aggregate == NotSigned and Safety)

  run aggregateKeepsVerifiedDigestTest = captured.then(edit(Archive, Changed))
    .then(signAggregate(true)).expect(s.aggregate == Signed(approved) and Safety)

  run readingAggregatePathsAtSigningViolatesSafetyTest = captured.then(edit(Archive, Changed))
    .then(signAggregate(false)).expect(not(Safety))

  run wheelKeepsVerifiedDigestIfFileChangesTest = aggregateSigned.then(edit(WindowsWheel, Changed))
    .then(signWheel(WindowsWheel, true)).then(edit(WindowsWheel, Original(WindowsWheel)))
    .then(signWheel(LinuxWheel, true)).then(signWheel(MacOSWheel, true)).then(verify(true))
    .expect(s.phase == Verified and Safety)

  run readingIndividualWheelAtSigningViolatesSafetyTest = aggregateSigned.then(edit(WindowsWheel, Changed))
    .then(signWheel(WindowsWheel, false)).then(edit(WindowsWheel, Original(WindowsWheel)))
    .expect(not(Safety))

  run unsignedMissingFileFailsVerificationTest = allSigned.then(edit(LinuxWheel, Missing))
    .then(verify(true)).expect(s.phase == Failed and Safety)

  run acceptingVisibleFilesAloneViolatesSafetyTest = allSigned.then(edit(LinuxWheel, Missing))
    .then(verify(false)).expect(s.phase == Verified and not(Safety))

  run wheelsWithSwappedDigestsFailTest = allSigned.then(edit(WindowsWheel, Original(LinuxWheel)))
    .then(edit(LinuxWheel, Original(WindowsWheel))).then(verify(true)).expect(s.phase == Failed and Safety)

  run checkingBundleMembershipWithoutNamesViolatesSafetyTest = allSigned.then(edit(WindowsWheel, Original(LinuxWheel)))
    .then(edit(LinuxWheel, Original(WindowsWheel))).then(verify(false)).expect(s.phase == Verified and not(Safety))
}
