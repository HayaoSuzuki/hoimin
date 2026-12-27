import Std

namespace HoiminOracle.DatabaseIsolation

/-- Zero is the seed. Positive values identify committed writes, including
    the baseline. A timed-out writer has stopped but its commit remains. -/
inductive Phase where
  | ready | reading (owner : Nat) | dirty | retired
  deriving DecidableEq, Repr, Inhabited

structure Cell where
  phase : Phase
  row : Nat
  deriving DecidableEq, Repr, Inhabited

def initial : Cell := ⟨.ready, 0⟩

inductive Event where
  | start (owner : Nat) | finish | timeout | restore | fail | cancel
  deriving DecidableEq, Repr, Inhabited

/-- Restore can mean replacing the old resource with a fresh private one.
    Failure and cancellation retire it. A rejected event has no successor. -/
def next (c : Cell) : Event → Option Cell
  | .start n => if c.phase == .ready then some ⟨.reading n, n⟩ else none
  | .finish | .timeout => match c.phase with
    | .reading _ => some ⟨.dirty, c.row⟩
    | _ => none
  | .restore => if c.phase == .dirty then some initial else none
  | .fail | .cancel => some ⟨.retired, c.row⟩

def Valid (c : Cell) : Prop :=
  match c.phase with
  | .ready => c.row = 0
  | .reading n => c.row = n
  | _ => True

theorem successor_valid {c d : Cell} {e : Event} (h : next c e = some d) :
    Valid d := by
  cases c with
  | mk p r =>
    cases p <;> cases e <;> simp [next] at h <;> subst d <;> simp [Valid, initial]

theorem retired_absorbing (r : Nat) (e : Event) {d : Cell}
    (h : next ⟨.retired, r⟩ e = some d) : d = ⟨.retired, r⟩ := by
  cases e <;> simp [next] at h <;> exact h.symm

/-- The project must map distinct active workers to distinct resources.
    This update is the premise that a shared service violates. -/
abbrev Pool := Nat → Cell
def replace (p : Pool) (w : Nat) (d : Cell) : Pool :=
  fun i => if i = w then d else p i

inductive Reachable : Pool → Prop where
  | init : Reachable (fun _ => initial)
  | advance {p : Pool} {w : Nat} {d : Cell} {e : Event} :
      Reachable p → next (p w) e = some d → Reachable (replace p w d)

theorem isolation {p : Pool} (h : Reachable p) (i : Nat) : Valid (p i) := by
  induction h with
  | init => rfl
  | @advance p w d e _ step ih =>
    by_cases eq : i = w
    · simpa [replace, eq] using successor_valid step
    · simpa [replace, eq] using ih

/-- Any number of commits, resets or failures on peers preserve this cell. -/
theorem frame (i : Nat) (updates : List (Nat × Cell)) (p : Pool)
    (privateCells : ∀ u ∈ updates, u.1 ≠ i) :
    (updates.foldl (fun s u => replace s u.1 u.2) p) i = p i := by
  induction updates generalizing p with
  | nil => rfl
  | cons head tail ih =>
    simp only [List.foldl_cons]
    rw [ih _ (fun u hu => privateCells u (by simp [hu]))]
    exact ite_eq_right (Ne.symm (privateCells head (by simp)))

/-- A complete, ordinary exit carries no evidence about the failed phase. -/
def classify (code : Nat) : String := if code = 0 then "survived" else "killed"

def probeCode (owner before after code : Nat) : Nat :=
  if before = 0 ∧ after = owner then code else 1

def verdict (owner before after code : Nat) : String :=
  classify (probeCode owner before after code)

theorem serial_equivalence {p q : Pool} (hp : Reachable p) (hq : Reachable q)
    (w n code : Nat) (start : (p w).phase = .ready) (read : (q w).phase = .reading n) :
    verdict n (p w).row (q w).row code = classify code := by
  have a := isolation hp w
  have b := isolation hq w
  simp [Valid, start] at a
  simp [Valid, read] at b
  simp [verdict, probeCode, a, b]

-- A stale seed or a peer overwrite can fabricate a kill for a survivor.
example : verdict 2 1 2 0 ≠ classify 0 := by decide
example : verdict 2 0 3 0 ≠ classify 0 := by decide
example : classify 75 = classify 1 := by decide

end HoiminOracle.DatabaseIsolation
