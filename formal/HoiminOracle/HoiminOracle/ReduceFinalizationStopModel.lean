namespace HoiminOracle.ReduceFinalizationStop

inductive Stops (α : Type) where
  | none
  | stopped (primary : α) (secondary : List α)

def record (stops : Stops α) (failure : Option α) : Stops α :=
  match failure, stops with
  | none, stops => stops
  | some failure, .none => .stopped failure []
  | some failure, .stopped primary secondary => .stopped primary (secondary ++ [failure])

def entries : Stops α → List α
  | .none => []
  | .stopped primary secondary => primary :: secondary

theorem record_preserves_all_diagnostics (stops : Stops α) (failure : Option α) :
    entries (record stops failure) = entries stops ++ failure.toList := by
  cases stops <;> cases failure <;> simp [record, entries]

theorem finalization_preserves_order (primary drain cleanup : Option α) :
    entries (record (record (record .none primary) drain) cleanup) =
      primary.toList ++ drain.toList ++ cleanup.toList := by
  rw [record_preserves_all_diagnostics, record_preserves_all_diagnostics,
    record_preserves_all_diagnostics]
  simp [entries, List.append_assoc]

theorem finalization_keeps_known_primary (primary : α) (drain cleanup : Option α) :
    record (record (.stopped primary []) drain) cleanup =
      .stopped primary (drain.toList ++ cleanup.toList) := by
  cases drain <;> cases cleanup <;> rfl

end HoiminOracle.ReduceFinalizationStop
