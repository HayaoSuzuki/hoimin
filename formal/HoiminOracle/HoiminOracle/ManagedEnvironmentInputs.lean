import Std

namespace HoiminOracle.ManagedEnvironment.Inputs

abbrev Record := String × String
abbrev Records := List Record

def Sorted (xs : Records) := xs.Pairwise (fun x y => x.1 < y.1)
def Compatible (x : Record) (xs : Records) :=
  ∀ y ∈ xs, x.1 = y.1 → x = y

def Agrees (xs : Records) := ∀ x ∈ xs, Compatible x xs

-- Check a repeated observation before updating the ordered map.
def put (x : Record) : Records → Records
  | [] => [x]
  | y :: ys =>
    if x.1 < y.1 then x :: y :: ys
    else if x.1 = y.1 then y :: ys
    else y :: put x ys

theorem put_spec {x : Record} {xs : Records} (sorted : Sorted xs)
    (ok : Compatible x xs) :
    Sorted (put x xs) ∧ ∀ z, z ∈ put x xs ↔ z = x ∨ z ∈ xs := by
  induction xs with
  | nil => simp [Sorted, put]
  | cons y ys ih =>
    obtain ⟨lt, tail⟩ := List.pairwise_cons.mp sorted
    rw [put]
    split
    · rename_i h
      exact ⟨List.pairwise_cons.mpr ⟨by
        intro z hz
        rcases List.mem_cons.mp hz with rfl | hz
        · exact h
        · exact String.lt_trans h (lt z hz), sorted⟩, fun _ => List.mem_cons⟩
    · rename_i h
      split
      · rename_i eq
        have := ok y (by simp) eq
        subst x
        exact ⟨sorted, by simp⟩
      · rename_i ne
        obtain ⟨s, m⟩ := ih tail (fun z hz => ok z (by simp [hz]))
        have rev : y.1 < x.1 := by
          apply Decidable.byContradiction
          intro nh
          exact ne (String.le_antisymm (String.not_lt.mp nh) (String.not_lt.mp h))
        constructor
        · apply List.pairwise_cons.mpr
          refine ⟨?_, s⟩
          intro z hz
          rcases (m z).mp hz with rfl | hz
          · exact rev
          · exact lt z hz
        · simp [m, or_left_comm]

def run (seen : Records) : Records → Except String Records
  | [] => .ok seen
  | x :: xs =>
    if seen.all (fun y => x.1 != y.1 || x == y)
    then run (put x seen) xs else .error x.1

theorem check_iff (x : Record) (seen : Records) :
    seen.all (fun y => x.1 != y.1 || x == y) ↔ Compatible x seen := by
  simp [Compatible]
  grind

theorem run_spec {seen xs out : Records} (sorted : Sorted seen)
    (ok : run seen xs = .ok out) :
    Sorted out ∧ ∀ z, z ∈ out ↔ z ∈ seen ∨ z ∈ xs := by
  induction xs generalizing seen with
  | nil => simp [run] at ok; subst out; simp [sorted]
  | cons x xs ih =>
    rw [run] at ok
    split at ok
    · next h =>
        obtain ⟨s, m⟩ := put_spec sorted ((check_iff x seen).mp h)
        obtain ⟨fin, mem⟩ := ih s ok
        exact ⟨fin, by simp only [mem, m, List.mem_cons]; grind⟩
    · contradiction

theorem complete {seen xs : Records} (sorted : Sorted seen)
    (ok : Agrees (seen ++ xs)) : ∃ out, run seen xs = .ok out := by
  induction xs generalizing seen with
  | nil => exact ⟨_, rfl⟩
  | cons x xs ih =>
    have h : Compatible x seen := fun y hy => ok x (by simp) y (by simp [hy])
    obtain ⟨s, m⟩ := put_spec sorted h
    rw [run, if_pos ((check_iff x seen).mpr h)]
    apply ih s
    have same (z : Record) : z ∈ put x seen ++ xs ↔ z ∈ seen ++ x :: xs := by
      simp only [List.mem_append, m, List.mem_cons]
      grind
    exact fun a ha b hb => ok a ((same a).mp ha) b ((same b).mp hb)

theorem agrees_of_sorted {xs : Records} (s : Sorted xs) : Agrees xs := by
  induction xs with
  | nil => simp [Agrees]
  | cons a xs ih =>
    obtain ⟨lt, tail⟩ := List.pairwise_cons.mp s
    intro x hx y hy eq
    rcases List.mem_cons.mp hx with rfl | mx <;> rcases List.mem_cons.mp hy with rfl | my
    · rfl
    · exact False.elim (String.lt_irrefl _ (eq ▸ lt y my))
    · exact False.elim (String.lt_irrefl _ (eq ▸ lt x mx))
    · exact ih tail x mx y my eq

theorem success_iff (xs : Records) : (∃ out, run [] xs = .ok out) ↔ Agrees xs := by
  constructor
  · rintro ⟨out, ok⟩
    obtain ⟨s, m⟩ := run_spec (by simp [Sorted]) ok
    exact fun x hx y hy => agrees_of_sorted s x ((m x).mpr (.inr hx))
      y ((m y).mpr (.inr hy))
  · exact complete (seen := []) (by simp [Sorted])

theorem sorted_ext {xs ys : Records} (s : Sorted xs) (t : Sorted ys)
    (same : ∀ z, z ∈ xs ↔ z ∈ ys) : xs = ys := by
  induction xs generalizing ys with
  | nil =>
    cases ys with
    | nil => rfl
    | cons y ys => exact (List.not_mem_nil ((same y).mpr (by simp))).elim
  | cons x xs ih =>
    cases ys with
    | nil => exact (List.not_mem_nil ((same x).mp (by simp))).elim
    | cons y ys =>
      obtain ⟨lt, tail⟩ := List.pairwise_cons.mp s
      obtain ⟨gt, rest⟩ := List.pairwise_cons.mp t
      have eq : x = y := by
        rcases List.mem_cons.mp ((same x).mp (by simp)) with eq | hx
        · exact eq
        rcases List.mem_cons.mp ((same y).mpr (by simp)) with eq | hy
        · exact eq.symm
        exact (String.lt_asymm (lt y hy) (gt x hx)).elim
      subst y
      congr 1
      apply ih tail rest
      intro z
      by_cases h : z = x
      · subst z
        have a : x ∉ xs := fun hx => String.lt_irrefl _ (lt x hx)
        have b : x ∉ ys := fun hx => String.lt_irrefl _ (gt x hx)
        simp [a,b]
      · simpa [h] using same z

-- Aliases and ordering can change the first error, but never the
-- canonical fingerprints of two successful resolutions.
theorem canonical {a b xs ys : Records} (ha : run [] a = .ok xs)
    (hb : run [] b = .ok ys) :
    xs = ys ↔ ∀ z, z ∈ a ↔ z ∈ b := by
  obtain ⟨s, m⟩ := run_spec (by simp [Sorted]) ha
  obtain ⟨t, n⟩ := run_spec (by simp [Sorted]) hb
  simp only [List.not_mem_nil, false_or] at m n
  constructor
  · intro h z
    rw [← m, ← n, h]
  · exact fun h => sorted_ext s t (fun z => (m z).trans ((h z).trans (n z).symm))

theorem run_append (seen xs ys : Records) :
    run seen (xs ++ ys) = (run seen xs).bind (fun out => run out ys) := by
  induction xs generalizing seen with
  | nil => rfl
  | cons x xs ih =>
    simp only [List.cons_append, run]
    split
    · apply ih
    · rfl

-- An accepted plan supplies the reference set. A second run over any
-- interleaving of aliases must both succeed and return the same map.
theorem matches_iff {plan saved : Records} (bound : run [] plan = .ok saved)
    (reads : Records) :
    (run [] reads).toOption = some saved ↔ ∀ z, z ∈ reads ↔ z ∈ plan := by
  constructor
  · intro h
    cases r : run [] reads with
    | error e => simp [r, Except.toOption] at h
    | ok out =>
      simp [r, Except.toOption] at h
      exact (canonical r bound).mp h
  · intro same
    have ok := (success_iff plan).mp ⟨saved, bound⟩
    have agree : Agrees reads := fun x hx y hy =>
      ok x ((same x).mp hx) y ((same y).mp hy)
    obtain ⟨out, r⟩ := (success_iff reads).mpr agree
    rw [r, (canonical r bound).mpr same]
    rfl

theorem first_conflict {seen xs : Records} {path : String}
    (failed : run seen xs = .error path) (later : Records) :
    run seen (xs ++ later) = .error path := by
  rw [run_append, failed]
  rfl

end HoiminOracle.ManagedEnvironment.Inputs
