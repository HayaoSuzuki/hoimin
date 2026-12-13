module SbomAssemblyTest {
  import SbomAssembly.* from "./sbom_assembly"

  action readOne = validateNext.then(sampleNext(true))
  action readTwo = readOne.then(readOne)
  action checkSix = readTwo.then(readTwo).then(readTwo).then(compareLocks)
  action hashTwo = hashNext(true).then(hashNext(true))
  action hashSix = hashTwo.then(hashTwo).then(hashTwo)

  run stableReleaseBindsManifestTest = init.then(start(Stable)).then(checkSix).then(hashSix)
    .expect(s.outcome == Accepted and s.claims == Set(Captured) and Safety)

  run replacedGraphIsRejectedTest = init.then(start(GraphReplaced)).then(checkSix).then(hashSix)
    .expect(s.outcome == ChangedAfterValidation and Safety)

  run replacedAssetIsRejectedTest = init.then(start(AssetReplaced)).then(checkSix).then(hashSix)
    .expect(s.outcome == ChangedAfterValidation and Safety)

  run lockConsensusUsesValidatedClaimsTest = init.then(start(MalformedConsensus)).then(checkSix).then(hashSix)
    .expect(s.outcome == Accepted and s.claims == Set(Captured) and Safety)

  run differentValidatedClaimsRejectBeforeHashingTest = init.then(start(DisagreeAtValidation)).then(checkSix)
    .expect(s.outcome == DifferentLocks and s.hashed == 0 and Safety)

  run invalidJsonAppearingOnlyAtHashIsRejectedTest = init.then(start(BadJsonAtHash)).then(checkSix).then(hashSix)
    .expect(s.outcome == ChangedAfterValidation and Safety)

  run noSeparateLockReadTest = init.then(start(MissingAtLockRead)).then(checkSix).then(hashSix)
    .expect(s.outcome == Accepted and s.claims == Set(Captured) and Safety)

  run verificationRejectsManifestOfReplacedGraphTest = init.then(startWith(GraphReplaced, VerifyHashed))
    .then(checkSix).then(hashSix).expect(s.outcome == ChangedAfterValidation and Safety)

  run originalManifestStillRequiresStableInputsTest = init.then(startWith(GraphReplaced, VerifyChecked))
    .then(checkSix).then(hashSix).expect(s.outcome == ChangedAfterValidation and Safety)

  run emptyAssetAfterSizeProbeIsRejectedTest = init.then(start(EmptyAfterProbe)).then(checkSix).then(hashNext(true))
    .expect(s.outcome == UnreadableHash and Safety)

  run fifoReportFailsValidationTest = init.then(start(FifoAtReportRead)).then(validateNext)
    .expect(s.outcome == InvalidReport and s.hashed == 0 and Safety)

  run fifoCompanionFailsValidationTest = init.then(start(FifoAtAssetValidation)).then(validateNext)
    .expect(s.outcome == InvalidReport and s.hashed == 0 and Safety)

  run fifoReplacingReportAfterSizeProbeFailsHashTest = init.then(start(ReportFifoAfterProbe))
    .then(checkSix).then(hashNext(true)).expect(s.outcome == UnreadableHash and s.hashed == 0 and Safety)

  run fifoReplacingAssetAfterSizeProbeFailsHashTest = init.then(start(AssetFifoAfterProbe))
    .then(checkSix).then(hashNext(true)).expect(s.outcome == UnreadableHash and s.hashed == 0 and Safety)

  run blockingValidationViolatesSafetyTest = init.then(start(FifoAtReportRead)).then(validateWithOpen(false))
    .expect(s.outcome == WaitingForWriter and not(Safety))

  run blockingHashOpenViolatesSafetyTest = init.then(start(AssetFifoAfterProbe)).then(checkSix)
    .then(blocksOnReplacementFifoStep).expect(s.outcome == WaitingForWriter and not(Safety))
}
