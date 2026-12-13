module WheelLicenseReadTest {
  import WheelLicenseRead.* from "./wheel_license_read"

  run normalizesCrLfAcrossReadsTest = init.then(splitPairStep).then(splitPairStep)
    .expect(s.comparison.pendingCr and s.phase == Reading and Safety)
    .then(splitPairStep).then(splitPairStep).expect(s.phase == Matched and Safety)

  run unpairedCrIsPreservedAtEofTest = init.then(openLicense([65, cr], [65, cr]))
    .then(readChunk(2, true)).then(finish(true, true)).expect(s.phase == Matched and Safety)

  run mismatchWaitsForBadCrcTest = init.then(damagedLicenseStep).then(damagedLicenseStep)
    .expect(not(s.comparison.matched) and s.phase == Reading and Safety)
    .then(damagedLicenseStep).then(damagedLicenseStep).expect(s.phase == BadCrc and Safety)

  run validCrcKeepsTheMismatchTest = init.then(openLicense([65, cr], [65]))
    .then(readChunk(2, true)).then(finish(true, true)).expect(s.phase == Different and Safety)

  run normalizingChunksIndependentlyViolatesSafetyTest = init.then(normalizesChunksIndependentlyStep)
    .then(normalizesChunksIndependentlyStep).then(normalizesChunksIndependentlyStep)
    .then(normalizesChunksIndependentlyStep)
    .expect(s.phase == Different and not(Safety))

  run ignoringFinalCrViolatesSafetyTest = init.then(openLicense([65, cr], [65]))
    .then(readChunk(2, true)).then(finish(true, false)).expect(s.phase == Matched and not(Safety))

  run rejectingBeforeTheCrcViolatesSafetyTest = init.then(rejectsBeforeCheckingCrcStep)
    .then(rejectsBeforeCheckingCrcStep).then(rejectsBeforeCheckingCrcStep)
    .expect(s.phase == Different and not(Safety))

  run readingTheWholeLicenseViolatesTheBoundTest = init.then(splitPairStep)
    .then(readChunk(chunkLimit + 1, true)).expect(not(Safety))
}
