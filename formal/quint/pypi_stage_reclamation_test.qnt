module PyPIStageReclamationTest {
  import PyPIStageReclamation.* from "./pypi_stage_reclamation"

  run interruptedDiscardCanResumeTest =
    init.then(acquire(A)).then(reserve(A)).then(mark(A)).then(copy(A)).then(interrupt(A))
      .then(acquire(B)).then(discard(B, false)).then(interrupt(B)).then(acquire(A))
      .then(discard(A, false)).then(discard(A, false)).then(finish(A))
      .expect(and { s.stage == Absent, not(s.published) })

  run publishedOutputSurvivesReclamationTest =
    init.then(acquire(A)).then(reserve(A)).then(mark(A)).then(copy(A)).then(publish(A))
      .then(interrupt(A)).then(acquire(B)).then(discard(B, false)).then(discard(B, false))
      .then(finish(B)).expect(and { s.stage == Absent, s.published })

  run liveWriterKeepsDraftTest =
    init.then(acquire(A)).then(reserve(A)).then(mark(A)).then(copy(A))
      .expect(and { not(canDiscard(B)), s.stage == Draft })

  run unrecognizedStageRemainsUntouchedTest =
    init.then(foreignStage).then(acquire(A))
      .expect(and { not(canDiscard(A)), s.stage == Unrecognized })
}
