module WheelValidationTest {
  import WheelValidation.* from "./wheel_validation"

  action stepWheel = advance(true)
  action validateOne = stepWheel.then(stepWheel).then(stepWheel).then(stepWheel).then(stepWheel).then(stepWheel)
    .then(stepWheel).then(stepWheel).then(stepWheel).then(stepWheel)

  run acceptedBatchKeepsAllWheelsTest = init.then(begin([good, good, good]))
    .then(validateOne).then(validateOne).then(validateOne)
    .expect(s.phase == ReadyToStage and Safety)

  run duplicateLicenseAndFormattingAreAcceptedTest = init
    .then(begin([wheelFor(DuplicateRequiredLicense), wheelFor(ReorderedSpecifiers), wheelFor(WindowsNewlines)]))
    .then(validateOne).then(validateOne).then(validateOne)
    .expect(s.phase == ReadyToStage and Safety)

  run duplicateUnrelatedMemberIsRejectedTest = init.then(begin([wheelFor(DuplicateExtra), good, good]))
    .then(stepWheel).then(stepWheel).expect(s.failure == AmbiguousMetadata and Safety)

  run firstBadWheelPrecedesLaterDigestTest = init
    .then(begin([good, wheelFor(RepeatedName), wheelFor(CorruptDigest)]))
    .then(validateOne).then(stepWheel).then(stepWheel).then(stepWheel)
    .expect(s.index == 1 and s.failure == WrongField(Name) and Safety)

  run digestFailurePrecedesOwnZipOpenTest = init
    .then(begin([{ ...wheelFor(UnreadableZip), digestOK: false }, good, good]))
    .then(stepWheel).expect(s.index == 0 and s.failure == WrongDigest and Safety)

  run windowsNewlinePolicyKeepsBareCRDistinctTest = init
    .then(begin([wheelFor(BareCarriageReturn), good, good]))
    .then(stepWheel).then(stepWheel).then(stepWheel).then(stepWheel).then(stepWheel).then(stepWheel)
    .then(stepWheel).then(stepWheel)
    .expect(s.index == 0 and s.failure == WrongLicense(Plain) and Safety)

  run archiveDirectoryCanReadWhileMemberFailsTest = init
    .then(begin([wheelFor(UnreadableMetadata), good, good]))
    .then(stepWheel).then(stepWheel).expect(s.failure == UnreadableMetadataMember and Safety)

  run missingLicenseUsesArchiveMemberNamesTest = init.then(begin([wheelFor(MissingFile), good, good]))
    .then(stepWheel).then(stepWheel).then(stepWheel).then(stepWheel).then(stepWheel).then(stepWheel)
    .then(stepWheel).then(stepWheel).expect(s.failure == MissingLicense(Plain) and Safety)
}
