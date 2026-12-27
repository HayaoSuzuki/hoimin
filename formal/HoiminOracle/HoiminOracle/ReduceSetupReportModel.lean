import HoiminOracle.ReduceDispatchDiskModel

namespace HoiminOracle.ReduceSetupReport

inductive RootEvidence
  | absent | retained | unknown
  deriving DecidableEq, BEq

inductive PreflightFailure
  | ownedLimit | copyLimit | workspaceIO
  deriving DecidableEq

def preflightExit : PreflightFailure → Nat
  | .ownedLimit | .copyLimit => 4
  | .workspaceIO => 3

structure Outcome where
  exitCode : Nat
  created : Bool
  existing : Bool
  deriving DecidableEq

/-- `owned` covers the output and every settled retained root. Nonempty `spaces`
contains a reading for every filesystem that contains one of those roots. -/
def fits (limit reserve owned additional : Nat) (spaces : List Nat) : Bool :=
  decide (owned + additional < limit) && !spaces.isEmpty &&
    spaces.all (fun free => decide (reserve + additional < free))

/-- A failed post-write measurement removes the exclusively created report. -/
def publish (roots : RootEvidence) (exitCode : Nat) (existing before after : Bool) : Outcome :=
  { exitCode, existing, created := (roots != .unknown) && !existing && before && after }

theorem keeps_primary_stop (roots : RootEvidence) (exitCode : Nat)
    (existing before after : Bool) :
    (publish roots exitCode existing before after).exitCode = exitCode := rfl

theorem capacity_stop_survives_report_failure (failure : PreflightFailure) (roots : RootEvidence)
    (isLimit : failure ≠ .workspaceIO) :
    (publish roots (preflightExit failure) false false false).exitCode = 4 := by
  cases failure <;> simp_all [publish, preflightExit]

theorem workspace_io_exits_three (roots : RootEvidence) (existing before after : Bool) :
    (publish roots (preflightExit .workspaceIO) existing before after).exitCode = 3 := rfl

example : preflightExit .ownedLimit ≠ 3 := by decide

theorem preserves_existing_report (roots : RootEvidence) (exitCode : Nat) (before after : Bool) :
    publish roots exitCode true before after = ⟨exitCode, false, true⟩ := by
  cases roots <;> rfl

theorem suppresses_report_for_unknown_root (exitCode : Nat) (existing before after : Bool) :
    publish .unknown exitCode existing before after = ⟨exitCode, false, existing⟩ := rfl

theorem publication_requires_both_checks (roots : RootEvidence) (exitCode : Nat)
    (existing before after : Bool) :
    (publish roots exitCode existing before after).created = true →
      roots ≠ .unknown ∧ existing = false ∧ before = true ∧ after = true := by
  cases roots <;> cases existing <;> cases before <;> cases after <;> simp [publish] <;> decide

def remainingCutoff (cleanupCutoff : Nat) (stopCutoff : Option Nat) : Nat :=
  stopCutoff.elim cleanupCutoff (min cleanupCutoff)

theorem reuses_cleanup_cutoff (cleanupCutoff : Nat) :
    remainingCutoff cleanupCutoff none = cleanupCutoff := rfl

theorem observed_stop_can_only_shorten_cleanup (cleanupCutoff stopCutoff : Nat) :
    remainingCutoff cleanupCutoff (some stopCutoff) ≤ cleanupCutoff ∧
    remainingCutoff cleanupCutoff (some stopCutoff) ≤ stopCutoff :=
  ⟨Nat.min_le_left _ _, Nat.min_le_right _ _⟩

def publishBeforeStop (roots : RootEvidence) (exitCode cutoff acceptedAt : Nat)
    (interrupted existing before after : Bool) : Outcome :=
  if acceptedAt < cutoff ∧ interrupted = false then publish roots exitCode existing before after
  else ⟨exitCode, false, existing⟩

theorem stopped_delivery_preserves_primary_and_existing (roots : RootEvidence)
    (exitCode cutoff acceptedAt : Nat) (interrupted existing before after : Bool)
    (stopped : cutoff ≤ acceptedAt ∨ interrupted = true) :
    publishBeforeStop roots exitCode cutoff acceptedAt interrupted existing before after =
      ⟨exitCode, false, existing⟩ := by
  rcases stopped with expired | cancelled
  · simp [publishBeforeStop, Nat.not_lt.mpr expired]
  · simp [publishBeforeStop, cancelled]

theorem publication_requires_time_and_ownership (roots : RootEvidence)
    (exitCode cutoff acceptedAt : Nat) (interrupted existing before after : Bool)
    (created : (publishBeforeStop roots exitCode cutoff acceptedAt interrupted
      existing before after).created = true) :
    acceptedAt < cutoff ∧ interrupted = false ∧ roots ≠ .unknown := by
  by_cases ready : acceptedAt < cutoff ∧ interrupted = false
  · simp only [publishBeforeStop, ite_eq_left ready] at created
    exact ⟨ready.1, ready.2,
      (publication_requires_both_checks roots exitCode existing before after created).1⟩
  · simp [publishBeforeStop, ready] at created

theorem fits_iff (limit reserve owned additional : Nat) (spaces : List Nat) :
    fits limit reserve owned additional spaces = true ↔
      owned + additional < limit ∧ spaces ≠ [] ∧
        ∀ free ∈ spaces, reserve + additional < free := by
  simp [fits, Bool.and_eq_true, List.all_eq_true, and_assoc]

theorem matches_live_policy_on_projected_reading (limit reserve owned additional free : Nat) :
    fits limit reserve owned additional [free] = true ↔
      ReduceDispatchDisk.permits ⟨limit, reserve⟩
        (some ⟨owned + additional, free - additional⟩) = true := by
  rw [ReduceDispatchDisk.sample_permits_iff]
  simp [fits] <;> omega

theorem rejects_exact_owned_limit (reserve owned additional : Nat) (spaces : List Nat) :
    fits (owned + additional) reserve owned additional spaces = false := by
  simp [fits]

theorem rejects_exact_free_reserve (limit reserve owned additional : Nat) :
    fits limit reserve owned additional [reserve + additional] = false := by
  simp [fits]

theorem one_byte_of_headroom_admits (reserve owned additional : Nat) :
    fits (owned + additional + 1) reserve owned additional [reserve + additional + 1] = true := by
  simp [fits]

example : fits 1024 1 8192 100 [4096] = false := by decide
example : fits (2^64 - 1) 1 (2^64 - 1) 1 [1024] = false := by decide
example : fits 1024 1 0 100 [4096, 100] = false := by decide
example : publish .unknown 130 false true true ≠ ⟨130, true, false⟩ := by decide
example : publish .absent 4 false false true ≠ ⟨2, false, false⟩ := by decide

end HoiminOracle.ReduceSetupReport
