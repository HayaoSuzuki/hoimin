module SbomLockRecoveryTest {
  import SbomLockRecovery.* from "./sbom_lock_recovery"

  run interruptedSnapshotDoesNotAuthorizeCargoTest =
    init.then(begin).then(save(false)).then(interrupt).then(resume)
      .then(retire).expect(s.live == Original and s.snapshot == Absent and Safety)

  run interruptedRestoreRetriesFromCommittedBytesTest =
    init.then(begin).then(save(true)).then(arm).then(runCargo(Missing, false))
      .then(prepareRestore(false)).then(interrupt)
      .expect(s.live == Missing and s.snapshot == Committed and s.draft == PrefixDraft and Safety)
      .then(resume).then(prepareRestore(true)).then(replaceLock)
      .expect(s.live == Original and s.snapshot == Committed and Safety)
      .then(interrupt).then(resume).then(retire).then(stamp)
      .expect(s.live == Stamped and s.snapshot == Absent and Safety)

  run recoveryDoesNotPublishIncompleteLockTest =
    init.then(begin).then(save(true)).then(arm).then(runCargo(Changed, false))
      .then(truncateLiveLock).expect(not(Safety))
}
