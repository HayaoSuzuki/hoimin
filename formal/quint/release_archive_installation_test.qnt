module ReleaseArchiveInstallationTest {
  import ReleaseArchiveInstallation.* from "./release_archive_installation"
  action approve = write.then(verify(false))
  action install = approve.then(replace)

  run sameSizeEditPreservesPreviousArchiveTest = init.then(begin(Edited, Prior)).then(approve)
    .expect(s.result == VerificationFailed and s.output == Prior and Safety)
    .then(retry).then(install).expect(s.result == Installed and s.output == Approved and Safety)

  run shortZipLeavesDestinationAbsentTest = init.then(begin(Shrinks, Absent)).then(approve)
    .expect(s.result == VerificationFailed and s.output == Absent and Safety)

  run tarCanKeepApprovedPrefixAfterAppendTest = init.then(begin(GrowsInTar, Prior)).then(install)
    .expect(s.result == Installed and s.output == Approved and Safety)

  run closeFailureCannotPublishCandidateTest = init.then(begin(CloseError, Prior)).then(write)
    .expect(s.result == WriteFailed and s.output == Prior and Safety)

  run replacementFailureKeepsPreviousTest = init.then(begin(ReplaceError, Prior)).then(install)
    .expect(s.result == ReplaceFailed and s.output == Prior and Safety)
}
