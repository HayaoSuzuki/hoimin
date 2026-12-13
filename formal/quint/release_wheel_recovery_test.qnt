module ReleaseWheelRecoveryTest {
  import ReleaseWheelRecovery.* from "./release_wheel_recovery"

  run droppingWheelReclaimsPartialDraftTest =
    init.then(begin).then(startCopy).then(interrupt)
      .expect(and { not(inventoryClean), s.published == Prior })
      .then(retry(false, true)).expect(and { inventoryClean, s.published == Prior })

  run retryCopiesNewBytesAfterFullDraftTest =
    init.then(begin).then(startCopy).then(finishCopy).then(interrupt)
      .expect(and { s.stage == CompleteDraft, s.published == Prior })
      .then(retry(true, true)).then(startCopy).then(finishCopy).then(replace).then(clean)
      .expect(and { inventoryClean, s.published == Rebuilt })

  run droppingInstalledWheelPreservesPublishedBytesTest =
    init.then(begin).then(startCopy).then(finishCopy).then(replace).then(interrupt)
      .expect(and { s.stage == Marked, s.published == First })
      .then(retry(false, true)).expect(and { inventoryClean, s.published == First })
}
