module ReleaseChecksumTest {
  import ReleaseChecksum.* from "./release_checksum"

  action readRow = nextRow(false)
  action readFour = readRow.then(readRow).then(readRow).then(readRow)
  action finish = endRows.then(checkWheels)

  run canonicalManifestPassesBothGatesTest = init.then(begin(canonical, baselineWheels))
    .then(readFour).then(finish).expect(s.githubAccepted and s.pypi == Accepted and Safety)

  run crlfManifestPassesWheelGateTest = init.then(begin(manifestFor(Reencoded), baselineWheels))
    .then(readFour).then(finish).expect(not(s.githubAccepted) and s.pypi == Accepted and Safety)

  run extraNonwheelRowPassesWheelGateTest = init.then(begin(manifestFor(ExtraNonwheel), baselineWheels))
    .then(readFour).then(readRow).then(finish)
    .expect(not(s.githubAccepted) and s.pypi == Accepted and Safety)

  run duplicateArchiveRejectsBeforeComparingWheelsTest = init.then(begin(manifestFor(DuplicateNonwheel), badWheels))
    .then(readFour).then(readRow).expect(s.pypi == InvalidRows and Safety)

  run malformedRowRejectsEvenWithAllWheelDigestsPresentTest = init.then(begin(manifestFor(MalformedNonwheel), baselineWheels))
    .then(readFour).then(readRow).expect(s.pypi == InvalidRows and Safety)

  run extraWheelRejectsBeforeComparingDigestsTest = init.then(begin(manifestFor(ExtraWheel), badWheels))
    .then(readFour).then(readRow).then(finish).expect(s.pypi == WrongInventory and Safety)

  run validInventoryCanStillHaveWrongWheelDigestTest = init.then(begin(canonical, badWheels))
    .then(readFour).then(finish).expect(s.githubAccepted and s.pypi == WrongDigest and Safety)

  run undecodableManifestRejectsTest = init.then(begin(Undecodable, baselineWheels))
    .expect(not(s.githubAccepted) and s.pypi == Unreadable and Safety)
}
