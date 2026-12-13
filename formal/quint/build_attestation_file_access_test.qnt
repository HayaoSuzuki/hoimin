module BuildAttestationFileAccessTest {
  import BuildAttestationFileAccess.* from "./build_attestation_file_access"

  action setup = startStaging.then(useFile(Download, Regular))
    .then(useFile(SelectedBundle, Vacant)).then(useFile(VerifiedWheel, Regular))
  action toDraft = setup.then(authenticate(true))
    .then(useFile(Sidecar, Vacant)).then(useFile(CopySource, Regular))
  action copyOk = toDraft.then(useFile(DraftName, Vacant))
    .then(setAttributes(false, true)).then(useFile(DraftDigest, Regular)).then(compareDigests(true))
  action staged = copyOk.then(useFile(DraftInventory, Regular)).then(publish)
  action upload = staged.then(startUploadCheck)

  run occupiedBundlePreservesPeerTest = init.then(startStaging)
    .then(useFile(Download, Regular)).then(useFile(SelectedBundle, Linked))
    .expect(not(s.accepted) and not(s.retained) and s.output == Absent and Safety)

  run stageAuthenticatesBeforeCopyTest = init.then(setup).then(authenticate(false))
    .expect(s.phase == Done and not(s.verified) and s.output == Absent and Safety)

  run linkedDraftRequiresExplicitRemovalTest = init.then(copyOk)
    .then(useFile(DraftInventory, Linked))
    .expect(s.retained and s.output == Absent and not(s.accepted) and Safety)
    .then(startStaging)
    .expect(s.phase == Done and s.retained and s.output == Absent and Safety)
    .then(removeForeign).then(staged)
    .expect(s.output == Approved and s.accepted and Safety)

  run changedDigestRefusesCommitTest = init.then(toDraft).then(useFile(DraftName, Vacant))
    .then(setAttributes(false, true)).then(useFile(DraftDigest, Regular)).then(compareDigests(false))
    .expect(s.phase == Done and s.output == Absent and not(s.accepted) and Safety)

  run uploadFifoRefusesWithoutChangingOutputTest = init.then(upload)
    .then(useFile(UploadSidecar, Regular)).then(useFile(UploadWheel, Fifo))
    .expect(s.phase == Done and s.output == Approved and not(s.accepted) and Safety)

  run uploadChecksSignatureAfterOpeningBundleTest = init.then(upload)
    .then(useFile(UploadSidecar, Regular)).then(useFile(UploadWheel, Regular))
    .then(useFile(UploadBundle, Vacant))
    .expect(not(s.accepted) and s.output == Approved and Safety)
    .then(authenticate(true))
    .expect(s.accepted and s.output == Approved and Safety)

  run priorOutputIsRetainedTest = init.then(occupiedOutput).then(startStaging)
    .expect(s.phase == Done and s.output == Existing and not(s.accepted) and Safety)

  run truncatingAnOccupiedBundleViolatesSafetyTest = init.then(startStaging)
    .then(useFile(Download, Regular))
    .then(useFileWithPolicy(SelectedBundle, Linked, true, false, true, true))
    .expect(s.peerChanged and not(Safety))

  run skippingTheDraftLinkCheckViolatesSafetyTest = init.then(copyOk)
    .then(useFileWithPolicy(DraftInventory, Linked, true, true, false, true))
    .then(publish).expect(s.output == Approved and not(Safety))

  run discardingAForeignDraftViolatesSafetyTest = init.then(toDraft)
    .then(useFileWithPolicy(DraftName, Linked, true, true, true, false))
    .expect(not(s.retained) and s.foreignPresent and not(Safety))

  run descriptorAttributesAndInventoryProtectRelinkedPathTest = init.then(toDraft)
    .then(useFile(DraftName, Vacant)).then(setAttributes(true, true))
    .then(useFile(DraftDigest, Regular)).then(compareDigests(true))
    .then(useFile(DraftInventory, Regular))
    .expect(not(s.peerChanged) and s.retained and s.output == Absent and Safety)

  run pathBasedAttributesViolateSafetyBeforeReadbackTest = init.then(toDraft)
    .then(useFile(DraftName, Vacant)).then(setAttributes(true, false))
    .expect(s.peerChanged and not(Safety))
}
