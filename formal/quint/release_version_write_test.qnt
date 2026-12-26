module ReleaseVersionWriteTest {
  import ReleaseVersionWrite.* from "./release_version_write"

  action checkOne = check(false)
  action checkTwo = checkOne.then(checkOne)
  action checkFour = checkTwo.then(checkTwo)
  action checkSix = checkFour.then(checkTwo)
  action writeTwo = write.then(write)
  action writeThree = writeTwo.then(write)
  action writeFour = writeTwo.then(writeTwo)

  run devVersionUsesLanguageSpecificFormsAndLfTest = init.then(begin(DevCrlf)).then(checkSix).then(writeFour)
    .expect(s.result == Updated and s.disk.get(CargoLock).version == CargoDev
      and s.disk.get(PythonLock).version == PythonDev and not(s.disk.get(CargoLock).crlf) and Safety)

  run lateFailedEditLeavesDiskUntouchedTest = init.then(begin(NoFinalMatch)).then(checkSix)
    .expect(s.result == WrongCount and s.checked == 5 and s.disk == s.before and Safety)

  run cacheDoesNotSuppressReadFailureTest = init.then(begin(FailedCachedRead)).then(checkFour)
    .expect(s.result == ReadFailed and s.reads == 4 and s.attempted == 0 and Safety)

  run successfulChangedRereadDoesNotDiscardEarlierEditsTest = init.then(begin(ChangedCachedRead))
    .then(checkSix).then(writeFour).expect(s.result == Updated and Safety)

  run refusingThirdWriteKeepsEarlierFilesTest = init.then(begin(ThirdWriteRefused)).then(checkSix).then(writeThree)
    .expect(s.result == WriteFailed and s.disk.get(CargoManifest).version == StableVersion
      and s.disk.get(PythonManifest).version == StableVersion and s.disk.get(CargoLock).version == Old
      and s.disk.get(PythonLock).version == Old and Safety)

  run retryAfterRefusalRepairsRemainingFilesTest = init.then(begin(ThirdWriteRefused)).then(checkSix).then(writeThree)
    .then(retry).then(checkSix).then(writeFour).expect(s.result == Updated and Safety)

  run retryAfterTruncationFailsPlanningTest = init.then(begin(ThirdWriteTruncated)).then(checkSix).then(writeThree)
    .then(retry).then(checkTwo).then(checkOne).expect(s.result == WrongCount and s.disk == s.before and Safety)

  run retryWithAllRecognizedVersionsCannotRestoreLostMetadataTest = init.then(begin(LastWriteLostTail))
    .then(checkSix).then(writeFour).expect(s.result == WriteFailed)
    .then(retry).then(checkSix).then(writeFour)
    .expect(s.result == Updated and not(s.disk.get(PythonLock).tail) and Safety)

  run lastWriteCanReportFailureWithCompleteVersionsTest = init.then(begin(FullLastWriteError))
    .then(checkSix).then(writeFour)
    .expect(s.result == WriteFailed and allFiles.forall(file => s.disk.get(file).version == StableVersion) and Safety)
}
