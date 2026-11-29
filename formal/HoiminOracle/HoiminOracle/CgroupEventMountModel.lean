namespace HoiminOracle.CgroupEventMount

inductive CounterMode | tree | local
  deriving DecidableEq

inductive Event | absent | atRoot | atDescendant
  deriving DecidableEq

def rootIncrement : CounterMode → Event → Bool
  | _, .absent => false
  | _, .atRoot => true
  | .tree, .atDescendant => true
  | .local, .atDescendant => false

def usable (memoryLocal pidsLocal : Bool) : Bool := !memoryLocal && !pidsLocal

theorem local_root_snapshot_cannot_distinguish_a_descendant_event :
    rootIncrement .local .atDescendant = rootIncrement .local .absent := rfl

theorem hierarchical_root_snapshot_keeps_descendant_evidence :
    rootIncrement .tree .atDescendant = true := rfl

theorem declared_local_mode_prevents_hard_admission (memoryLocal pidsLocal : Bool)
    (admitted : usable memoryLocal pidsLocal = true) :
    memoryLocal = false ∧ pidsLocal = false := by
  revert admitted
  cases memoryLocal <;> cases pidsLocal <;> decide

end HoiminOracle.CgroupEventMount
