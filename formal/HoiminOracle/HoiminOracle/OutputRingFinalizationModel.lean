import HoiminOracle.OutputRetentionProofs

namespace HoiminOracle.OutputRingFinalization

open HoiminOracle.OutputRetention

/-- Reverse the parts divided by the write cursor, then reverse the file. -/
def rotate (left right : List ByteValue) : List ByteValue :=
  (left.reverse ++ right.reverse).reverse

theorem rotate_eq_logical_ring (left right : List ByteValue) :
    rotate left right = right ++ left := by
  simp [rotate, List.reverse_append]

theorem reverse_in_blocks (left middle right : List ByteValue) :
    (left ++ middle ++ right).reverse = right.reverse ++ middle.reverse ++ left.reverse := by
  simp [List.reverse_append, List.append_assoc]

def overlay (marker bytes : List ByteValue) : List ByteValue :=
  if marker.length < bytes.length then marker ++ bytes.drop marker.length else bytes

theorem overlay_preserves_length (marker bytes : List ByteValue) :
    (overlay marker bytes).length = bytes.length := by
  simp only [overlay]
  split
  · simp only [List.length_append, List.length_drop]
    omega
  · rfl

theorem finalize_matches_truncated_output (marker left right : List ByteValue) (observed : Nat)
    (truncated : (right ++ left).length < observed) :
    overlay marker (rotate left right) =
      finalBytesFromObserved marker (right ++ left).length observed (right ++ left) := by
  rw [rotate_eq_logical_ring]
  simp only [overlay, finalBytesFromObserved, Nat.not_le.mpr truncated, ite_false]
  split
  · rename_i fits
    rw [keepNewest, List.reverse_take, List.reverse_reverse, List.length_reverse,
      Nat.sub_sub_self (Nat.le_of_lt fits)]
  · exact (keepNewest_eq_self _ _ (Nat.le_refl _)).symm

/-- Each reversal reads and writes the same two disjoint blocks inside the spool. -/
theorem reversal_block_bounds (fileBytes left right width : Nat)
    (ordered : left ≤ right) (withinFile : right ≤ fileBytes)
    (widthFits : width ≤ (right - left) / 2) :
    left + width ≤ right - width ∧ right - width + width ≤ fileBytes := by
  omega

end HoiminOracle.OutputRingFinalization
