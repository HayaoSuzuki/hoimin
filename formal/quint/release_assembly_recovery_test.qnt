module ReleaseAssemblyRecoveryTest {
  import ReleaseAssemblyRecovery.* from "./release_assembly_recovery"
  import ReleaseAssemblyRecoveryGraph.graph from "./release_assembly_recovery_graph"

  // A row contains a complete state and the indices of its Lean successors.
  pure def matchesLean(i: int, actual: Set[State]): bool =
    actual == graph[i]._2.map(j => graph[j]._1)

  run leanRecoveryGraphTest = init.expect(all {
    s == graph[0]._1,
    graph.indices().map(i => graph[i]._1).size() == graph.length(),
  }).then(graph.length().reps(i =>
    (s' = graph[i]._1).expect(Safety and matchesLean(i, successors(s)))))

  // These variants change a single edge between otherwise valid states.
  run graphDetectsMissingAcquisitionTest = init.expect(
    not(matchesLean(0, successors(s).exclude(Set(acquired(s, B))))))

  run graphDetectsSkippedAcquisitionTest = init.expect(
    not(matchesLean(0, successors(s).union(Set(reserved(acquired(s, A), A))))))

  // Follow every distinct state change that still leaves the goal pending.
  // graph carries complete states and the edges checked by leanRecoveryGraphTest.
  type Goal = ReleaseParent | ReportOutput

  pure def pending(t: State, goal: Goal): bool = match goal {
    | ReleaseParent => t.owner != Free
    | ReportOutput => not(t.draftBusy) and t.stage != Unrecognized and
        not(t.phase.in(Set(Published, DestinationExists)))
  }

  pure def advance(frontier: Set[int], goal: Goal): Set[int] =
    frontier.fold(Set(), (reached, i) => reached.union(graph[i]._2.filter(j => {
      val before = graph[i]._1
      val after = graph[j]._1
      val aborted = before.owner != Free and
        after.phase.in(Set(Idle, CleanupFailed, RecoveryFailed))
      i != j and pending(after, goal) and (goal == ReleaseParent or not(aborted))
    })))

  pure def boundIsTight(goal: Goal): bool = {
    val starts = graph.indices().filter(i => pending(graph[i]._1, goal))
    val afterSixteen = 1.to(16).fold(starts, (frontier, _) => advance(frontier, goal))
    afterSixteen.size() > 0 and advance(afterSixteen, goal).size() == 0
  }

  run parentReleaseBoundTest = init.expect(boundIsTight(ReleaseParent))
  run outputReportBoundTest = init.expect(boundIsTight(ReportOutput))

  // Both loops can repeat indefinitely without violating Safety.
  run stutteringCanKeepTheParentTest =
    init.then(acquire(A)).expect(successors(s).contains(s) and s.owner == Held(A) and Safety)

  run repeatedInterruptionCanPreventPublicationTest =
    init.then(acquire(A)).then(interrupt(A)).expect(s == graph[0]._1 and Safety)

  action startChecksum =
    acquire(A).then(reserve(A)).then(prepare(A, Empty, Marked))
      .then(prepare(A, Marked, Partial)).then(prepare(A, Partial, ChecksumDraft))

  action ready = startChecksum.then(prepare(A, ChecksumDraft, Ready))
  action installed = ready.then(install(A, false))
  action collided = ready.then(occupy).then(install(A, false))

  // Starting from the abandoned checksum, B acquires the lease. In the
  // busy case the first change after acquisition releases the draft lock.
  // The last sixteen changes are common to both worst cases.
  action lateCollision =
    4.reps(_ => reclaim(B)).then(reserve(B))
      .then(prepare(B, Empty, Marked)).then(prepare(B, Marked, Partial))
      .then(prepare(B, Partial, ChecksumDraft)).then(prepare(B, ChecksumDraft, Ready))
      .then(occupy).then(install(B, false)).then(4.reps(_ => reclaim(B)))
      .expect(s.owner == Held(B) and s.phase == Cleaning and s.stage == Absent and Safety)
      .then(finishCleanup(B))

  run leaseReleaseCanTakeSeventeenChangesTest =
    init.then(startChecksum).then(interrupt(A)).then(setDraftBusy(true)).then(acquire(B))
      .then(setDraftBusy(false)).then(lateCollision)
      .expect(s.owner == Free and rejectedAfterCleanup and Safety)

  run lateCollisionCanTakeSeventeenChangesTest =
    init.then(startChecksum).then(interrupt(A))
      .then(acquire(B)).then(lateCollision)
      .expect(s.owner == Free and rejectedAfterCleanup and Safety)

  // Isolate the phase invariants from the history and owner checks.
  action skipReservationChecks = s' = { ...s, phase: Preparing }
  action skipRename = s' = { ...s, phase: Cleaning }
  action leaveDraftAfterRename = s' = { ...s, stage: Ready }

  run preparingWithAnInstalledOutputViolatesSafetyTest =
    init.then(installed).then(interrupt(A)).then(acquire(B))
      .then(skipReservationChecks).expect(not(Safety))

  run preparingWithABusyDraftViolatesSafetyTest =
    init.then(startChecksum).then(interrupt(A)).then(setDraftBusy(true))
      .then(acquire(B)).then(skipReservationChecks).expect(not(Safety))

  run cleaningBeforeRenameViolatesSafetyTest =
    init.then(ready).then(skipRename).expect(not(Safety))

  run retainingAnInstalledDraftViolatesSafetyTest =
    init.then(installed).then(leaveDraftAfterRename).expect(not(Safety))

  run cleanupMustFinishBeforeReportingSuccessTest =
    init.then(installed).then(reclaim(A)).then(reclaim(A)).then(finishCleanup(A))
      .expect(s.phase == Published and s.output == Installed and Safety)

  run failedMarkerUnlinkDoesNotUndoPublicationTest =
    init.then(installed).then(failCleanup(A))
      .expect(failedAfterInstall and s.stage == Marked and Safety)

  run failedRetryDoesNotReportTheOccupiedDestinationTest =
    init.then(installed).then(failCleanup(A)).then(acquire(B)).then(reclaim(B))
      .then(failCleanup(B))
      .expect(s.phase == RecoveryFailed and s.stage == Empty and s.output == Installed and Safety)

  run nextRetryCanReclaimTheEmptyStageTest =
    init.then(installed).then(failCleanup(A)).then(acquire(B)).then(reclaim(B))
      .then(failCleanup(B)).then(acquire(A)).then(reclaim(A)).then(reportOccupied(A, true))
      .expect(rejectedAfterCleanup and s.output == Installed and Safety)

  run cleanupFailureLeavesTheContenderAndUnpublishedDraftTest =
    init.then(collided).then(failCleanup(A))
      .expect(failedAfterCollision and s.stage == Ready and Safety)

  run checkingTheDestinationBeforeRecoveryViolatesSafetyTest =
    init.then(collided).then(failCleanup(A)).then(acquire(B)).then(reportOccupied(B, false))
      .expect(s.phase == DestinationExists and s.stage == Ready and not(Safety))

  run interruptedChecksumStageCanBeReclaimedTest =
    init.then(startChecksum).then(interrupt(A)).then(acquire(B))
      .then(reclaim(B)).then(reclaim(B)).then(reclaim(B)).then(reclaim(B))
      .expect(s.stage == Absent and s.output == Missing and Safety)

  // This is the longest uninterrupted retry in the Lean model.
  run interruptedChecksumNeedsFourteenStepsToPublishTest =
    init.then(startChecksum).then(interrupt(A))
      .then(acquire(B)).then(4.reps(_ => reclaim(B))).then(reserve(B))
      .then(prepare(B, Empty, Marked)).then(prepare(B, Marked, Partial))
      .then(prepare(B, Partial, ChecksumDraft)).then(prepare(B, ChecksumDraft, Ready))
      .then(install(B, false)).then(2.reps(_ => reclaim(B)))
      .expect(s.phase == Cleaning and s.stage == Absent and s.output == Installed and Safety)
      .then(finishCleanup(B)).expect(s.phase == Published and s.owner == Free and Safety)

  run publicationBeforeExitLeavesOnlyMarkerTest =
    init.then(startChecksum).then(prepare(A, ChecksumDraft, Ready)).then(install(A, false))
      .then(interrupt(A)).then(acquire(B)).then(reclaim(B)).then(reclaim(B))
      .expect(s.stage == Absent and s.output == Installed and Safety)

  run busyDraftCannotBeReclaimedTest =
    init.then(startChecksum).then(interrupt(A)).then(setDraftBusy(true)).then(acquire(B))
      .expect(s.draftBusy and s.stage == ChecksumDraft and Safety)

  run lockedDraftRefusalReleasesParentBeforeRetryTest =
    init.then(startChecksum).then(interrupt(A)).then(setDraftBusy(true))
      .then(occupy).then(acquire(B)).then(refuse(B))
      .expect(s.phase == DraftLocked and s.draftBusy and s.owner == Free and
        s.stage == ChecksumDraft and s.output == Contender and Safety)
      .then(acquire(A)).then(refuse(A)).expect(s.phase == DraftLocked and Safety)

  run unrecognizedStageTakesPrecedenceOverDestinationTest =
    init.then(change(withForeignStage(s))).then(occupy).then(acquire(A)).then(refuse(A))
      .then(acquire(B)).then(refuse(B))
      .expect(s.phase == ForeignStage and s.owner == Free and
        s.stage == Unrecognized and s.output == Contender and Safety)

  run releaseBeforeDraftLockCheckAllowsAnotherReservationTest =
    init.then(startChecksum).then(interrupt(A)).then(setDraftBusy(true)).then(acquire(B))
      .then(setDraftBusy(false)).then(reclaim(B)).then(reclaim(B))
      .then(reclaim(B)).then(reclaim(B)).then(reserve(B))
      .expect(s.owner == Held(B) and s.phase == Preparing and s.stage == Empty and Safety)

  run finishedCollisionIsReportedOnlyAfterReclamationTest =
    init.then(collided).then(reclaim(A)).then(reclaim(A)).then(reclaim(A))
      .then(reclaim(A)).then(finishCleanup(A))
      .expect(rejectedAfterCleanup and s.owner == Free and s.output == Contender and Safety)

  run lateContenderCannotBeReplacedTest =
    init.then(startChecksum).then(prepare(A, ChecksumDraft, Ready))
      .then(occupy).then(install(A, false)).expect(s.output == Contender and Safety)

  run replacingEmptyDestinationViolatesSafetyTest =
    init.then(startChecksum).then(prepare(A, ChecksumDraft, Ready))
      .then(occupy).then(install(A, true)).expect(s.output == Installed and not(Safety))
}
