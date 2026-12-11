module ReportPayloadShapeTest {
  import ReportPayloadShape.* from "./report_payload_shape"

  run namedPayloadsReachAcceptanceTest =
    init.then(namedReportStep).then(namedReportStep).then(namedReportStep).then(namedReportStep)
      .then(namedReportStep).then(namedReportStep).then(namedReportStep)
      .expect(s.phase == Accepted and Safety)

  run refusesPositionalOutputAfterEarlierObjectsTest =
    init.then(positionalOutputStep).then(positionalOutputStep).then(positionalOutputStep)
      .then(positionalOutputStep).then(positionalOutputStep)
      .expect(s.phase == Rejected and s.checked == 2 and Safety)

  run positionalAliasViolatesSafetyTest =
    init.then(acceptsPositionalStep).then(acceptsPositionalStep).then(acceptsPositionalStep)
      .then(acceptsPositionalStep).expect(s.checked == 3 and not(Safety))

  run durationAlreadyRequiredNamedFieldsTest =
    init.then(selectReport(withShape(3, Positional))).then(inspect(true, false)).then(inspect(true, false))
      .then(inspect(true, false)).then(inspect(true, false)).expect(s.phase == Rejected and Safety)

  run refusesObjectSpellingOfUnitVariantTest =
    init.then(unitObjectStep).then(unitObjectStep).then(unitObjectStep)
      .expect(s.phase == Rejected and s.checked == 1 and Safety)

  run acceptingObjectSpellingViolatesSafetyTest =
    init.then(acceptsUnitObjectStep).then(acceptsUnitObjectStep).then(acceptsUnitObjectStep)
      .expect(s.checked == 2 and not(Safety))

  run permitsExitObjectTest =
    init.then(selectReport(variantReport(TerminationTag, TaggedPayload)))
      .then(inspect(false, false)).then(inspect(false, false)).then(inspect(false, false))
      .expect(s.phase == Accepted and Safety)
}
