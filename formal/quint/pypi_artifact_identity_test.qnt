module PyPIArtifactIdentityTest {
  import PyPIArtifactIdentity.* from "./pypi_artifact_identity"

  run publishesTheInspectedBundleTest =
    init.then(prepare(true)).then(inspect).then(publish(false))
      .expect(s.inspection == PreparedArtifact and s.upload == PreparedArtifact and Safety)

  run sameNameReplacementFailsClosedTest =
    init.then(prepare(true)).then(inspect).then(replaceArtifact).then(publish(false))
      .expect(s.inspection == PreparedArtifact and s.upload == Blocked and Safety)

  run missingReceiptCannotDownloadFromTheRunTest =
    init.then(prepare(false)).then(inspect).then(publish(false))
      .expect(s.inspection == Blocked and s.upload == Blocked and Safety)

  run nameLookupCanPublishDifferentArtifactTest =
    init.then(prepare(true)).then(inspect).then(replaceArtifact).then(publish(true))
      .expect(s.upload == DifferentArtifact and not(Safety))
}
