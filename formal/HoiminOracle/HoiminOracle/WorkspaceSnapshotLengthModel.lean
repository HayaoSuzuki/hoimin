namespace HoiminOracle.WorkspaceSnapshotLength

structure Restore where
  written : Nat
  restored : Bool
  deriving DecidableEq

/-- `opened` is the size sampled on the retained source descriptor.
`actual` is the number of bytes available to the subsequent read. -/
def restore (expected opened actual : Nat) : Restore :=
  if opened ≠ expected then ⟨0, false⟩
  else ⟨min expected actual, decide (expected = actual)⟩

theorem writes_at_most_manifest_length (expected opened actual : Nat) :
    (restore expected opened actual).written ≤ expected := by
  unfold restore
  split
  · exact Nat.zero_le _
  · exact Nat.min_le_left ..

theorem precheck_rejects_before_writing (expected opened actual : Nat) (changed : opened ≠ expected) :
    restore expected opened actual = ⟨0, false⟩ := by
  simp [restore, changed]

theorem success_requires_exact_length (expected opened actual : Nat) :
    (restore expected opened actual).restored = true ↔ opened = expected ∧ actual = expected := by
  by_cases matchSize : opened = expected <;> simp [restore, matchSize, eq_comm]

theorem rewinding_reuses_manifest_bound (expected opened comparison restoration : Nat) :
    (restore expected opened comparison).written ≤ expected ∧
    (restore expected opened restoration).written ≤ expected :=
  ⟨writes_at_most_manifest_length .., writes_at_most_manifest_length ..⟩

example : restore 9 9 13 ≠ ⟨13, true⟩ := by decide
example : restore 9 9 5 ≠ ⟨5, true⟩ := by decide

end HoiminOracle.WorkspaceSnapshotLength
