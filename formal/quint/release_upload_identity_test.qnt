module ReleaseUploadIdentityTest {
  import ReleaseUploadIdentity.* from "./release_upload_identity"

  run fixedIdDoesNotWriteReplacementTest = init.then(plan).then(reassign(false)).then(upload(false))
    .expect(s.addressed == Original and s.wrote == Unavailable and Safety)

  run originalStillReceivesUploadWhenTagMovesTest = init.then(plan).then(reassign(true)).then(upload(false))
    .expect(s.wrote == Original and Safety)

  run uploadDoesNotNeedTagLookupAfterPlanningTest = init.then(plan).then(loseTag).then(upload(false))
    .expect(s.wrote == Original and Safety)

  run tagLookupCanWriteToReplacementTest = init.then(plan).then(reassign(false)).then(upload(true))
    .expect(s.wrote == Replacement and not(Safety))
}
