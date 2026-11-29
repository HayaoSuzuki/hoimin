import HoiminOracle.ProcessOutputModel

namespace HoiminOracle.ProcessOutput

theorem closed_decision_table_is_safe : allSafe = true := by native_decide

theorem mutant_close_timeout_is_nonfatal_error (termination : Termination) :
    decideOutcome .mutant (.known termination) .closeTimedOut =
      { status := some .error, termination := some termination,
        outputIncomplete := true, diagnostic := true, continueRun := true } := by
  rfl

theorem non_mutant_close_timeout_returns_output_failure (execution : ExecutionKind)
    (termination : Termination) (notMutant : execution ≠ .mutant) :
    (decideOutcome execution (.known termination) .closeTimedOut).failure = some .output := by
  cases execution <;> first | contradiction | rfl

theorem process_failure_remains_primary (execution : ExecutionKind)
    (output : OutputOutcome) :
    (decideOutcome execution .failed output).failure = some .process := by
  cases execution <;> cases output <;> rfl

theorem refused_admission_keeps_process_failure_as_secondary :
    failureDiagnostics true true true = [.output, .process] := rfl

theorem ordinary_output_failure_keeps_process_primary :
    failureDiagnostics true true false = [.process] := rfl

theorem a_recorded_refusal_survives_any_drain (refusal : AdmissionRefusal)
    (drain : Option JoinDiagnostic) (processFailed : Bool) :
    (mutantJoinDiagnostics (some refusal) drain processFailed).head? = some (.admission refusal) := rfl

theorem a_recorded_refusal_keeps_distinct_drain_failures (refusal : AdmissionRefusal)
    (drain : JoinDiagnostic) (distinct : drain ≠ .admission refusal) (processFailed : Bool) :
    mutantJoinDiagnostics (some refusal) (some drain) processFailed =
      .admission refusal :: drain :: (if processFailed then [.process] else []) := by
  simp [mutantJoinDiagnostics, preferRecordedRefusal, distinct]

theorem a_matching_collector_failure_does_not_repeat_the_refusal (refusal : AdmissionRefusal)
    (processFailed : Bool) :
    mutantJoinDiagnostics (some refusal) (some (.admission refusal)) processFailed =
      .admission refusal :: (if processFailed then [.process] else []) := by
  simp [mutantJoinDiagnostics, preferRecordedRefusal]

theorem only_an_ordinary_timeout_can_be_degraded :
    mutantJoinDiagnostics none (some .closeTimeout) false = [] ∧
      ∀ refusal, mutantJoinDiagnostics (some refusal) (some .closeTimeout) false ≠ [] := by
  exact ⟨rfl, fun _ => List.cons_ne_nil _ _⟩

theorem observed_spool_failure_precedes_join_timeout :
    preserveObservedSpool (some .spool) (some .closeTimeout) = [.spool, .closeTimeout] := rfl

theorem a_distinct_definite_drain_failure_remains_primary (drain : JoinDiagnostic)
    (distinct : drain ≠ .spool) (definite : drain ≠ .closeTimeout) :
    preserveObservedSpool (some .spool) (some drain) = [drain, .spool] := by
  cases drain <;> simp_all [preserveObservedSpool]

theorem a_matching_join_diagnostic_is_reported_once :
    preserveObservedSpool (some .spool) (some .spool) = [.spool] := rfl

theorem preserving_spool_failures_keeps_the_admission_priority (refusal : AdmissionRefusal)
    (drain : Option JoinDiagnostic) :
    (preserveObservedSpool (some (.admission refusal)) drain).head? = some (.admission refusal) := rfl

theorem sensitivity_detects_broken_families : sensitivityPasses = true := by native_decide

theorem definite_drain_failure_precedes_close_timeout (stdout stderr collector : OutputOutcome)
    (failed : stdout = .failed ∨ stderr = .failed ∨ collector = .failed) :
    (selectDrainError stdout stderr collector).map Prod.snd = some .failed := by
  cases stdout <;> cases stderr <;> cases collector <;> simp_all [selectDrainError, drainEvidence]

theorem drain_timeout_requires_no_definite_failure (stdout stderr collector : OutputOutcome)
    (timeout : (selectDrainError stdout stderr collector).map Prod.snd = some .closeTimedOut) :
    stdout ≠ .failed ∧ stderr ≠ .failed ∧ collector ≠ .failed := by
  cases stdout <;> cases stderr <;> cases collector <;> simp_all [selectDrainError, drainEvidence]

end HoiminOracle.ProcessOutput
