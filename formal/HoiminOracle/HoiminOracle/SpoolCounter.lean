import HoiminOracle.SpoolFinalization

namespace HoiminOracle.SpoolCounter

open OutputRetention SpoolPartialWrite SpoolReversal

structure Count where
  observed : Nat
  truncated : Bool
  deriving DecidableEq, Repr

-- Only the model knows the uncapped total.
def reference (maximum capacity total : Nat) : Count :=
  ⟨min maximum total, decide (capacity < total)⟩

-- Test the remaining space before saturating the sum. An empty chunk
-- after overflow must never clear the earlier truncation decision.
def add (maximum capacity : Nat) (count : Count) (amount : Nat) : Count :=
  ⟨saturatingAdd maximum count.observed amount,
    count.truncated || decide (capacity - count.observed < amount)⟩

theorem add_exact (maximum capacity total amount : Nat) (fits : capacity ≤ maximum) :
    add maximum capacity (reference maximum capacity total) amount =
      reference maximum capacity (total + amount) := by
  simp only [add, reference, saturatingAdd, Count.mk.injEq]
  constructor
  · omega
  · change (decide (capacity < total) || decide (capacity - min maximum total < amount)) =
      decide (capacity < total + amount)
    apply Bool.eq_iff_iff.mpr
    simp
    omega

theorem fold_exact (maximum capacity total : Nat) (amounts : List Nat)
    (fits : capacity ≤ maximum) :
    amounts.foldl (add maximum capacity) (reference maximum capacity total) =
      reference maximum capacity (total + amounts.sum) := by
  induction amounts generalizing total with
  | nil => simp
  | cons n rest ih =>
    rw [List.foldl_cons, add_exact _ _ _ _ fits, ih, List.sum_cons, Nat.add_assoc]

def collect (maximum capacity : Nat) (chunks : List Chunk) : Count :=
  (chunks.map List.length).foldl (add maximum capacity) ⟨0, false⟩

theorem collect_exact (maximum capacity : Nat) (chunks : List Chunk) (fits : capacity ≤ maximum) :
    collect maximum capacity chunks = reference maximum capacity chunks.flatten.length := by
  simpa [collect, reference] using fold_exact maximum capacity 0 (chunks.map List.length) fits

theorem finish_all_streams (maximum capacity block : Nat) (marker : Chunk) (chunks : List Chunk)
    (fits : capacity ≤ maximum) (positive : 0 < block) :
    let count := collect maximum capacity chunks
    count.observed = (run maximum capacity initial chunks).observed ∧
    min count.observed capacity = min capacity chunks.flatten.length ∧
    finishByFlag block capacity count.truncated marker (build capacity chunks) =
      some (finalBytes marker capacity chunks.flatten) := by
  rw [collect_exact _ _ _ fits]
  simp only [reference, successful_observed_saturates, true_and]
  refine ⟨by omega, ?_⟩
  have result := finish_refines_stream block chunks.flatten.length capacity positive marker
    chunks (Or.inr (Nat.le_refl _))
  simpa only [successful_observed_saturates, Nat.min_self, finish] using result

-- The existing output reference carries two saturated counts. Determine
-- exactly what the baseline diagnostic can infer from them.
def evidence (maximum observed retained : Nat) : Option Bool :=
  if observed = maximum ∧ retained = maximum then none
  else some (decide (retained < observed))

def summary (maximum capacity total : Nat) : Nat × Nat :=
  (min maximum total, min capacity total)

theorem diagnostic_sound (maximum capacity total : Nat) (fits : capacity ≤ maximum) :
    let p := summary maximum capacity total
    evidence maximum p.1 p.2 =
      if capacity = maximum ∧ maximum ≤ total then none else some (decide (capacity < total)) := by
  dsimp only [summary]
  unfold evidence
  split <;> split
  · rfl
  · omega
  · omega
  · congr 1
    apply Bool.eq_iff_iff.mpr
    simp
    omega

theorem ambiguous_iff (maximum capacity total : Nat) (fits : capacity ≤ maximum) :
    let p := summary maximum capacity total
    evidence maximum p.1 p.2 = none ↔
      ∃ left right, summary maximum capacity left = p ∧ summary maximum capacity right = p ∧
        left ≤ capacity ∧ capacity < right := by
  dsimp only
  rw [diagnostic_sound maximum capacity total fits]
  simp only [summary, Prod.mk.injEq]
  split
  · exact ⟨fun _ => ⟨maximum, maximum + 1, by omega⟩, fun _ => rfl⟩
  · constructor
    · intro bad; contradiction
    · rintro ⟨l, r, h⟩
      omega

theorem scaled_wrap_fixed :
    let chunks := [[1, 2, 3], [4], []]
    let count := collect 3 3 chunks
    count = ⟨3, true⟩ ∧
    finishByFlag 1 3 count.truncated [] (build 3 chunks) = some [2, 3, 4] := by
  exact ⟨by decide +kernel, (finish_all_streams 3 3 1 [] _ (by decide) (by decide)).2.2⟩

end HoiminOracle.SpoolCounter
