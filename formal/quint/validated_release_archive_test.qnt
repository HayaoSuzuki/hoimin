module ValidatedReleaseArchiveTest {
  import ValidatedReleaseArchive.* from "./validated_release_archive"

  action smokeAndAttest = receive(ArchiveSmoke, Validated, true)
    .then(receive(LinuxAbi, Validated, true)).then(receive(Attest, Validated, true))

  run sameArchiveReachesAllConsumersTest =
    init.then(prepare(true)).then(smokeAndAttest).then(receive(Publish, Validated, true))
      .expect(succeeded(Publish) and Safety)

  run absentReceiptBlocksSmokeTest =
    init.then(prepare(false)).then(receive(ArchiveSmoke, Validated, true))
      .expect(s.observed.get(ArchiveSmoke) == Rejected and Safety)

  run validManifestCannotAuthorizeDifferentArchiveTest =
    init.then(prepare(true)).then(smokeAndAttest).then(receive(Publish, OtherWithManifest, true))
      .expect(s.observed.get(Publish) == Rejected and Safety)

  run embeddedManifestAloneCanApproveDifferentBytesTest =
    init.then(prepare(true)).then(smokeAndAttest).then(receive(Publish, OtherWithManifest, false))
      .expect(succeeded(Publish) and not(Safety))
}
