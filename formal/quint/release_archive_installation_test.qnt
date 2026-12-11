module ReleaseArchiveInstallationTest {
  import ReleaseArchiveInstallation.* from "./release_archive_installation"
  action writeCandidate = claimDraft(true).then(openMember(true)).then(write)
  action approve = writeCandidate.then(openReadback(true)).then(verify(false))
  action install = approve.then(replace)

  run sameSizeEditPreservesPreviousArchiveTest = init.then(begin(Edited, Prior)).then(approve)
    .expect(s.result == VerificationFailed and s.output == Prior and Safety)
    .then(retry).then(install).expect(s.result == Installed and s.output == Approved and Safety)

  run shortZipLeavesDestinationAbsentTest = init.then(begin(Shrinks, Absent)).then(approve)
    .expect(s.result == VerificationFailed and s.output == Absent and Safety)

  run tarCanKeepApprovedPrefixAfterAppendTest = init.then(begin(GrowsInTar, Prior)).then(install)
    .expect(s.result == Installed and s.output == Approved and Safety)

  run closeFailureCannotPublishCandidateTest = init.then(begin(CloseError, Prior)).then(writeCandidate)
    .expect(s.result == WriteFailed and s.output == Prior and Safety)

  run replacementFailureKeepsPreviousTest = init.then(begin(ReplaceError, Prior)).then(install)
    .expect(s.result == ReplaceFailed and s.output == Prior and Safety)

  run fifoSourceIsRejectedTest = init.then(begin(SourceFifo, Prior)).then(claimDraft(true)).then(openMember(true))
    .expect(s.result == WriteFailed and s.output == Prior and Safety)

  run archiveUsesOpenedSourceAfterPathChangesTest = init.then(begin(SwapToFifo, Prior))
    .then(claimDraft(true)).then(openMember(true)).then(substituteOpenedSource).then(write)
    .then(openReadback(true)).then(verify(false)).then(replace)
    .expect(s.result == Installed and s.sourceFifo and Safety)

  run linkedDraftIsRejectedTest = init.then(begin(LinkedDraft, Prior)).then(claimDraft(true))
    .expect(s.result == OccupiedDraft and s.output == Prior and Safety)

  run fifoDraftIsRejectedTest = init.then(begin(ReadbackFifo, Prior)).then(writeCandidate).then(openReadback(true))
    .expect(s.result == VerificationFailed and s.output == Prior and Safety)

  run reopeningTheSourceViolatesSafetyTest = init.then(begin(SwapToFifo, Prior))
    .then(claimDraft(true)).then(openMember(true)).then(substituteOpenedSource).then(reopensSourceStep)
    .expect(s.phase == Waiting and not(Safety))

  run blockingOnFifoSourceViolatesSafetyTest = init.then(begin(SourceFifo, Prior))
    .then(claimDraft(true)).then(openMember(false)).expect(s.phase == Waiting and not(Safety))

  run truncatingLinkedDraftViolatesSafetyTest = init.then(begin(LinkedDraft, Prior)).then(truncatesLinkedDraftStep)
    .expect(s.peerChanged and not(Safety))

  run blockingOnFifoDraftViolatesSafetyTest = init.then(begin(ReadbackFifo, Prior)).then(writeCandidate)
    .then(blockingReadbackStep).expect(s.phase == Waiting and not(Safety))
}
