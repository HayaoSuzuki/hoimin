module PyPIArchiveReceiptTest {
  import PyPIArchiveReceipt.* from "./pypi_archive_receipt"

  run matchingProducerReceiptWorksWithoutCatalogDigestTest =
    init.then(prepare(true)).then(inspect(Original, Missing)).then(publish(Original, Missing, true))
      .expect(s.publication == Extracted(Original) and Safety)

  run catalogCanHashDifferentArchiveButCannotAuthorizeItTest =
    init.then(prepare(true)).then(inspect(Original, Matches)).then(publish(Different, Matches, true))
      .expect(s.publication == Blocked and Safety)

  run missingProducerReceiptCannotAuthorizeExtractionTest =
    init.then(prepare(false)).then(inspect(Original, Matches))
      .expect(s.inspection == Blocked and Safety)

  run catalogMismatchStillFailsClosedTest =
    init.then(prepare(true)).then(inspect(Original, Matches)).then(publish(Original, Mismatches, true))
      .expect(s.publication == Blocked and Safety)

  run trustingOnlyCatalogCanExposeDifferentBytesTest =
    init.then(prepare(true)).then(inspect(Original, Missing)).then(publish(Different, Missing, false))
      .expect(s.publication == Extracted(Different) and not(Safety))
}
