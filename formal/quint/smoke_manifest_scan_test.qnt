module SmokeManifestScanTest {
  import SmokeManifestScan.* from "./smoke_manifest_scan"

  run acceptsExactRowAtEofAcrossChunksTest = init.then(splitRowStep)
    .then(splitRowStep).then(splitRowStep).then(splitRowStep).then(splitRowStep).then(splitRowStep)
    .expect(s.phase == Reading and s.scan.prefix == row.length() and not(s.scan.listed) and Safety)
    .then(splitRowStep).expect(s.phase == Accepted and Safety)

  run readsTrailingBytesEvenAfterFindingTheRowTest = init.then(changedTailStep).then(changedTailStep)
    .expect(s.scan.listed and Safety).then(changedTailStep).then(changedTailStep)
    .expect(s.phase == WrongDigest and Safety)

  run longerRowDoesNotMatchTest = init.then(openManifest([5, 6, 7], [5, 6, 7]))
    .then(readChunk(3, true, true)).then(finish(true)).expect(s.phase == MissingRow and Safety)

  run delimiterCannotJoinPiecesOfARowTest = init.then(openManifest([5, 0, 6], [5, 0, 6]))
    .then(readChunk(1, true, true)).then(readChunk(2, true, true)).then(finish(true))
    .expect(s.phase == MissingRow and Safety)

  run wrongDigestTakesPrecedenceOverMissingRowTest = init.then(openManifest([7], [8]))
    .then(readChunk(1, true, true)).then(finish(true)).expect(s.phase == WrongDigest and Safety)

  run readErrorAfterMatchRefusesTest = init.then(changedTailStep).then(changedTailStep)
    .expect(s.scan.listed and Safety).then(failRead).expect(s.phase == ReadError and Safety)

  run resettingPartialMatchViolatesSafetyTest = init.then(resetsPrefixAtBoundaryStep)
    .then(resetsPrefixAtBoundaryStep).then(resetsPrefixAtBoundaryStep).then(resetsPrefixAtBoundaryStep)
    .then(resetsPrefixAtBoundaryStep).then(resetsPrefixAtBoundaryStep).then(resetsPrefixAtBoundaryStep)
    .expect(s.phase == MissingRow and not(Safety))

  run interruptingTheHashAfterAMatchViolatesSafetyTest = init.then(stopsHashingAfterMatchStep)
    .then(stopsHashingAfterMatchStep).then(stopsHashingAfterMatchStep).expect(not(Safety))

  run trustingTheMatchedRowAcrossAChangedTailViolatesSafetyTest = init.then(trustsListedRowStep)
    .then(trustsListedRowStep).then(trustsListedRowStep).then(trustsListedRowStep)
    .expect(s.phase == Accepted and not(Safety))

  run readingTheWholeManifestViolatesTheChunkBoundTest = init.then(changedTailStep)
    .then(readChunk(chunkLimit + 1, true, true)).expect(s.largestRead > chunkLimit and not(Safety))
}
