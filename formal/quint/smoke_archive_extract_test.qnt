module SmokeArchiveExtractTest {
  import SmokeArchiveExtract.* from "./smoke_archive_extract"

  run stagesExactExecutableAndPublishesAtEofTest = init.then(successfulStep)
    .then(successfulStep).then(successfulStep).then(successfulStep).then(successfulStep)
    .expect(s.phase == Staged and s.visible == Absent and s.staged == [4, 3, 2, 1, 0] and Safety)
    .then(successfulStep).expect(s.visible == Executable([4, 3, 2, 1, 0]) and Safety)

  run emptyMemberCannotBePublishedTest = init.then(openMember([], Free, true))
    .then(finishRead).expect(s.phase == Refused and s.visible == Absent and Safety)

  run invalidMemberSetLeavesNoExecutableTest = init.then(openMember([4], Free, false))
    .expect(s.phase == Refused and s.visible == Absent and Safety)

  run corruptMemberDiscardsStagedBytesTest = init.then(corruptMemberStep).then(corruptMemberStep)
    .expect(s.staged == [4, 3] and s.visible == Absent and Safety)
    .then(corruptMemberStep).expect(s.phase == Refused and s.visible == Absent and Safety)

  run writeFailureDiscardsStagedBytesTest = init.then(openMember([4, 3, 2], Free, true))
    .then(readChunk(true, true)).then(readChunk(true, false))
    .expect(s.phase == Refused and s.visible == Absent and Safety)

  run renameFailureLeavesNoExecutableTest = init.then(openMember([4], RenameError, true))
    .then(readChunk(true, true)).then(finishRead).then(publish(true))
    .expect(s.phase == Refused and s.visible == Absent and Safety)

  run preservesOccupiedDestinationTest = init.then(openMember([4], Occupied, true))
    .then(readChunk(true, true)).then(finishRead).then(publish(true))
    .expect(s.phase == Refused and s.visible == Existing and Safety)

  run materializingMemberViolatesReadBoundTest = init.then(readsAllAtOnceStep).then(readsAllAtOnceStep)
    .expect(s.largestRead > chunkLimit and not(Safety))

  run publishingBeforeEofViolatesSafetyTest = init.then(publishesBeforeEofStep)
    .then(publishesBeforeEofStep).then(publishesBeforeEofStep)
    .expect(s.visible == Executable([4, 3]) and not(Safety))
}
