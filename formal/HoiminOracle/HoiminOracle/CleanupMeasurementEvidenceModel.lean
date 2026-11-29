import Std

namespace HoiminOracle.CleanupMeasurementEvidence

inductive Reason where
  | error | projected | owned | reserve
  deriving DecidableEq

def measured : Reason → Bool
  | .owned | .reserve => true
  | _ => false

structure Batch where
  primary : Reason
  secondary : List Reason
  deriving DecidableEq

def preferMeasured (batch : Batch) : Batch :=
  if measured batch.primary then batch
  else match batch.secondary.find? measured with
    | none => batch
    | some sample => ⟨sample, batch.primary :: batch.secondary.filter
        (fun item => decide (item ≠ batch.primary ∧ item ≠ sample))⟩

def reportPrimary (recorded : Option Reason) (batch : Batch) : Option Reason :=
  let preferred := (preferMeasured batch).primary
  recorded.or (if measured preferred then some preferred else none)

theorem later_sample_becomes_primary_and_retains_earlier_evidence (batch : Batch) (sample : Reason)
    (advisory : measured batch.primary = false) (found : batch.secondary.find? measured = some sample) :
    (preferMeasured batch).primary = sample ∧ batch.primary ∈ (preferMeasured batch).secondary := by
  simp [preferMeasured, advisory, found]

theorem first_measured_primary_is_preserved (batch : Batch) (found : measured batch.primary = true) :
    preferMeasured batch = batch := by simp [preferMeasured, found]

theorem earlier_recorded_reason_is_preserved (recorded : Reason) (batch : Batch) :
    reportPrimary (some recorded) batch = some recorded := rfl

theorem advisory_only_leaves_completed_report_unchanged (batch : Batch)
    (advisory : measured batch.primary = false) (noSample : batch.secondary.find? measured = none) :
    reportPrimary none batch = none := by
  simp [reportPrimary, preferMeasured, advisory, noSample]

end HoiminOracle.CleanupMeasurementEvidence
