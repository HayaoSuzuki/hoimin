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
    init.then(selectReport(withShape(3, Positional))).then(inspect(true)).then(inspect(true))
      .then(inspect(true)).then(inspect(true)).expect(s.phase == Rejected and Safety)
}
