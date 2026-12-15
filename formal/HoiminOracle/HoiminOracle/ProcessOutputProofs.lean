import HoiminOracle.ProcessOutputModel

namespace HoiminOracle.ProcessOutput

theorem closed_decision_table_is_safe : allSafe = true := by decide +kernel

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

theorem sensitivity_detects_broken_families : sensitivityPasses = true := by decide +kernel

theorem definite_drain_failure_precedes_close_timeout (stdout stderr collector : OutputOutcome)
    (failed : stdout = .failed ∨ stderr = .failed ∨ collector = .failed) :
    (selectDrainError stdout stderr collector).map Prod.snd = some .failed := by
  cases stdout <;> cases stderr <;> cases collector <;> simp_all [selectDrainError, drainEvidence]

theorem drain_timeout_requires_no_definite_failure (stdout stderr collector : OutputOutcome)
    (timeout : (selectDrainError stdout stderr collector).map Prod.snd = some .closeTimedOut) :
    stdout ≠ .failed ∧ stderr ≠ .failed ∧ collector ≠ .failed := by
  cases stdout <;> cases stderr <;> cases collector <;> simp_all [selectDrainError, drainEvidence]

theorem abort_and_fold_select_first_definite (d : Drain) :
    d.operational = d.failure := by
  rcases d with ⟨a, b, c⟩
  cases a <;> cases b <;> cases c <;> rfl

theorem collector_evidence_known (d : Drain) :
    (∀ e : Drain, e.outcome = d.outcome → e.joined = d.joined) ↔ d.outcome = .complete := by
  have complete (e : Drain) (ok : e.outcome = .complete) : e.joined = true := by
    rcases e with ⟨a, b, c⟩
    cases a <;> cases b <;> cases c <;> first | rfl | contradiction
  constructor
  · intro h
    cases eq : d.outcome with
    | complete => rfl
    | closeTimedOut =>
      have pipe := h ⟨.closeTimedOut, .complete, .complete⟩ eq.symm
      have collector := h ⟨.complete, .complete, .closeTimedOut⟩ eq.symm
      exact absurd (collector.trans pipe.symm) Bool.false_ne_true
    | failed =>
      have pipe := h ⟨.failed, .complete, .complete⟩ eq.symm
      have both := h ⟨.failed, .complete, .closeTimedOut⟩ eq.symm
      exact absurd (both.trans pipe.symm) Bool.false_ne_true
  · intro ok e same
    exact (complete e (same.trans ok)).trans (complete d ok).symm

theorem collector_evidence_from_code (d : Drain) :
    (∀ e : Drain, e.code = d.code → e.joined = d.joined) ↔
      d.code = .clean ∨ d.code = .failed .collector := by
  have ambiguous (a b : Drain) (first : a.code = d.code) (second : b.code = d.code)
      (different : a.joined ≠ b.joined) (h : ∀ e : Drain, e.code = d.code → e.joined = d.joined) :
      False := different ((h a first).trans (h b second).symm)
  constructor
  · intro h
    cases eq : d.code with
    | clean => exact Or.inl rfl
    | timeout =>
      exact False.elim (ambiguous ⟨.closeTimedOut, .complete, .complete⟩
        ⟨.complete, .complete, .closeTimedOut⟩ eq.symm eq.symm (by decide +kernel) h)
    | failed source =>
      cases source with
      | collector => exact Or.inr rfl
      | stdout =>
        exact False.elim (ambiguous ⟨.failed, .complete, .complete⟩
          ⟨.failed, .complete, .closeTimedOut⟩ eq.symm eq.symm (by decide +kernel) h)
      | stderr =>
        exact False.elim (ambiguous ⟨.complete, .failed, .complete⟩
          ⟨.complete, .failed, .closeTimedOut⟩ eq.symm eq.symm (by decide +kernel) h)
  · have known (e : Drain) :
        (e.code = .clean ∨ e.code = .failed .collector) → e.joined = true := by
      rcases e with ⟨a, b, c⟩
      cases a <;> cases b <;> cases c <;> decide +kernel
    intro ok e same
    exact (known e (by rw [same]; exact ok)).trans (known d ok).symm

theorem continuing_without_join (d : Drain) (t : Termination) :
    ((d.decision t).continueRun = true ∧ d.joined = false) ↔
      d.collector = .closeTimedOut ∧ d.stdout ≠ .failed ∧ d.stderr ≠ .failed := by
  have step : (d.decision t).continueRun = (d.outcome != .failed) := by
    unfold Drain.decision
    cases d.outcome <;> rfl
  rw [step]
  rcases d with ⟨a, b, c⟩
  cases a <;> cases b <;> cases c <;> decide +kernel

theorem all_collectors_joined (ds : List Drain) (prior : Bool) :
    ds.foldl Drain.record prior = true ↔ prior = true ∧ ∀ d ∈ ds, d.collector ≠ .closeTimedOut := by
  induction ds generalizing prior with
  | nil => simp
  | cons d ds ih => simp [ih, Drain.record, Drain.joined, and_assoc]

theorem join_sensitivity : drainJoinSensitivity = true := by decide +kernel

end HoiminOracle.ProcessOutput
