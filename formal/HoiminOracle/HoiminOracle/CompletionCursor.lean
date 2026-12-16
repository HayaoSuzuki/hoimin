import Std

namespace HoiminOracle.Completion

-- IDs start at one. Zero is the initially consumed sentinel.
structure Cursor where
  floor : Nat
  gaps : Nat → Bool

namespace Cursor

def consumed (c : Cursor) (id : Nat) : Prop := id ≤ c.floor ∨ c.gaps id = true

def Canonical (c : Cursor) (next : Nat) : Prop :=
  c.floor < next ∧ ∀ id, c.gaps id = true → c.floor + 1 < id ∧ id < next

-- Removing the immediate successor advances the floor by one. The bound
-- is the number of IDs remaining below next, not a fixed exploration depth.
def advance (c : Cursor) : Cursor :=
  ⟨c.floor + 1, fun n => c.gaps n && n != c.floor + 1⟩

def close : Nat → Cursor → Cursor
  | 0, c => c
  | fuel + 1, c => if c.gaps (c.floor + 1) then close fuel c.advance else c

def insert (c : Cursor) (next id : Nat) : Cursor :=
  if id = c.floor + 1 then
    close (next - id) ⟨id, c.gaps⟩
  else
    ⟨c.floor, fun n => c.gaps n || n == id⟩

private theorem advance_consumed {c : Cursor} (h : c.gaps (c.floor + 1) = true) (n : Nat) :
    c.advance.consumed n ↔ c.consumed n := by
  by_cases eq : n = c.floor + 1
  · subst n
    simp [advance, consumed, h]
  · simp only [advance, consumed, Bool.and_eq_true, bne_iff_ne]
    grind

private theorem close_consumed (fuel : Nat) (c : Cursor) (n : Nat) :
    (close fuel c).consumed n ↔ c.consumed n := by
  induction fuel generalizing c with
  | zero => rfl
  | succ fuel ih =>
    rw [close]
    split
    · rename_i h
      exact (ih c.advance).trans (advance_consumed h n)
    · rfl

theorem insert_consumed {c : Cursor} {next id : Nat} (n : Nat) :
    (c.insert next id).consumed n ↔ c.consumed n ∨ n = id := by
  unfold insert
  split
  · rw [close_consumed]
    simp only [consumed]
    grind
  · simp only [consumed, Bool.or_eq_true, beq_iff_eq, or_assoc]

private theorem close_canonical {next : Nat} (fuel : Nat) (c : Cursor)
    (below : c.floor < next)
    (range : ∀ id, c.gaps id = true → c.floor < id ∧ id < next)
    (enough : next ≤ c.floor + fuel) : (close fuel c).Canonical next := by
  induction fuel generalizing c with
  | zero => omega
  | succ fuel ih =>
    rw [close]
    split
    · rename_i h
      have bound := (range _ h).2
      apply ih c.advance bound
      · intro n hn
        simp only [advance, Bool.and_eq_true, bne_iff_ne] at hn ⊢
        have := range n hn.1
        omega
      · simp only [advance]
        omega
    · rename_i h
      refine ⟨below, ?_⟩
      intro n hn
      have := range n hn
      have ne : n ≠ c.floor + 1 := by
        rintro rfl
        contradiction
      omega

theorem insert_canonical {c : Cursor} {next id : Nat} (valid : c.Canonical next)
    (pending : ¬c.consumed id) (issued : id < next) :
    (c.insert next id).Canonical next := by
  have above : c.floor < id := Nat.lt_of_not_ge fun h => pending (.inl h)
  unfold insert
  split
  · apply close_canonical _ _ issued
    · intro n hn
      have := valid.2 n hn
      dsimp
      omega
    · dsimp
      omega
  · refine ⟨valid.1, ?_⟩
    intro n hn
    simp only [Bool.or_eq_true, beq_iff_eq] at hn
    rcases hn with h | rfl
    · exact valid.2 n h
    · dsimp
      omega

theorem prefix_iff {c : Cursor} {next : Nat} (valid : c.Canonical next) (n : Nat) :
    (∀ id, id ≤ n → c.consumed id) ↔ n ≤ c.floor := by
  constructor
  · intro all
    apply Nat.le_of_not_lt
    intro h
    rcases all (c.floor + 1) (by omega) with le | gap
    · omega
    · have := (valid.2 _ gap).1
      omega
  · exact fun bound _ h => .inl (Nat.le_trans h bound)

end Cursor
end HoiminOracle.Completion
