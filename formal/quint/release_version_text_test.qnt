module ReleaseVersionTextTest {
  import ReleaseVersionText.* from "./release_version_text"

  run mixedLayoutCanBeStampedWithDifferentVersionsTest = init
    .then(mixedLayoutStep).then(mixedLayoutStep).then(mixedLayoutStep).then(mixedLayoutStep)
    .expect(s.disk.version == Dev and s.disk.endings == [Crlf, Lf, EndOfFile] and Safety)
    .then(mixedLayoutStep).then(mixedLayoutStep).then(mixedLayoutStep)
    .expect(s.disk.version == Stable and s.disk.endings == [Crlf, Lf, EndOfFile] and Safety)

  run interruptedStagingLeavesLayoutAvailableForRetryTest = init
    .then(interruptedStep).then(interruptedStep).then(interruptedStep).then(interruptedStep)
    .expect(s.disk == s.original and s.phase == Idle and Safety)
    .then(interruptedStep).then(interruptedStep).then(interruptedStep)
    .expect(s.disk.version == Stable and s.disk.endings == [Crlf, Lf, EndOfFile] and Safety)

  run aNormalizedReadLosesCrlfBeforeInstallationTest = init
    .then(normalizesCrlfStep).then(normalizesCrlfStep).then(normalizesCrlfStep)
    .expect(s.disk == s.original and s.draft.endings == [Lf, Lf, EndOfFile] and not(Safety))
    .then(normalizesCrlfStep)
    .expect(s.disk.endings == [Lf, Lf, EndOfFile] and not(Safety))
}
