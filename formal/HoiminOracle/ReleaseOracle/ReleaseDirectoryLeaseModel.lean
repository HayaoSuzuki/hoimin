namespace ReleaseOracle.ReleaseDirectoryLease

inductive Key where
  | inventory
  | stage (slot : Nat)
  deriving DecidableEq

structure Target where
  key : Key
  generation : Nat
  deriving DecidableEq

/-- The kernel excludes holders of the same physical target. After waiting,
    the client must still check that the pathname resolves to that target. -/
def mayEnter (opened current : Target) (held : Option Target) : Prop :=
  opened = current ∧ held ≠ some opened

theorem same_inventory_refuses_second_holder (target : Target) :
    ¬ mayEnter target target (some target) := by
  simp [mayEnter]

theorem independent_stages_can_overlap (first second : Nat) (distinct : first ≠ second)
    (generation : Nat) :
    mayEnter ⟨.stage second, generation⟩ ⟨.stage second, generation⟩
      (some ⟨.stage first, generation⟩) := by
  simp [mayEnter, distinct]

theorem waiting_on_old_inode_does_not_authorize_new_stage (key : Key)
    (old new : Nat) (recreated : old ≠ new) (held : Option Target) :
    ¬ mayEnter ⟨key, old⟩ ⟨key, new⟩ held := by
  simp [mayEnter, recreated]

theorem reopening_after_retirement_can_enter (key : Key) (old new : Nat)
    (recreated : old ≠ new) :
    mayEnter ⟨key, new⟩ ⟨key, new⟩ (some ⟨key, old⟩) := by
  simp [mayEnter, recreated]

def splitTemporaryPermits (ownerTemp contenderTemp : Nat) : Prop :=
  ownerTemp ≠ contenderTemp

theorem split_temporary_keys_admit_a_second_holder (ownerTemp contenderTemp : Nat)
    (distinct : ownerTemp ≠ contenderTemp) (target : Target) :
    splitTemporaryPermits ownerTemp contenderTemp ∧ ¬ mayEnter target target (some target) :=
  ⟨distinct, same_inventory_refuses_second_holder target⟩

end ReleaseOracle.ReleaseDirectoryLease
