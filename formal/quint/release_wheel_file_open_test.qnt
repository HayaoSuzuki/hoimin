module ReleaseWheelFileOpenTest {
  import ReleaseWheelFileOpen.* from "./release_wheel_file_open"

  run fifoReplacingSourceBeforeFingerprintTest = init.then(replaceSource(SourceFifo)).then(openSource(true))
    .expect(s.result == NonRegular and Safety)

  run fifoReplacingSourceBeforeCopyTest = init.then(copyFifoStep).then(copyFifoStep).then(copyFifoStep)
    .expect(s.result == NonRegular and Safety)

  run fifoReplacingSourceAfterOpenDoesNotChangeCopiedBytesTest = init.then(openSource(true))
    .then(openSource(true)).then(claimDraft(true)).then(replaceSource(SourceFifo)).then(copyToDraft)
    .then(readback(true)).expect(s.result == Installed and s.published == wheel and Safety)

  run changedFileBeforeCopyKeepsPriorWheelTest = init.then(openSource(true)).then(replaceSource(Regular([5, 3])))
    .then(openSource(true)).then(claimDraft(true)).then(copyToDraft).then(readback(true))
    .expect(s.result == Changed and Safety)

  run occupiedDraftIsRefusedTest = init.then(occupiedDraftStep).then(occupiedDraftStep)
    .then(occupiedDraftStep).then(occupiedDraftStep).expect(s.result == OccupiedDraft and Safety)

  run fifoReplacingDraftIsRefusedTest = init.then(readbackFifoStep).then(readbackFifoStep)
    .then(readbackFifoStep).then(readbackFifoStep).then(readbackFifoStep).then(readbackFifoStep)
    .expect(s.result == NonRegular and Safety)

  run blockingCopySourceViolatesSafetyTest = init.then(blocksOpeningCopySourceStep)
    .then(blocksOpeningCopySourceStep).then(blocksOpeningCopySourceStep)
    .expect(s.phase == Waiting and not(Safety))

  run blockingReadbackViolatesSafetyTest = init.then(openSource(true)).then(openSource(true))
    .then(claimDraft(true)).then(copyToDraft).then(replaceDraft(DraftFifo)).then(readback(false))
    .expect(s.phase == Waiting and not(Safety))

  run overwritingLinkedDraftViolatesSafetyTest = init.then(overwritesLinkedDraftStep)
    .then(overwritesLinkedDraftStep).then(overwritesLinkedDraftStep).then(overwritesLinkedDraftStep)
    .then(overwritesLinkedDraftStep).expect(s.peer == wheel and not(Safety))
}
