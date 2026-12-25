import HoiminOracle.EnvironmentRetryBounds
import HoiminOracle.EnvironmentProgress

namespace HoiminOracle.EnvironmentDisposal.Retry.Liveness

open EnvironmentHandoff Batch Batch.Bounds

variable {n : Nat} {s t : Model n} {e : Event n}

-- A waiter timeout or a lost certificate may affect future admission.
-- Neither event changes a worker's disposal phase.
def changes : Event n → Bool
  | .batch c => !overhead c
  | _ => false

def expires : Event n → Bool
  | .batch c => cutoff c
  | _ => false

def rank (s : Model n) := work s.pool + (pending s.pool).toNat

theorem zero : rank s = 0 ↔ Settled s.pool := by
  constructor
  · intro h
    unfold rank at h
    exact zero_iff.mp (by omega)
  · intro done
    simp [rank, zero_iff.mpr done, done.1]

private theorem single (h : advance s e = some t) :
    execute s.pool (commands [e]) = some t.pool :=
  refines (s := s) (t := t) (es := [e]) (by simp [run, h])

private theorem no_expiry (h : advance s e = some t) (done : Settled s.pool) :
    expires e = false := by
  have accepted := single h
  cases e with
  | loseReap | loseOutput => rfl
  | batch c =>
    cases c with
    | cutoff i =>
      have idle := done.2
      simp [busy, List.mem_finRange] at idle
      simp [commands, execute, next, enabled, (idle i).1] at accepted
    | _ => rfl

private theorem descend (h : advance s e = some t) (ok : expires e = false) :
    rank t + (changes e).toNat ≤ rank s := by
  have bound := prefix_bound (single h)
  cases e with
  | loseReap | loseOutput => simpa [rank, changes, commands] using bound
  | batch c =>
    change cutoff c = false at ok
    cases move : overhead c <;>
      simp [rank, changes, commands, List.countP_cons, ok, move] at bound ⊢ <;> omega

private theorem unchanged (h : advance s e = some t) (idle : changes e = false) :
    t.pool.slots = s.pool.slots := by
  funext i
  rw [projection (single h) i]
  cases e with
  | loseReap | loseOutput => rfl
  | batch c =>
    cases c <;> simp [changes, overhead, localStep, cutoff] at idle <;>
      simp [commands, Batch.project, EnvironmentDisposal.run, step]
    cases s.pool.slots i <;> simp_all

theorem changes_iff (h : advance s e = some t) :
    changes e ↔ t.pool.slots ≠ s.pool.slots := by
  constructor
  · intro move same
    cases expired : expires e with
    | false =>
      have bound := descend h expired
      have eq : rank t = rank s := by simp [rank, work, pending, same]
      simp [eq, move] at bound
      omega
    | true =>
      have one := single h
      cases e with
      | loseReap | loseOutput => contradiction
      | batch c =>
        cases c with
        | cutoff i =>
          have registered : s.pool.slots i = .registered := by
            simp [commands, execute, next, enabled] at one
            exact one.1
          have eq := projection one i
          simp [commands, same, registered, EnvironmentDisposal.run, Batch.project, step] at eq
        | _ => contradiction
  · intro diff
    cases c : changes e
    · exact False.elim (diff (unchanged h c))
    · rfl

variable {states : Nat → Model n} {inputs : Nat → Event n}

def Execution (states : Nat → Model n) (inputs : Nat → Event n) : Prop :=
  ∀ i, advance (states i) (inputs i) = some (states (i + 1))

-- No fixed limit on the gap between useful steps. Even an expiry
-- counts as activity, so the condition alone permits endless retries.
def Responsive (states : Nat → Model n) (inputs : Nat → Event n) : Prop :=
  ∀ i, ¬Settled (states i).pool → ∃ j, i ≤ j ∧ changes (inputs j)

def EventuallyNoCutoff (inputs : Nat → Event n) : Prop :=
  ∃ i, ∀ j, i ≤ j → expires (inputs j) = false

theorem stable (h : Execution states inputs) {i : Nat} (done : Settled (states i).pool)
    (j : Nat) (later : i ≤ j) : Settled (states j).pool := by
  induction later with
  | refl => exact done
  | @step k _ ih =>
    have bound := descend (h k) (no_expiry (h k) ih)
    have eq := zero.mpr ih
    apply zero.mp
    change rank (states (k + 1)) = 0
    omega

-- Every nonincreasing natural-valued suffix attains its minimum.
private theorem minimum (f : Nat → Nat) (start : Nat) :
    ∃ i, start ≤ i ∧ ∀ j, i ≤ j → f i ≤ f j := by
  suffices aux : ∀ k i, f i = k → start ≤ i →
      ∃ m, start ≤ m ∧ ∀ j, m ≤ j → f m ≤ f j from aux (f start) start rfl (by omega)
  intro k
  induction k using Nat.strongRecOn with
  | ind k ih =>
    intro i eq hi
    by_cases done : ∀ j, i ≤ j → f i ≤ f j
    · exact ⟨i, hi, done⟩
    simp at done
    obtain ⟨j, later, less⟩ := done
    exact ih (f j) (by omega) j rfl (by omega)

theorem plateau (h : Execution states inputs) (finite : EventuallyNoCutoff inputs) :
    ∃ i, ∀ j, i ≤ j → changes (inputs j) = false ∧
      (states j).pool.slots = (states i).pool.slots := by
  obtain ⟨k, clear⟩ := finite
  obtain ⟨i, hi, least⟩ := minimum (fun m => rank (states m)) k
  have level (j) (later : i ≤ j) : rank (states j) = rank (states i) := by
    induction later with
    | refl => rfl
    | @step m hm ih =>
      have bound := descend (h m) (clear m (Nat.le_trans hi hm))
      change rank (states (m + 1)) = rank (states i)
      exact Nat.le_antisymm (by omega) (least _ (Nat.le.step hm))
  have idle (j) (later : i ≤ j) : changes (inputs j) = false := by
    have bound := descend (h j) (clear j (by omega))
    rw [level j later, level (j+1) (by omega)] at bound
    cases eq : changes (inputs j) <;> simp [eq] at bound ⊢ <;> omega
  refine ⟨i, fun j later => ⟨idle j later, ?_⟩⟩
  induction later with
  | refl => rfl
  | @step m hm ih => exact (unchanged (h m) (idle m hm)).trans ih

theorem reaches_iff (h : Execution states inputs) :
    (∃ i, Settled (states i).pool) ↔ Responsive states inputs ∧ EventuallyNoCutoff inputs := by
  constructor
  · rintro ⟨k, settled⟩
    refine ⟨fun i openWork => ?_, k, fun j later => no_expiry (h j) (stable h settled j later)⟩
    apply Classical.byContradiction
    intro none
    simp at none
    have same (j : Nat) (later : i ≤ j) : (states j).pool.slots = (states i).pool.slots := by
      induction later with
      | refl => rfl
      | @step j hj ih => exact (unchanged (h j) (none j hj)).trans ih
    have last := stable h settled (max i k) (by omega)
    apply openWork
    simpa [Settled, pending, busy, same (max i k) (by omega)] using last
  · rintro ⟨responsive, finite⟩
    obtain ⟨i, idle⟩ := plateau h finite
    refine ⟨i, ?_⟩
    apply Classical.byContradiction
    intro openWork
    obtain ⟨j, later, move⟩ := responsive i openWork
    exact Bool.noConfusion (move.symm.trans (idle j later).1)

-- Neither condition can be discarded. A poll-only run has no cutoffs
-- and never changes a slot. The funded expiry cycle changes slots
-- forever without finishing a single command.
theorem idle_example :
    let s : Model 1 := { pool := start 1 }
    Execution (fun _ => s) (fun _ => .batch .poll) ∧
    EventuallyNoCutoff (n := 1) (fun _ => .batch .poll) ∧ ¬Settled s.pool := by
  refine ⟨fun _ => ?_, ⟨0, fun _ _ => rfl⟩, (Progress.repeated_cutoff 0).2⟩
  have poll := (poll_iff (s := start 1) (t := start 1)).mpr ⟨by decide, rfl⟩
  simp [advance, intact, poll]

private def cycleState (k : Nat) : Model 1 :=
  let pool := start 1
  match k % 4 with
  | 0 => { pool }
  | 1 => { pool := { pool with owner := .spent, slots := fun _ => .registered } }
  | 2 => { pool := { pool with owner := .spent } }
  | _ => { pool := { pool with owner := .absent } }

private def cycleEvent (k : Nat) : Event 1 :=
  .batch (match k % 4 with
    | 0 => .submit true
    | 1 => .cutoff 0
    | 2 => .leave
    | _ => .acquire)

theorem expiry_example : Execution cycleState cycleEvent ∧
    Responsive cycleState cycleEvent ∧ ¬EventuallyNoCutoff cycleEvent := by
  refine ⟨fun i => ?_, fun i _ => ?_, ?_⟩
  · unfold cycleState cycleEvent
    have cases4 : i % 4 = 0 ∨ i % 4 = 1 ∨ i % 4 = 2 ∨ i % 4 = 3 := by omega
    rcases cases4 with h | h | h | h
    · rw [h, show (i+1) % 4 = 1 by omega]; rfl
    · rw [h, show (i+1) % 4 = 2 by omega]
      simp [advance, intact, next, enabled, start]
      have slot : (fun j : Fin 1 => step .registered (Batch.project j (.cutoff 0))) =
          fun _ => State.owed := by
        funext j
        rw [show j = 0 by omega]
        rfl
      exact congrArg (fun f => { (start 1) with owner := .spent, slots := f }) slot
    · rw [h, show (i+1) % 4 = 3 by omega]; rfl
    · rw [h, show (i+1) % 4 = 0 by omega]; rfl
  · refine ⟨4*i, by omega, ?_⟩
    unfold cycleEvent
    rw [show (4*i) % 4 = 0 by omega]
    rfl
  · rintro ⟨i, finite⟩
    have cut := finite (4*i+1) (by omega)
    unfold cycleEvent at cut
    rw [show (4*i+1) % 4 = 1 by omega] at cut
    contradiction

end HoiminOracle.EnvironmentDisposal.Retry.Liveness
