module ReleaseChecksumReadbackTest {
  import ReleaseChecksumReadback.* from "./release_checksum_readback"

  run rejectsReplacementFifoWithoutReadingTest = init.then(fifoReplacementStep)
    .then(fifoReplacementStep).then(fifoReplacementStep).then(fifoReplacementStep)
    .expect(s.phase == Mismatch and s.opened == Fifo and s.requested == 0 and Safety)

  run rejectsExtraBytesAfterExpectedPrefixTest = init.then(oversizedStep)
    .then(oversizedStep).then(oversizedStep).then(oversizedStep)
    .expect(s.phase == Mismatch and s.requested == manifest.length() + 1 and Safety)

  run comparesOpenedCandidateWhenPathChangesTest = init.then(replacementAfterOpenStep)
    .then(replacementAfterOpenStep).then(replacementAfterOpenStep).then(replacementAfterOpenStep)
    .expect(s.phase == Equal and s.path == Regular(extended) and Safety)

  run rejectsTruncatedManifestTest = init.then(start(manifest, Regular([4]), true)).then(preflight)
    .then(openFile(true)).then(readFile(manifest.length() + 1, s.opened))
    .expect(s.phase == Mismatch and Safety)

  run skipsOpenWhenInitialPathIsDirectoryTest = init.then(start(manifest, Directory, true)).then(preflight)
    .expect(s.phase == Mismatch and s.opened == Missing and s.requested == 0 and Safety)

  run reportsOpenFailureWhenPreflightPassedTest = init.then(start(manifest, Regular(manifest), true))
    .then(preflight).then(replacePath(Missing)).then(openFile(true))
    .expect(s.phase == OpenFailed and s.requested == 0 and Safety)

  run blockingOpenViolatesSafetyTest = init.then(blockingOpenStep)
    .then(blockingOpenStep).then(blockingOpenStep).then(blockingOpenStep)
    .expect(s.phase == Waiting and not(Safety))

  run acceptingThePrefixViolatesSafetyTest = init.then(trustsExactPrefixStep)
    .then(trustsExactPrefixStep).then(trustsExactPrefixStep).then(trustsExactPrefixStep)
    .expect(s.phase == Equal and not(Safety))

  run readingWholeManifestViolatesSafetyTest = init.then(unboundedReadStep)
    .then(unboundedReadStep).then(unboundedReadStep).then(unboundedReadStep)
    .expect(s.phase == Mismatch and not(Safety))

  run reopeningThePathViolatesSafetyTest = init.then(readsReplacementStep).then(readsReplacementStep)
    .then(readsReplacementStep).then(readsReplacementStep).expect(s.phase == Mismatch and not(Safety))
}
