import HoiminOracle.ProjectedDiskStopModel

namespace HoiminOracle.CleanupDiskStop

open HoiminOracle.ProjectedDiskStop (Primary)

structure Cleanup where
  pending : Option Nat
  primary : Option Primary
  reportIssued : Bool
  deriving DecidableEq

def observe (state : Cleanup) (sample : Option Primary) : Cleanup :=
  if state.reportIssued || state.pending.isNone then state
  else { state with primary := state.primary.or sample }

def finish (state : Cleanup) (completed : Nat) : Option Cleanup :=
  if state.pending == some completed then some { state with pending := none, reportIssued := true }
  else none

def exitCode (state : Cleanup) : Nat := if state.primary.isSome then 2 else 0

theorem observation_preserves_pending_cleanup (state : Cleanup) (sample : Option Primary) :
    (observe state sample).pending = state.pending := by
  simp only [observe]
  split <;> rfl

theorem earlier_primary_is_preserved (state : Cleanup) (earlier later : Primary)
    (recorded : state.primary = some earlier) : (observe state (some later)).primary = some earlier := by
  simp only [observe]
  split <;> simp [recorded]

theorem observed_cleanup_still_completes_once (id : Nat) (reason : Primary) :
    finish (observe ⟨some id, none, false⟩ (some reason)) id = some ⟨none, some reason, true⟩ ∧
      finish ⟨none, some reason, true⟩ id = none ∧ exitCode ⟨none, some reason, true⟩ = 2 := by
  simp [observe, finish, exitCode]

theorem issued_report_is_immutable (state : Cleanup) (sample : Option Primary)
    (issued : state.reportIssued = true) : observe state sample = state := by
  simp [observe, issued]

theorem failed_sample_preserves_outcome (state : Cleanup) : observe state none = state := by
  simp [observe]

end HoiminOracle.CleanupDiskStop
