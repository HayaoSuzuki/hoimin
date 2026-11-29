namespace HoiminOracle.CgroupCloseAccounting

inductive Sample | unchanged | memory | processes | unreadable
  deriving DecidableEq, BEq

structure Root where
  active : Bool
  sample : Sample

def record (root : Root) : Option Sample :=
  if root.active && root.sample != .unreadable then some root.sample else none

def fails (root : Root) : Bool := root.active && root.sample == .unreadable

def sweep : List Root → List (Option Sample) × Bool
  | [] => ([], false)
  | root :: others =>
    let later := sweep others
    (record root :: later.1, fails root || later.2)

theorem sweep_records_every_readable_root (roots : List Root) :
    (sweep roots).1 = roots.map record := by
  induction roots with
  | nil => rfl
  | cons root others ih => simp [sweep, ih]

theorem sweep_retains_accounting_error (roots : List Root) :
    (sweep roots).2 = roots.any fails := by
  induction roots with
  | nil => rfl
  | cons root others ih => simp [sweep, ih]

theorem active_fault_cannot_discard_a_later_memory_event :
    sweep [⟨true, .unreadable⟩, ⟨true, .memory⟩] = ([none, some .memory], true) := rfl

end HoiminOracle.CgroupCloseAccounting
