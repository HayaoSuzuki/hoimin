module ReleaseVersionIdentityTest {
  import ReleaseVersionIdentity.* from "./release_version_identity"

  action writeOne = write(false)
  action writeTwo = writeOne.then(writeOne)
  action writeFour = writeTwo.then(writeTwo)

  run independentPathsKeepTheirOwnDraftsTest = init.then(start(Independent)).then(writeFour)
    .expect(s.result == Updated and visible(CargoManifest) == DraftFrom(CargoManifest)
      and visible(PythonLock) == DraftFrom(PythonLock) and Safety)

  run sharedPathsKeepTheLastDraftTest = init.then(start(SharedSuccess)).then(writeFour)
    .expect(s.result == Updated and visible(CargoManifest) == DraftFrom(PythonLock)
      and visible(PythonLock) == DraftFrom(PythonLock) and Safety)

  run earlyWriteUpdatesAnAliasBeforeItsTurnTest = init.then(start(SharedEarlyRefusal)).then(writeTwo)
    .expect(s.result == WriteFailed and s.attempted == 2
      and visible(PythonLock) == DraftFrom(CargoManifest) and Safety)

  run refusedFinalWriteRetainsEarlierDraftTest = init.then(start(SharedLateRefusal)).then(writeFour)
    .expect(s.result == WriteFailed and visible(PythonLock) == DraftFrom(CargoManifest) and Safety)

  run lateTruncationEmptiesBothNamesTest = init.then(start(SharedTruncate)).then(writeFour)
    .expect(s.result == WriteFailed and visible(CargoManifest) == Empty and visible(PythonLock) == Empty and Safety)

  run fullWriteCanReplaceSharedBytesAndReportErrorTest = init.then(start(SharedFullWriteError)).then(writeFour)
    .expect(s.result == WriteFailed and visible(CargoLock) == DraftFrom(PythonLock) and Safety)

  run threeNamesShowTheLastDraftTest = init.then(start(ThreeNames)).then(writeFour)
    .expect(s.result == Updated and visible(CargoManifest) == DraftFrom(PythonLock)
      and visible(PythonManifest) == DraftFrom(PythonLock) and Safety)
}
