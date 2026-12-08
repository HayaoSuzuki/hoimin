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

  run zipCommitsBytesCopiedBeforeReadFailureTest = init.then(begin(ZipPartialRead)).then(missingThird)
    .expect(s.result == MemberReadFailed and s.sealed and s.entries.length() == 2
      and s.interrupted == InterruptedMember({ member: License, written: 32768, declaredSize: 32768 }) and Safety)

  run tarRetainsHeaderSizeAfterReadFailureTest = init.then(begin(TarPartialRead)).then(missingThird)
    .expect(s.result == MemberReadFailed and not(s.sealed) and s.entries.length() == 2
      and s.interrupted == InterruptedMember({ member: License, written: 32768, declaredSize: 48000 }) and Safety)

  run zipFirstReadFailureLeavesZeroByteEntryTest = init.then(begin(ZipFirstReadError))
    .then(openArchive).then(writeNext).then(finish(false))
    .expect(s.result == MemberReadFailed and s.sealed and s.entries == []
      and s.interrupted == InterruptedMember({ member: Executable, written: 0, declaredSize: 0 }) and Safety)

  run tarFirstReadFailureLeavesHeaderOnlyTest = init.then(begin(TarFirstReadError))
    .then(openArchive).then(writeNext).then(finish(false))
    .expect(s.result == MemberReadFailed and not(s.sealed) and s.entries == []
      and s.interrupted == InterruptedMember({ member: Executable, written: 0, declaredSize: 11 }) and Safety)

  run zipFinalMemberReadFailureFailsThePackageTest = init.then(begin(ZipFinalReadError)).then(complete)
    .expect(s.result == MemberReadFailed and s.sealed and s.entries.length() == 4
      and s.interrupted == InterruptedMember({ member: ZstdLicense, written: 32768, declaredSize: 32768 }) and Safety)

  run zipCloseFaultWinsOverReadFaultTest = init.then(begin(ZipPartialReadWithCloseFault)).then(missingThird)
    .expect(s.result == CloseFailed and s.error == MemberReadFailed and s.sealed and Safety)

  run tarCopyErrorSkipsTarCloseTest = init.then(begin(TarPartialReadWithCloseFault)).then(missingThird)
    .expect(s.result == MemberReadFailed and not(s.sealed) and Safety)

  run gzipCloseFaultWinsOverReadFaultTest = init.then(begin(TarPartialReadWithGzipFault)).then(missingThird)
    .expect(s.result == GzipCloseFailed and s.error == MemberReadFailed and not(s.sealed) and Safety)

  run tarHardLinkNeedsNoPayloadReadTest = init.then(begin(TarHardLinkSkipsRead)).then(complete)
    .expect(s.result == Packaged and s.entries.nth(2).kind == StoredHardLink(Readme) and Safety)

  run zipHardLinkedInputStillReadsPayloadTest = init.then(begin(ZipHardLinkedReadError)).then(missingThird)
    .expect(s.result == MemberReadFailed and s.sealed and s.entries.length() == 2
      and s.interrupted == InterruptedMember({ member: License, written: 0, declaredSize: 0 }) and Safety)

  run zipEarlyEofKeepsShortReadAndContinuesTest = init.then(begin(ZipEarlyEof)).then(complete)
    .expect(s.result == Packaged and s.sealed and s.entries.length() == inventory.length()
      and s.entries.nth(2).kind == ShortFile(32771) and Safety)

  run tarEarlyEofDiscardsShortReadTest = init.then(begin(TarEarlyEof)).then(missingThird)
    .expect(s.result == UnexpectedEof and not(s.sealed) and s.entries.length() == 2
      and s.interrupted == InterruptedMember({ member: License, written: 32768, declaredSize: 48000 }) and Safety)

  run zipEarlyEofBeforeDataStillWritesMemberTest = init.then(begin(ZipFirstReadEof)).then(complete)
    .expect(s.result == Packaged and s.entries.nth(2).kind == ShortFile(0) and Safety)

  run tarDiscardsPartialFinalReadTest = init.then(begin(TarShortFinalRead)).then(missingThird)
    .expect(s.result == UnexpectedEof and not(s.sealed)
      and s.interrupted == InterruptedMember({ member: License, written: 0, declaredSize: 11 }) and Safety)

  run zipCanFailAfterAllPayloadBytesWereWrittenTest = init.then(begin(ZipEofProbeError)).then(missingThird)
    .expect(s.result == MemberReadFailed and s.sealed and s.entries.length() == 2
      and s.interrupted == InterruptedMember({ member: License, written: 32771, declaredSize: 32771 }) and Safety)

  run tarFinishesAfterDeclaredSizeTest = init.then(begin(TarExactSize)).then(complete)
    .expect(s.result == Packaged and s.entries.nth(2).kind == StoredFile and Safety)

  run zipProbesEofForEmptyFileTest = init.then(begin(ZipEmptyEofProbeError)).then(missingThird)
    .expect(s.result == MemberReadFailed and s.sealed
      and s.interrupted == InterruptedMember({ member: License, written: 0, declaredSize: 0 }) and Safety)

  run tarSkipsReadForEmptyFileTest = init.then(begin(TarDeclaredEmpty)).then(complete)
    .expect(s.result == Packaged and s.entries.nth(2).kind == EmptyFile and Safety)

  run gzipCloseErrorMasksUnexpectedEofTest = init.then(begin(TarEarlyEofWithGzipFault)).then(missingThird)
    .expect(s.result == GzipCloseFailed and s.error == UnexpectedEof and not(s.sealed) and Safety)

  run zipShortFileSurvivesLaterErrorTest = init.then(begin(ZipEarlyEofThenMissingMember)).then(complete)
    .expect(s.result == MissingMember and s.sealed and s.entries.nth(2).kind == ShortFile(32771)
      and s.entries.length() == 4 and Safety)

  run zipReadsAppendedBytesTest = init.then(begin(ZipGrowingFile)).then(complete)
    .expect(s.result == Packaged and s.entries.nth(2).kind == GrownFile(65539) and Safety)

  run tarCopiesOnlyTheSampledSizeTest = init.then(begin(TarGrowingFile)).then(complete)
    .expect(s.result == Packaged and s.entries.nth(2).kind == GrownFile(48000) and Safety)

  run zipReadsGrowthFromSampledEmptyFileTest = init.then(begin(ZipGrowingEmpty)).then(complete)
    .expect(s.result == Packaged and s.entries.nth(2).kind == GrownFile(11) and Safety)

  run tarKeepsSampledEmptyFileEmptyTest = init.then(begin(TarGrowingEmpty)).then(complete)
    .expect(s.result == Packaged and s.entries.nth(2).kind == GrownFile(0) and Safety)

  run zipReadsGrownHardLinkedPathsSeparatelyTest = init.then(begin(ZipGrowingAnchor)).then(complete)
    .expect(s.result == Packaged and s.entries.nth(1).kind == GrownFile(32771)
      and s.entries.nth(2).kind == StoredFile and Safety)

  run tarGrowingDataMemberCanAnchorHardLinksTest = init.then(begin(TarGrowingAnchor)).then(complete)
    .expect(s.result == Packaged and s.entries.nth(1).kind == GrownFile(32768)
      and s.entries.nth(2).kind == StoredHardLink(Readme) and Safety)

  run tarLinksToSampledEmptyDataAfterGrowthTest = init.then(begin(TarGrowingEmptyAnchor)).then(complete)
    .expect(s.result == Packaged and s.entries.nth(1).kind == GrownFile(0)
      and s.entries.nth(2).kind == StoredHardLink(Readme) and Safety)

  run zipReadsGrowthWhenOpeningLaterAliasTest = init.then(begin(ZipGrowingAlias)).then(complete)
    .expect(s.result == Packaged and s.entries.nth(1).kind == StoredFile
      and s.entries.nth(2).kind == GrownFile(32771) and Safety)

  run tarGrowthWhenOpeningAliasKeepsEarlierDataReferenceTest = init.then(begin(TarGrowingAlias)).then(complete)
    .expect(s.result == Packaged and s.entries.nth(1).kind == StoredFile
      and s.entries.nth(2).kind == StoredHardLink(Readme) and Safety)

  run tarGrowingExecutableKeepsHeaderModeTest = init.then(begin(TarGrowingExecutable)).then(complete)
    .expect(s.result == Packaged and s.entries.nth(0).kind == GrownFile(32768)
      and s.entries.nth(0).forcedMode and Safety)

  run zipGrowthSurvivesLateCloseFailureTest = init.then(begin(ZipGrowthWithCloseFailure)).then(complete)
    .expect(s.result == CloseFailed and s.sealed and s.entries.nth(2).kind == GrownFile(32771) and Safety)
}
