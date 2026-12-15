import HoiminOracle.SpoolWords
import HoiminOracle.OutputRetentionCases

namespace HoiminOracle.SpoolCounter

open OutputRetention

structure Input where
  capacity : Nat
  amounts : List Nat

-- Lengths are arithmetic inputs, never allocation requests.
def inputs : List Input :=
  let m := u64Maximum
  let amounts := [
    [m, 1, 0], [m - 2, 2, 0, 1, 0], [m - 2, 8, 0, 2], [m - 1, 0, 1, 0],
    [0, 1, 0, 1, 0, 1, 0, 1, 0], [m, m, m, 0], [m / 2, m / 2, 1, 1, 0],
    [0, 35, 1, 0, m - 36, 1]]
  [m, m - 1, m - 2, m / 2, 36, 35, 3, 1, 0].flatMap fun c => amounts.map (Input.mk c)

structure Prediction where
  observed : Nat
  retained : Nat
  position : Nat
  truncated : Bool
  diagnostic : Option Bool
  deriving DecidableEq

-- Derive expected values directly from the mathematical sum. The
-- implementation only sees the next increment and its bounded state.
def predict (c total : Nat) : Prediction :=
  let p := summary u64Maximum c total
  ⟨p.1, p.2, advance c 0 total, decide (c < total), evidence u64Maximum p.1 p.2⟩

def history (c total : Nat) : List Nat → List Prediction
  | [] => [predict c total]
  | n :: rest => predict c total :: history c (total + n) rest

theorem prediction_matches_fold (c : Nat) (ns : List Nat) (fits : c ≤ u64Maximum) :
    let p := predict c ns.sum
    let count := ns.foldl (add u64Maximum c) ⟨0, false⟩
    p.observed = count.observed ∧ p.retained = min count.observed c ∧
    p.truncated = count.truncated ∧ p.position = ns.foldl (advance c) 0 := by
  have eq := fold_exact u64Maximum c 0 ns fits
  simp only [reference, Nat.min_zero, Nat.not_lt_zero, decide_false, Nat.zero_add] at eq
  have cursor (pos : Nat) (xs : List Nat) (start : advance c pos 0 = pos) :
      xs.foldl (advance c) pos = advance c pos xs.sum := by
    induction xs generalizing pos with
    | nil => exact start.symm
    | cons n rest ih =>
      rw [List.foldl_cons, ih _ (by rw [advance_assoc, Nat.add_zero]), advance_assoc, List.sum_cons]
  simp only [predict, summary, eq, cursor 0 ns (by simp [advance]), true_and, and_true]
  omega

-- Reject an unrepresentable input before converting it to UInt64.
private def replay (c : UInt64) (s : Word.State) (ns : List Nat)
    (predictions : List Prediction) : Bool :=
  match predictions with
  | [] => false
  | p :: rest =>
    let matchesState := p.observed == s.observed.toNat &&
      p.retained == min s.observed.toNat c.toNat && p.truncated == s.truncated &&
      p.position == s.position.toNat
    matchesState && match ns with
      | [] => rest.isEmpty
      | n :: tail => n ≤ u64Maximum && replay c (Word.step c s (UInt64.ofNat n)) tail rest
termination_by ns.length

def wordCheck (i : Input) : Bool :=
  i.capacity ≤ u64Maximum &&
    replay (UInt64.ofNat i.capacity) {} i.amounts (history i.capacity 0 i.amounts)

def sensitivity : Bool :=
  let m := u64Maximum
  let exactFill := predict m m
  let over := predict m (m + 1)
  let sticky := [m, 1, 0].foldl (add m m) ⟨0, false⟩
  !wordCheck ⟨m + 1, []⟩ && !wordCheck ⟨m, [m + 1]⟩ &&
    exactFill.observed == over.observed && exactFill.retained == over.retained &&
    !exactFill.truncated && over.truncated && sticky.truncated &&
    (decide (over.observed > m) != over.truncated) &&
    exactFill.diagnostic.isNone && over.diagnostic.isNone &&
    (predict (m - 1) m).diagnostic == some true && (predict 35 35).diagnostic == some false

theorem detects_count_only_decision : sensitivity = true := by decide +kernel

end HoiminOracle.SpoolCounter
