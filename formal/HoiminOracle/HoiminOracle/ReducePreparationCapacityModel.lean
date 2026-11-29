namespace HoiminOracle.ReducePreparationCapacity

/-- The initial observation covers both owned roots. Each snapshot prefix
is charged along with the corresponding bytes in all planned worker copies. -/
def snapshotFits (limit observed logical workers : Nat) : Bool :=
  decide (observed + logical * (workers + 1) < limit)

def workerFits (limit logical : Nat) (fresh : Option Nat) : Bool :=
  fresh.any fun owned => decide (owned + logical < limit)

structure Preparation where
  snapshot : Bool
  worker : Bool

def prepare (limit observed inventory logical workers : Nat) (fresh : Option Nat) : Preparation :=
  let snapshot := snapshotFits limit observed inventory workers &&
    snapshotFits limit observed logical workers
  { snapshot, worker := snapshot && workerFits limit logical fresh }

theorem snapshot_accounts_for_all_owned_bytes (limit metadata output logical workers : Nat) :
    snapshotFits limit (metadata + output) logical workers = true ↔
      metadata + output + logical * (workers + 1) < limit := by
  simp [snapshotFits]

theorem every_snapshot_prefix_fits (limit observed logical copied workers : Nat)
    (accepted : snapshotFits limit observed logical workers = true)
    (bounded : copied ≤ logical) : snapshotFits limit observed copied workers = true := by
  simp only [snapshotFits, decide_eq_true_eq] at *
  have copies := Nat.mul_le_mul_right (workers + 1) bounded
  omega

theorem worker_requires_fresh_measurement (limit observed inventory logical workers : Nat)
    (fresh : Option Nat) (accepted : (prepare limit observed inventory logical workers fresh).worker = true) :
    ∃ actual, fresh = some actual ∧ actual + logical < limit := by
  cases fresh with
  | none => simp [prepare, workerFits] at accepted
  | some actual =>
    simp [prepare, workerFits, Bool.and_eq_true] at accepted
    exact ⟨actual, rfl, accepted.2⟩

example : snapshotFits 100 36 32 1 ≠ snapshotFits 100 0 32 1 := by decide
example : (prepare 100 25 15 15 1 (some 85)).worker = false := by decide
example : (prepare 100 25 15 15 1 none).worker = false := by decide

end HoiminOracle.ReducePreparationCapacity
