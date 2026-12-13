module PyPIIndexFileAccessTest {
  import PyPIIndexFileAccess.* from "./pypi_index_file_access"

  action downloaded = download(Vacant, Approved).then(provenance(true))
  action signedBuild = signature(Build, Regular, Approved, true)
  action signedPublish = signature(Publish, Regular, Approved, true)
  action checkedBuild = signedBuild.then(bundle(Vacant)).then(buildIdentity(true))

  run buildSignatureFirstVerifiesTest = init.then(downloaded).then(checkedBuild)
    .then(signedPublish).expect(s.result == Verified and Safety)

  run publishSignatureFirstVerifiesTest = init.then(downloaded).then(signedPublish)
    .then(checkedBuild).expect(s.result == Verified and Safety)

  run occupiedDownloadPreservesPeerTest = init.then(download(Linked, Approved))
    .expect(s.result == Occupied and Safety)

  run occupiedBundlePreservesPeerTest = init.then(downloaded).then(signedBuild)
    .then(bundle(Linked)).expect(s.result == Occupied and Safety)

  run fileErrorsCannotEnterPropagationRetryTest = init.then(downloaded)
    .then(signature(Build, Fifo, Approved, true))
    .expect(s.result == NonRegular and s.retries == 0 and Safety)
    .then(retry404.fail())

  run successfulBuildCannotAuthenticateReplacementBytesTest = init.then(downloaded)
    .then(checkedBuild).then(signature(Publish, Regular, Replacement, true))
    .expect(s.result == Mismatch and Safety)

  run bundleIsRequiredEvenWhenPublishSignatureComesFirstTest = init.then(downloaded)
    .then(signedPublish).then(signedBuild).then(bundle(Linked))
    .expect(s.result == Occupied and not(s.identityChecked) and Safety)

  run signatureCheckDoesNotReplaceBuildIdentityTest = init.then(downloaded)
    .then(signedPublish).then(signedBuild).then(bundle(Vacant)).then(buildIdentity(false))
    .expect(s.result == InvalidProof and s.signatures == required and Safety)

  run propagationRetryReopensFilesButKeepsApprovedBytesTest = init
    .then(download(Vacant, Approved)).then(retry404)
    .then(download(Vacant, Replacement))
    .expect(s.result == Mismatch and s.retries == 1 and Safety)

  run truncatingAnOccupiedDownloadViolatesSafetyTest = init
    .then(downloadWithPolicy(Linked, Approved, false)).expect(s.peerChanged and not(Safety))

  run truncatingAnOccupiedBuildBundleViolatesSafetyTest = init
    .then(downloaded).then(signedBuild).then(bundleWithPolicy(Linked, false))
    .expect(s.peerChanged and not(Safety))
}
