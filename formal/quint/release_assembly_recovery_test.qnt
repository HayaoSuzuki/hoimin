module ReleaseAssemblyRecoveryTest {
  import ReleaseAssemblyRecovery.* from "./release_assembly_recovery"

  action startChecksum =
    acquire(A).then(reserve(A)).then(prepare(A, Empty, Marked))
      .then(prepare(A, Marked, Partial)).then(prepare(A, Partial, ChecksumDraft))

  run interruptedChecksumStageCanBeReclaimedTest =
    init.then(startChecksum).then(interrupt(A)).then(acquire(B))
      .then(reclaim(B)).then(reclaim(B)).then(reclaim(B)).then(reclaim(B))
      .expect(s.stage == Absent and s.output == Missing and Safety)

  run publicationBeforeExitLeavesOnlyMarkerTest =
    init.then(startChecksum).then(prepare(A, ChecksumDraft, Ready)).then(install(A, false))
      .then(interrupt(A)).then(acquire(B)).then(reclaim(B)).then(reclaim(B))
      .expect(s.stage == Absent and s.output == Installed and Safety)

  run busyDraftCannotBeReclaimedTest =
    init.then(startChecksum).then(interrupt(A)).then(setDraftBusy(true)).then(acquire(B))
      .expect(s.draftBusy and s.stage == ChecksumDraft and Safety)

  run lateContenderCannotBeReplacedTest =
    init.then(startChecksum).then(prepare(A, ChecksumDraft, Ready))
      .then(occupy).then(install(A, false)).expect(s.output == Contender and Safety)

  run replacingEmptyDestinationViolatesSafetyTest =
    init.then(startChecksum).then(prepare(A, ChecksumDraft, Ready))
      .then(occupy).then(install(A, true)).expect(s.output == Installed and not(Safety))
}
