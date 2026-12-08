module SbomAssemblyTest {
  import SbomAssembly.* from "./sbom_assembly"

  action readOne = validateNext.then(sampleNext(false))
  action readTwo = readOne.then(readOne)
  action checkSix = readTwo.then(readTwo).then(readTwo).then(compareLocks)
  action hashTwo = hashNext.then(hashNext)
  action hashSix = hashTwo.then(hashTwo).then(hashTwo)

  run stableReleaseBindsManifestTest = init.then(start(Stable)).then(checkSix).then(hashSix)
    .expect(s.outcome == Accepted and s.claims == Set(Captured) and Binding and Safety)

  run replacedGraphIsHashedWithoutRevalidationTest = init.then(start(GraphReplaced))
    .then(checkSix).then(hashSix).expect(s.outcome == Accepted and not(Binding) and Safety)

  run replacedAssetIsHashedWithoutRevalidationTest = init.then(start(AssetReplaced))
    .then(checkSix).then(hashSix).expect(s.outcome == Accepted and not(Binding) and Safety)

  run malformedConsensusOnlyNeedsEqualityTest = init.then(start(MalformedConsensus))
    .then(checkSix).then(hashSix)
    .expect(s.outcome == Accepted and s.claims == Set(Malformed) and not(Binding) and Safety)

  run differingClaimsRejectBeforeHashingTest = init.then(start(DifferentClaims)).then(checkSix)
    .expect(s.outcome == DifferentLocks and s.hashed == 0 and Safety)

  run badJsonAppearingOnlyAtHashIsAcceptedTest = init.then(start(BadJsonAtHash))
    .then(checkSix).then(hashSix).expect(s.outcome == Accepted and not(Binding) and Safety)

  run lockReadErrorStopsAssemblyTest = init.then(start(MissingAtLockRead))
    .then(readOne).expect(s.outcome == UnreadableLock and s.claims == Set() and s.hashed == 0 and Safety)

  run differentMalformedClaimsRejectTest = init.then(start(DifferentMalformed)).then(checkSix)
    .expect(s.outcome == DifferentLocks and s.claims == Set(Malformed, OtherMalformed) and Safety)

  run verificationAcceptsManifestOfReplacedGraphTest = init.then(startWith(GraphReplaced, VerifyHashed))
    .then(checkSix).then(hashSix).expect(s.outcome == Accepted and not(Binding) and Safety)

  run verificationRejectsManifestOfEarlierGraphTest = init.then(startWith(GraphReplaced, VerifyChecked))
    .then(checkSix).then(hashSix).expect(s.outcome == ManifestMismatch and Safety)

  run emptyAssetAfterSizeProbeIsHashedTest = init.then(start(EmptyAfterProbe))
    .then(checkSix).then(hashSix).expect(s.outcome == Accepted and not(Binding) and Safety)
}
