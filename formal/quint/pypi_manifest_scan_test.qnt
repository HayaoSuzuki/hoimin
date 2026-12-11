module PyPIManifestScanTest {
  import PyPIManifestScan.* from "./pypi_manifest_scan"

  run carriesCrAcrossReadsAndKeepsOnlyWheelsTest = init.then(splitCRLFStep).then(splitCRLFStep)
    .expect(s.index.afterCr and s.result == Unchecked and Safety)
    .then(splitCRLFStep).then(splitCRLFStep)
    .expect(s.result == Ready(Set({ name: 1, digest: 7 })) and Safety)

  run digestMismatchWinsOverRowsAndEncodingTest = init.then(damagedManifestStep).then(damagedManifestStep)
    .expect(not(s.index.rowsValid) and s.result == Unchecked and Safety)
    .then(damagedManifestStep).then(damagedManifestStep)
    .expect(s.result == WrongDigest and not(s.index.utf8Valid) and Safety)

  run encodingErrorWinsOverAnEarlierBadRowTest = init
    .then(openManifest([Malformed, LF, BadEncoding], Approved([Malformed, LF, BadEncoding])))
    .then(readChunk(2, true, true)).then(readChunk(1, true, true)).then(finish(true, true))
    .expect(s.result == InvalidUtf8 and Safety)

  run nonwheelDuplicateIsRejectedTest = init.then(openManifest([archive, LF, other], Unspecified))
    .then(readChunk(3, true, true)).then(finish(true, true)).expect(s.result == InvalidRows and Safety)

  run interiorEmptyRecordsAreRejectedTest = init
    .then(openManifest([wheel, OtherBreak, LF], Unspecified)).then(readChunk(3, true, true))
    .then(finish(true, true)).expect(s.result == InvalidRows and Safety)

  run treatingCrLfAsTwoBreaksViolatesSafetyTest = init.then(forgetsCRStep).then(forgetsCRStep)
    .then(forgetsCRStep).then(forgetsCRStep).expect(s.result == InvalidRows and not(Safety))

  run acceptingNonwheelDuplicatesViolatesSafetyTest = init.then(ignoresNonwheelDuplicatesStep)
    .then(ignoresNonwheelDuplicatesStep).then(ignoresNonwheelDuplicatesStep)
    .then(ignoresNonwheelDuplicatesStep).expect(s.result == Ready(Set()) and not(Safety))

  run reportingAnErrorBeforeReadingToEofViolatesSafetyTest = init.then(reportsRowBeforeEofStep)
    .then(reportsRowBeforeEofStep).then(reportsRowBeforeEofStep)
    .expect(s.result == InvalidRows and not(Safety))

  run reportingEncodingBeforeDigestViolatesSafetyTest = init.then(reportsUtf8BeforeDigestStep)
    .then(reportsUtf8BeforeDigestStep).then(reportsUtf8BeforeDigestStep)
    .then(reportsUtf8BeforeDigestStep).expect(s.result == InvalidUtf8 and not(Safety))

  run readingTheWholeManifestViolatesTheReadBoundTest = init.then(splitCRLFStep)
    .then(readChunk(chunkLimit + 1, true, true)).expect(not(Safety))
}
