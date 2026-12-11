module SmokeReportReadbackTest {
  import SmokeReportReadback.* from "./smoke_report_readback"

  run mismatchedBytesFailBeforeNativeReadbackTest =
    init.then(capture(wrongBytes)).then(compareBytes).expect(s.phase == Rejected and Safety)

  run bothInputsMustBeUsableTest =
    init.then(capture(unusableReport)).then(compareBytes).then(readback(false))
      .expect(s.phase == Rejected and Safety)

  run usableSnapshotSurvivesProducerReplacementTest =
    init.then(usableSnapshotStep).then(usableSnapshotStep)
      .then(usableSnapshotStep).then(usableSnapshotStep).expect(s.phase == Accepted and Safety)

  run validReplacementDoesNotRepairTheSnapshotTest =
    init.then(rejectedSnapshotStep).then(rejectedSnapshotStep)
      .then(rejectedSnapshotStep).then(rejectedSnapshotStep).expect(s.phase == Rejected and Safety)

  run reopeningTheProducerViolatesSafetyTest =
    init.then(reopensProducerStep).then(reopensProducerStep)
      .then(reopensProducerStep).then(reopensProducerStep).expect(s.phase == Accepted and not(Safety))

  run skippingNativeReadbackViolatesSafetyTest =
    init.then(ignoresNativeStep).then(ignoresNativeStep)
      .then(ignoresNativeStep).then(ignoresNativeStep).expect(s.phase == Accepted and not(Safety))
}
