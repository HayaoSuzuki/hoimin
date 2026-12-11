module ReleaseManifestHandoffTest {
  import ReleaseManifestHandoff.* from "./release_manifest_handoff"

  action assembled = init.then(assemble(Approved, true))
  action uploaded = assembled.then(upload)
  action unpacked = uploaded.then(unpack(Coherent(Approved)))

  run approvedArchiveAndManifestReachConsumerTest = unpacked.then(consume(true))
    .expect(s.phase == Accepted and Safety)

  run failedInstallCannotIssueAReceiptTest = init.then(assemble(Approved, false))
    .expect(s.phase == Failed and s.receipt == MissingReceipt and Safety)
    .then(upload.fail())

  run replacementAfterUnpackingFailsManifestCheckTest = unpacked.then(replaceStaged(Coherent(Replacement)))
    .then(consume(true)).expect(s.phase == Failed and Safety)

  run validZipReceiptForChangedFilesDoesNotOverrideManifestTest = assembled.then(replaceStaged(Coherent(Replacement)))
    .then(upload).then(unpack(Coherent(Replacement))).then(consume(true))
    .expect(s.downloaded == s.zipReceipt and s.phase == Failed and Safety)

  run selfConsistentReplacementWithoutReceiptCheckViolatesSafetyTest = unpacked
    .then(replaceStaged(Coherent(Replacement))).then(consume(false))
    .expect(s.phase == Accepted and not(Safety))

  run missingManifestReceiptFailsTest = unpacked.then(loseReceipt(MissingReceipt)).then(consume(true))
    .expect(s.phase == Failed and Safety)

  run malformedManifestReceiptFailsTest = unpacked.then(loseReceipt(MalformedReceipt)).then(consume(true))
    .expect(s.phase == Failed and Safety)

  run staleChecksumsFailTest = unpacked.then(replaceStaged(StaleManifest)).then(consume(true))
    .expect(s.phase == Failed and Safety)

  run wrongZipFailsEvenWithMatchingLocalManifestTest = uploaded.then(unpack(Coherent(Replacement)))
    .expect(s.phase == Failed and Safety).then(consume(true).fail())
}
