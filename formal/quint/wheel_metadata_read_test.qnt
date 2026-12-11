module WheelMetadataReadTest {
  import WheelMetadataRead.* from "./wheel_metadata_read"

  run plainDescriptionIsCheckedWithoutRetainingItTest = init.then(validDescriptionStep)
    .then(validDescriptionStep).then(validDescriptionStep).then(validDescriptionStep)
    .expect(s.inBody and s.phase == Reading and Safety)
    .then(validDescriptionStep).then(validDescriptionStep).then(validDescriptionStep)
    .expect(s.phase == Accepted and s.headers == [Field(1), Continuation] and Safety)

  run bodyDecodingErrorDoesNotPreventCrcCheckTest = init.then(damagedDescriptionStep)
    .then(damagedDescriptionStep).then(damagedDescriptionStep).then(damagedDescriptionStep)
    .expect(not(s.encodingValid) and s.phase == Reading and Safety)
    .then(damagedDescriptionStep).expect(s.phase == CrcError and Safety)

  run validCrcDoesNotHideBodyDecodingErrorTest = init.then(openMetadata([Field(1), Blank, Description]))
    .then(readRecord(true, false)).then(readRecord(true, false)).then(readRecord(false, false))
    .then(finish(true, true)).expect(s.phase == InvalidUtf8 and Safety)

  run unterminatedHeaderAtEofIsPreservedTest = init.then(openMetadata([Field(1)]))
    .then(readRecord(true, false)).then(finish(true, true))
    .expect(s.phase == Accepted and s.headers == [Field(1)] and Safety)

  run storingBodyViolatesHeaderRetentionTest = init.then(storesDescriptionStep)
    .then(storesDescriptionStep).then(storesDescriptionStep).then(storesDescriptionStep)
    .expect(not(Safety))

  run acceptingWithoutDrainingViolatesSafetyTest = init.then(acceptsBeforeCheckingDescriptionStep)
    .then(acceptsBeforeCheckingDescriptionStep).then(acceptsBeforeCheckingDescriptionStep)
    .then(acceptsBeforeCheckingDescriptionStep).then(acceptsBeforeCheckingDescriptionStep)
    .expect(s.phase == Accepted and not(Safety))

  run decodeBeforeCrcViolatesFailurePrecedenceTest = init.then(decodesBeforeCrcStep)
    .then(decodesBeforeCrcStep).then(decodesBeforeCrcStep).then(decodesBeforeCrcStep)
    .then(decodesBeforeCrcStep).expect(s.phase == InvalidUtf8 and not(Safety))
}
