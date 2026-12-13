module PyPIPublishedReadbackTest {
  import PyPIPublishedReadback.* from "./pypi_published_readback"

  action beginRead = openDirectory.then(captureInventory(true))
  action hashFirst = beginRead.then(openMember(1)).then(finishHash(1))
  action hashSecond = openMember(2).then(finishHash(2))

  run stableFilesAreAcceptedTest = init.then(hashFirst).then(hashSecond)
    .then(finishReadback(true)).expect(s.accepted and Safety)

  run editWhileHashingIsRejectedTest = init.then(beginRead).then(openMember(1))
    .then(change(1, Edited, false)).then(finishHash(1))
    .expect(s.phase == Done and s.checked == Set() and not(s.accepted) and Safety)

  run editsBetweenHashesAreRejectedAtFinalCheckTest = init.then(hashFirst)
    .then(change(1, Edited, false)).then(hashSecond).then(finishReadback(true))
    .expect(s.checked == members and not(s.accepted) and Safety)

  run replacingAFileWithIdenticalBytesIsStillRejectedTest = init.then(hashFirst)
    .then(change(1, Replaced, true)).then(hashSecond).then(finishReadback(true))
    .expect(s.live.get(1).digestMatches and not(s.accepted) and Safety)

  run changedEntryBeforeOpeningIsRejectedTest = init.then(beginRead)
    .then(change(2, Replaced, true)).then(openMember(2))
    .expect(s.phase == Done and s.checked == Set() and not(s.accepted) and Safety)

  run stableMetadataDoesNotExcuseWrongDigestTest = init.then(change(1, Edited, false))
    .then(beginRead).then(openMember(1)).then(finishHash(1))
    .expect(allVersionsMatch and s.phase == Done and not(s.accepted) and Safety)

  run cachedChecksumAloneViolatesSafetyTest = init.then(hashFirst)
    .then(change(1, Edited, false)).then(hashSecond).then(finishReadback(false))
    .expect(s.accepted and not(Safety))

  run replacingTheDirectoryBeforeOpenIsRefusedTest = init.then(replacePath)
    .then(openDirectory).expect(s.phase == Done and not(s.accepted) and Safety)

  run replacingThePathAfterOpenDoesNotChangeFilesReadTest = init
    .then(change(1, Edited, false)).then(openDirectory).then(replacePath)
    .then(captureInventory(true)).then(openMember(1)).then(finishHash(1))
    .expect(s.inventory == Published and not(s.accepted) and Safety)

  run readingTheReplacementByNameViolatesSafetyTest = init
    .then(change(1, Edited, false)).then(openDirectory).then(replacePath)
    .then(captureInventory(false)).then(openMember(1)).then(finishHash(1))
    .then(hashSecond).then(finishReadback(true))
    .expect(s.inventory == Replacement and s.accepted and not(Safety))
}
