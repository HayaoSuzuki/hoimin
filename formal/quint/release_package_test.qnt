module ReleasePackageTest {
  import ReleasePackage.* from "./release_package"

  action writeTwo = writeNext.then(writeNext)
  action writeFive = writeTwo.then(writeTwo).then(writeNext)
  action complete = openArchive.then(writeFive).then(finish(false))
  action missingThird = openArchive.then(writeTwo).then(writeNext).then(finish(false))

  run zipHasOrderedInventoryAndPreservesExecutableModeTest = init.then(begin(CanonicalZip)).then(complete)
    .expect(s.result == Packaged and s.entries.length() == inventory.length()
      and not(s.entries.nth(0).forcedMode) and Safety)

  run tarHasOrderedInventoryAndForcesExecutableModeTest = init.then(begin(CanonicalLinux)).then(complete)
    .expect(s.result == Packaged and s.entries.length() == inventory.length()
      and s.entries.nth(0).forcedMode and Safety)

  run earlyVersionFailurePreservesOutputTest = init.then(begin(BadVersion)).then(openArchive)
    .expect(s.result == InvalidVersion and outputIsPrevious and Safety)

  run zipMemberFailureLeavesSealedPrefixTest = init.then(begin(MissingZipLicense)).then(missingThird)
    .expect(s.result == MissingMember and s.entries.length() == 2 and s.sealed and Safety)

  run tarMemberFailureLeavesUnsealedPrefixTest = init.then(begin(MissingTarLicense)).then(missingThird)
    .expect(s.result == MissingMember and s.entries.length() == 2 and not(s.sealed) and Safety)

  run zipAddsDirectoryEntryTest = init.then(begin(ZipDirectory)).then(complete)
    .expect(s.result == Packaged and s.entries.nth(2).kind == StoredDirectory and Safety)

  run tarDirectoryMemberFailsBeforeAppendTest = init.then(begin(TarDirectory)).then(missingThird)
    .expect(s.result == DirectoryMember and s.entries.length() == 2 and Safety)

  run tarLateCloseFailureLeavesCompleteBytesTest = init.then(begin(TarCloseFailure)).then(complete)
    .expect(s.result == CloseFailed and s.entries.length() == inventory.length() and s.sealed and Safety)

  run zipCloseErrorReplacesBodyErrorTest = init.then(begin(ZipBodyFailureWithCloseFault)).then(missingThird)
    .expect(s.error == MissingMember and s.result == CloseFailed and s.sealed and Safety)

  run tarBodyErrorSkipsNormalCloseTest = init.then(begin(TarBodyFailureWithCloseFault)).then(missingThird)
    .expect(s.error == MissingMember and s.result == MissingMember and not(s.sealed) and Safety)

  run gzipExitErrorCanReplaceTarMemberErrorTest = init.then(begin(TarGzipExitFailure)).then(missingThird)
    .expect(s.error == MissingMember and s.result == GzipCloseFailed and not(s.sealed) and Safety)

  run zipLinkToEmptyFileStoresEmptyBytesTest = init.then(begin(ZipEmptyLink)).then(complete)
    .expect(s.result == Packaged and s.entries.nth(2).kind == EmptyFile and Safety)

  run tarHardLinksReferToFirstRegularMemberTest = init.then(begin(TarHardLinkedLicenses)).then(complete)
    .expect(s.result == Packaged and s.entries.nth(1).kind == StoredFile
      and s.entries.nth(2).kind == StoredHardLink(Readme)
      and s.entries.nth(3).kind == StoredHardLink(Readme) and Safety)

  run zipHardLinkedInputsRemainRegularMembersTest = init.then(begin(ZipHardLinkedLicenses)).then(complete)
    .expect(s.result == Packaged and s.entries.nth(2).kind == StoredFile
      and s.entries.nth(3).kind == StoredFile and Safety)

  run emptyTarDataMemberCanAnchorHardLinksTest = init.then(begin(TarHardLinkedEmpty)).then(complete)
    .expect(s.result == Packaged and s.entries.nth(1).kind == EmptyFile
      and s.entries.nth(2).kind == StoredHardLink(Readme) and Safety)

  run tarHardLinkSurvivesInFailedPrefixTest = init.then(begin(TarHardLinkInFailedPrefix)).then(complete)
    .expect(s.result == MissingMember and not(s.sealed) and s.entries.nth(2).kind == StoredHardLink(Readme) and Safety)
}
