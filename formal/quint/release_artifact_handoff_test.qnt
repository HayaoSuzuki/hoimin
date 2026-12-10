module ReleaseArtifactHandoffTest {
  import ReleaseArtifactHandoff.* from "./release_artifact_handoff"

  action buildBoth = build(1, Accepted).then(build(2, Accepted))
  action validateAndConsume = validateBuilds(Accepted).then(consume)

  run allJobsUseSelectedArtifactsTest = init.then(buildBoth).then(validateAndConsume)
    .expect(s.assembled == Set(11, 12) and s.downloaded == 13 and Safety)

  run partialRerunRetainsEarlierBuilderOutputTest = init
    .then(build(1, Accepted)).then(build(2, StoredWithoutReply)).then(beginNextAttempt)
    .then(build(2, Accepted)).then(validateAndConsume)
    .expect(s.assembled == Set(11, 22) and s.downloaded == 23 and Safety)

  run downstreamOnlyRerunRetainsEarlierValidationOutputTest = init.then(buildBoth)
    .then(validateBuilds(Accepted)).then(beginNextAttempt).then(consume)
    .expect(s.downloaded == 13 and Safety)

  run inferringValidationIdFromCurrentAttemptLosesEarlierOutputTest = init.then(buildBoth)
    .then(validateBuilds(Accepted)).then(beginNextAttempt).then(consumeWithPolicy(true))
    .expect(s.available.contains(13) and s.downloaded == 0)

  run expiredCurrentArchiveDoesNotFallBackTest = init.then(buildBoth).then(beginNextAttempt)
    .then(build(2, Accepted)).then(expire(22)).then(validateBuilds(Accepted))
    .expect(s.available.contains(12) and not(s.succeeded.contains(validation)) and Safety)

  run missingOutputBlocksValidationTest = init.then(build(1, Accepted))
    .then(build(2, MissingOutput)).then(validateBuilds(Accepted))
    .expect(s.available.contains(12) and not(s.succeeded.contains(validation)) and Safety)

  run lostValidationReplyBlocksConsumersUntilRetryTest = init.then(buildBoth)
    .then(validateBuilds(StoredWithoutReply))
    .expect(not(s.succeeded.contains(validation)) and Safety)
    .then(beginNextAttempt).then(validateAndConsume)
    .expect(s.available.contains(13) and s.downloaded == 23 and Safety)

  run lostValidationReplyCannotStartDownstreamJobTest = init.then(buildBoth)
    .then(validateBuilds(StoredWithoutReply)).then(consume.fail())

  run repeatedFixedNameConflictsTest = init.then(reusesArtifactNamesStep)
    .then(reusesArtifactNamesStep).then(reusesArtifactNamesStep).expect(s.collision and not(Safety))

  run partialDownloadViolatesSafetyTest = init.then(buildBoth).then(expire(12))
    .then(validateWithPolicy(Accepted, true)).expect(s.assembled == Set(11) and not(Safety))
}
