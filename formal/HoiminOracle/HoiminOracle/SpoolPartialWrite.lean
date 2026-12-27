import HoiminOracle.OutputRetentionProofs
import HoiminOracle.ReduceSpoolWriteBudgetModel
import HoiminOracle.SharedSpoolReservationsModel

namespace HoiminOracle.SpoolPartialWrite

open OutputRetention ReduceSpoolWriteBudget

-- A seek past EOF changes the extent only when at least one byte lands.
def overwrite (file : Chunk) (offset : Nat) (data : Chunk) : Chunk :=
  if data.isEmpty then file else
    file.take offset ++ List.replicate (offset - file.length) 0 ++
      data ++ file.drop (offset + data.length)

theorem overwrite_extent (file data : Chunk) (offset : Nat) :
    (overwrite file offset data).length =
      if data.length = 0 then file.length else max file.length (offset + data.length) := by
  cases data with
  | nil => simp [overwrite]
  | cons b rest =>
    simp [overwrite]
    omega

structure Ring where
  file : Chunk := []
  position : Nat := 0
  deriving Repr, DecidableEq

def Valid (c : Nat) (r : Ring) : Prop :=
  r.file.length ≤ c ∧ (r.file.length < c → r.position = r.file.length) ∧
    (0 < c → r.position < c)

def start (c pos size : Nat) : Nat := advance c pos (size - c)

-- The ring implementation skips the part of an oversized chunk that
-- cannot survive. The sink may accept any prefix of the remaining bytes.
def image (c : Nat) (r : Ring) (chunk : Chunk) (accepted : Nat) : Chunk :=
  let atByte := start c r.position chunk.length
  let data := (keepNewest c chunk).take accepted
  let room := c - atByte
  overwrite (overwrite r.file atByte (data.take room)) 0 (data.drop room)

theorem start_bound (c pos size : Nat) (positive : 0 < c) : start c pos size < c := by
  simp only [start, advance, Nat.ne_of_gt positive, ↓reduceIte]
  exact Nat.mod_lt _ positive

theorem start_aligned (c pos size : Nat) (small : size ≤ c) (inside : pos < c) :
    start c pos size = pos := by
  have positive : 0 < c := by omega
  simp [start, advance, Nat.ne_of_gt positive, Nat.sub_eq_zero_of_le small, Nat.mod_eq_of_lt inside]

theorem image_extent (c : Nat) (r : Ring) (chunk : Chunk) (accepted : Nat)
    (fits : accepted ≤ min c chunk.length) :
    (image c r chunk accepted).length =
      if accepted = 0 then r.file.length
      else max r.file.length (min c (start c r.position chunk.length + accepted)) := by
  have inside : c = 0 ∨ start c r.position chunk.length < c := by
    by_cases pos : 0 < c
    · exact Or.inr (start_bound _ _ _ pos)
    · exact Or.inl (by omega)
  simp only [image, overwrite_extent, List.length_take, List.length_drop, keepNewest,
    List.length_reverse]
  rw [Nat.min_eq_left fits]
  repeat' split
  all_goals omega

theorem partial_covered (c : Nat) (r : Ring) (chunk : Chunk) (accepted : Nat)
    (valid : Valid c r) (fits : accepted ≤ min c chunk.length) :
    r.file.length ≤ (image c r chunk accepted).length ∧
    (image c r chunk accepted).length ≤ r.file.length + growth c r.file.length chunk.length := by
  rw [image_extent _ _ _ _ fits, projected_extent _ _ _ valid.1]
  obtain ⟨bounded, aligned, inside⟩ := valid
  by_cases small : r.file.length + chunk.length < c
  · rw [start_aligned _ _ _ (by omega) (inside (by omega)), aligned (by omega)]
    split <;> omega
  · split <;> omega

theorem successful_extent (c : Nat) (r : Ring) (chunk : Chunk) (valid : Valid c r) :
    (image c r chunk (min c chunk.length)).length =
      r.file.length + growth c r.file.length chunk.length := by
  rw [image_extent _ _ _ _ (Nat.le_refl _), projected_extent _ _ _ valid.1]
  obtain ⟨bounded, aligned, inside⟩ := valid
  by_cases small : chunk.length ≤ c ∧ r.file.length < c
  · rw [start_aligned _ _ _ small.1 (inside (by omega)), aligned small.2]
    split <;> omega
  · split <;> omega

def commit (c : Nat) (r : Ring) (chunk : Chunk) : Ring :=
  ⟨image c r chunk (min c chunk.length), advance c r.position chunk.length⟩

theorem commit_valid (c : Nat) (r : Ring) (chunk : Chunk) (valid : Valid c r) :
    Valid c (commit c r chunk) := by
  simp only [Valid, commit, successful_extent c r chunk valid, projected_extent _ _ _ valid.1]
  refine ⟨Nat.min_le_left _ _, ?_, ?_⟩
  · intro partialFile
    have inside : r.file.length + chunk.length < c := by omega
    rw [advance, ite_eq_right (by omega), valid.2.1 (by omega), Nat.mod_eq_of_lt inside]
    omega
  · intro positive
    rw [advance, ite_eq_right (by omega)]
    exact Nat.mod_lt _ positive

-- Measured ownership includes the original file. Replacing that
-- extent by any landed prefix preserves both strict admission bounds.
theorem partial_within_limits (c : Nat) (r : Ring) (data : Chunk) (accepted : Nat)
    (valid : Valid c r) (fits : accepted ≤ min c data.length)
    (limit upper measured next reserve available : Nat)
    (included : r.file.length ≤ measured) (bounded : measured ≤ upper)
    (owned : ReduceOwnedWriteBudget.admit limit upper (growth c r.file.length data.length)
      (some measured) = some next)
    (free : ReduceCopyReserve.permits reserve available (growth c r.file.length data.length) = true) :
    let extent := (image c r data accepted).length
    measured - r.file.length + extent < limit ∧
      reserve < available - (extent - r.file.length) := by
  have room := admitted_growth_preserves_both_limits c r.file.length data.length
    limit upper measured next reserve available bounded owned free
  have charged := partial_covered c r data accepted valid fits
  dsimp only
  omega

open SharedSpoolReservations

def pending (c : Nat) (r : Ring) (data : Chunk) (acknowledged : Bool) : Nat :=
  let bytes := growth c r.file.length data.length
  release bytes bytes (if acknowledged then .flushed else .unconfirmed)

theorem pending_covers_every_unconfirmed_prefix (c : Nat) (r : Ring) (data : Chunk)
    (accepted : Nat) (valid : Valid c r) (fits : accepted ≤ min c data.length) :
    (image c r data accepted).length - r.file.length ≤ pending c r data false := by
  have covered := partial_covered c r data accepted valid fits
  simp only [pending, release, Bool.false_eq_true, ↓reduceIte]
  omega

theorem confirmed_extent_and_charge (c : Nat) (r : Ring) (data : Chunk) (valid : Valid c r) :
    (commit c r data).file.length + pending c r data true = r.file.length + pending c r data false := by
  simp [commit, successful_extent c r data valid, pending, release]

end HoiminOracle.SpoolPartialWrite
