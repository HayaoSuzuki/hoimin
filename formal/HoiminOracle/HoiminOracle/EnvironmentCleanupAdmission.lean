import HoiminOracle.AdmissionReads
import HoiminOracle.EnvironmentDisposalBatch

namespace HoiminOracle.EnvironmentDisposal.CleanupAdmission

open AdmissionReads (Requests Clock checkEntry checkSpawn monotone)
open Batch

-- The payload stands for the retained hook, environment ID and resource
-- settings. The two zeros mean no external gate or token cancellation.
structure Request (α : Type) where
  payload : α
  signals : Requests
  deadline : Nat

variable {α : Type} {n : Nat} (r : Request α) (deadline : Nat) (clock : Clock)
  (setup spawned : Bool)

def refresh : Request α := { r with signals := ⟨0, 0⟩, deadline }

theorem replace (earlier : Nat) :
    refresh (refresh r earlier) deadline = refresh r deadline ∧
    (refresh r deadline).payload = r.payload := ⟨rfl, rfl⟩

inductive Decision where
  | defer | reject | launch
  deriving Repr, DecidableEq

-- Argument validation and resource setup can fail between the two
-- reads. Reaching the OS spawn call still need not create a child.
def classify : Decision :=
  match checkEntry r.signals clock r.deadline with
  | .entryExpired => .defer
  | .setup =>
    if !setup then .reject
    else match checkSpawn r.signals clock r.deadline with
      | .finalClock => .defer
      | .spawn => if spawned then .launch else .reject
      | _ => .reject
  | _ => .reject

theorem refreshed :
    classify (refresh r deadline) clock setup spawned =
      if deadline ≤ clock .entryClock then .defer
      else if !setup then .reject
      else if deadline ≤ clock .finalClock then .defer
      else if spawned then .launch else .reject := by
  simp [classify, refresh, checkEntry, checkSpawn, AdmissionReads.published,
    AdmissionReads.stopped, AdmissionReads.requested]
  grind

theorem defer_iff :
    classify (refresh r deadline) clock setup spawned = .defer ↔
      deadline ≤ clock .entryClock ∨ (setup ∧ deadline ≤ clock .finalClock) := by
  rw [refreshed]
  grind

theorem launch_iff (ordered : monotone clock) :
    classify (refresh r deadline) clock setup spawned = .launch ↔
      setup ∧ spawned ∧ clock .finalClock < deadline := by
  have times := ordered .entryClock .finalClock (by decide)
  rw [refreshed]
  grind

def command (i : Fin n) : Decision → Command n
  | .defer => .cutoff i
  | .reject => .reject i
  | .launch => .launch i

def target : Decision → State
  | .defer => .owed
  | .reject => .rejected
  | .launch => .running

-- The same transition applies to a child whose shutdown waiter has
-- already left. No assumption about the current owner is required.
theorem advance {s : Registry n} (i : Fin n) (held : s.slots i = .registered)
    (decision : Decision) :
    ∃ t, next s (command i decision) = some t ∧ t.slots i = target decision ∧
      ∀ j, j ≠ i → t.slots j = s.slots j := by
  have allowed : (next s (command i decision)).isSome := by
    cases decision <;> simp [command, next, enabled, held]
  obtain ⟨t, h⟩ := Option.isSome_iff_exists.mp allowed
  have atSlot (j : Fin n) : t.slots j = step (s.slots j) (Batch.project j (command i decision)) :=
    projection (cs := [command i decision]) (by simp [execute, h]) j
  refine ⟨t, h, ?_, fun j diff => ?_⟩
  · cases decision <;> simp [atSlot, held, command, Batch.project, step, target]
  · cases decision <;> simp [atSlot, command, Batch.project, diff, step]

theorem retry_iff {s t : Registry n} (i : Fin n) (held : s.slots i = .registered)
    (h : next s (command i (classify (refresh r deadline) clock setup spawned)) = some t) :
    t.slots i = .owed ↔
      deadline ≤ clock .entryClock ∨ (setup ∧ deadline ≤ clock .finalClock) := by
  rw [return_iff_cutoff h i (by simp [held]), ← defer_iff r deadline clock setup spawned]
  cases classify (refresh r deadline) clock setup spawned <;> simp [command]

end HoiminOracle.EnvironmentDisposal.CleanupAdmission
