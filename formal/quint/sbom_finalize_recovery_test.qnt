module SbomFinalizeRecoveryTest {
  import SbomFinalizeRecovery.* from "./sbom_finalize_recovery"

  run refusesLiveClaimAcrossOverlappingAttemptsTest =
    init.then(claim(A, Primary, false)).then(write(A, Primary, false))
      .expect(not(canClaim(B, Primary)))
      .then(claim(B, Secondary, false)).then(write(B, Secondary, true))
      .then(replace(B, Secondary)).then(releaseSlot(B, Secondary, false))
      .expect(and { s.slots.get(Primary).draft == Prefix(A), s.report == Published(B) })

  run rebuildsExitedDraftUnderNewClaimTest =
    init.then(claim(A, Primary, false)).then(write(A, Primary, true))
      .then(releaseSlot(A, Primary, true))
      .expect(and { s.slots.get(Primary).draft == Approved(A), s.report == Prior })
      .then(claim(B, Primary, false))
      .expect(s.slots.get(Primary).draft == Marked)
      .then(write(B, Primary, true)).then(replace(B, Primary)).then(releaseSlot(B, Primary, false))
      .expect(and { s.slots.get(Primary) == free, s.report == Published(B) })

  run keepsPublishedReportWhenCleanupIsInterruptedTest =
    init.then(claim(A, Primary, false)).then(write(A, Primary, true)).then(replace(A, Primary))
      .then(releaseSlot(A, Primary, true)).then(claim(B, Primary, false))
      .expect(and { s.slots.get(Primary).draft == Marked, s.report == Published(A) })
}
