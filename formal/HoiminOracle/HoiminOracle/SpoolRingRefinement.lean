import HoiminOracle.SpoolPartialWrite

namespace HoiminOracle.SpoolPartialWrite

open OutputRetention

-- Before the first wrap the cursor is at EOF, so this view also works
-- for a short file. At an exact boundary both zero and EOF give the file.
def view (r : Ring) : Chunk := r.file.drop r.position ++ r.file.take r.position

private theorem newest_drop (c : Nat) (xs : Chunk) :
    keepNewest c xs = xs.drop (xs.length - c) := by
  simp [keepNewest, List.reverse_take]

private theorem rotate_split (left right : Chunk) (n : Nat) (eq : left.length = n) :
    view ⟨left ++ right, n⟩ = right ++ left := by
  subst n
  simp [view]

private theorem overwrite_at (file data : Chunk) (pos : Nat) (inside : pos ≤ file.length) :
    overwrite file pos data = file.take pos ++ data ++ file.drop (pos + data.length) := by
  cases data <;> simp [overwrite, Nat.sub_eq_zero_of_le inside]

private theorem newest_append (c : Nat) (r : Ring) (chunk : Chunk)
    (small : chunk.length ≤ c) :
    keepNewest c (view r ++ chunk) =
      (view r).drop (r.file.length + chunk.length - c) ++ chunk := by
  have len : (view r).length = r.file.length := by
    simp [view]
    omega
  rw [newest_drop, List.length_append, List.drop_append_of_le_length (by omega), len]

private theorem no_wrap (c : Nat) (r : Ring) (data : Chunk) (valid : Valid c r)
    (fits : r.position + data.length < c) :
    view (commit c r data) = keepNewest c (view r ++ data) := by
  obtain ⟨bound, aligned, inside⟩ := valid
  have startEq := start_aligned c r.position data.length (by omega) (by omega)
  have before : r.position ≤ r.file.length := by
    by_cases lt : r.file.length < c
    · simp [aligned lt]
    · omega
  have small : data.length ≤ c := by omega
  have room : data.length ≤ c - r.position := by omega
  have pos : advance c r.position data.length = r.position + data.length := by
    rw [advance, ite_eq_right (by omega), Nat.mod_eq_of_lt fits]
  rw [newest_append _ _ _ small]
  simp only [commit, image, startEq, Nat.min_eq_right small, keepNewest_eq_self _ _ small,
    List.take_length, List.take_of_length_le room, List.drop_eq_nil_of_le room, pos,
    overwrite_at _ _ _ before, show ∀ xs : Chunk, overwrite xs 0 [] = xs from fun _ => rfl]
  rw [rotate_split _ _ _ (by simp [Nat.min_eq_left before])]
  by_cases lt : r.file.length < c
  · have zero : r.file.length + data.length - c = 0 := by have := aligned lt; omega
    simp [view, zero, aligned lt, List.drop_eq_nil_of_le (by omega : r.file.length ≤ r.file.length + data.length)]
  · have full : r.file.length = c := by omega
    have enough : data.length ≤ (r.file.drop r.position).length := by simp; omega
    simp only [view, full, Nat.add_sub_cancel_left, List.drop_append_of_le_length enough,
      List.drop_drop, List.append_assoc]

private def leading (file : Chunk) (pos : Nat) :=
  file.take pos ++ List.replicate (pos - file.length) 0

private theorem leading_length (file : Chunk) (pos : Nat) :
    (leading file pos).length = pos := by
  simp [leading]
  omega

private theorem wrapped_image (c : Nat) (r : Ring) (chunk : Chunk)
    (positive : 0 < c) (short : r.file.length ≤ c)
    (wrap : c ≤ start c r.position chunk.length + min c chunk.length) :
    view (commit c r chunk) =
      (leading r.file (start c r.position chunk.length)).drop
        (start c r.position chunk.length + min c chunk.length - c) ++ keepNewest c chunk := by
  let pos := start c r.position chunk.length
  let data := keepNewest c chunk
  let room := c - pos
  let left := leading r.file pos
  have inside : pos < c := start_bound _ _ _ positive
  have dlen : data.length = min c chunk.length := by simp [data, keepNewest]
  have llen : left.length = pos := leading_length _ _
  have fits : room ≤ data.length := by change c ≤ pos + _ at wrap; unfold room; omega
  have nonempty : (data.take room).isEmpty = false := by
    have n : 0 < (data.take room).length := by
      rw [List.length_take, Nat.min_eq_left fits]
      unfold room
      omega
    generalize data.take room = part at n ⊢
    cases part <;> simp_all
  have tail : (data.drop room).length = pos + min c chunk.length - c := by
    rw [List.length_drop, dlen]
    unfold room
    omega
  have covered : (data.drop room).length ≤ left.length := by omega
  have cursor : advance c r.position chunk.length = (data.drop room).length := by
    have add : advance c r.position chunk.length = advance c pos data.length := by
      unfold pos start
      rw [advance_assoc, dlen, show chunk.length - c + min c chunk.length = chunk.length by omega]
    rw [add, advance, ite_eq_right (by omega), Nat.mod_eq_sub_mod (by omega : c ≤ pos + data.length),
      Nat.mod_eq_of_lt (by omega : pos + data.length - c < c), tail, dlen]
  have headWrite : overwrite r.file pos (data.take room) = left ++ data.take room := by
    have done : r.file.length ≤ pos + (data.take room).length := by
      rw [List.length_take, Nat.min_eq_left fits]
      unfold room
      omega
    simp only [overwrite, nonempty, Bool.false_eq_true, ↓reduceIte, List.drop_eq_nil_of_le done,
      List.append_nil]
    rfl
  have file : image c r chunk (min c chunk.length) =
      data.drop room ++ (left.drop (data.drop room).length ++ data.take room) := by
    unfold image
    rw [List.take_of_length_le (show (keepNewest c chunk).length ≤ min c chunk.length by simp [keepNewest])]
    change overwrite (overwrite r.file pos (data.take room)) 0 (data.drop room) = _
    rw [headWrite, overwrite_at _ _ _ (Nat.zero_le _)]
    simp only [List.take_zero, List.nil_append, Nat.zero_add, List.drop_append_of_le_length covered]
  rw [commit, file, cursor, rotate_split _ _ _ rfl, List.append_assoc, List.take_append_drop, tail]

theorem commit_view (c : Nat) (r : Ring) (chunk : Chunk) (valid : Valid c r) :
    view (commit c r chunk) = keepNewest c (view r ++ chunk) := by
  by_cases zero : c = 0
  · have empty : r.file = [] := List.length_eq_zero_iff.mp (by have := valid.1; omega)
    simp [commit, image, view, zero, keepNewest, overwrite, empty]
  have positive : 0 < c := by omega
  by_cases small : chunk.length ≤ c
  · by_cases fits : r.position + chunk.length < c
    · exact no_wrap _ _ _ valid fits
    have eq := start_aligned _ _ _ small (valid.2.2 positive)
    have wrap : c ≤ start c r.position chunk.length + min c chunk.length := by omega
    rw [wrapped_image _ _ _ positive valid.1 wrap, eq, Nat.min_eq_right small,
      keepNewest_eq_self _ _ small, newest_append _ _ _ small]
    obtain ⟨bound, aligned, inside⟩ := valid
    by_cases short : r.file.length < c
    · simp [leading, view, aligned short]
    · have full : r.file.length = c := by omega
      have beyond : (r.file.drop r.position).length ≤ chunk.length := by simp; omega
      have le : r.position ≤ r.file.length := by have := inside positive; omega
      have shift : chunk.length - (r.file.length - r.position) =
          r.position + chunk.length - c := by omega
      rw [view, full, Nat.add_sub_cancel_left, List.drop_append, List.drop_eq_nil_of_le beyond,
        List.nil_append, List.length_drop, shift]
      simp [leading, Nat.sub_eq_zero_of_le le]
  · have wrap : c ≤ start c r.position chunk.length + min c chunk.length := by omega
    rw [wrapped_image _ _ _ positive valid.1 wrap, Nat.min_eq_left (by omega : c ≤ chunk.length),
      Nat.add_sub_cancel, List.drop_eq_nil_of_le (Nat.le_of_eq (leading_length _ _)), List.nil_append]
    rw [newest_drop, newest_drop, List.length_append, List.drop_append]
    have le : (view r).length ≤ (view r).length + chunk.length - c := by omega
    rw [List.drop_eq_nil_of_le le, List.nil_append]
    congr 1
    omega

theorem simulate (c maximum : Nat) (chunks : List Chunk) (r : Ring) (s : State)
    (valid : Valid c r) (ok : s.firstError = none)
    (cursor : r.position = s.position) (bytes : view r = s.stored) :
    let final := chunks.foldl (commit c) r
    let logical := run maximum c s chunks
    Valid c final ∧ final.position = logical.position ∧ view final = logical.stored := by
  induction chunks generalizing r s with
  | nil => exact ⟨valid, cursor, bytes⟩
  | cons data rest ih =>
    apply ih (commit c r data) (receive maximum c s data) (commit_valid _ _ _ valid)
    · exact ok
    · simp [commit, receive, cursor, ok]
    · rw [commit_view _ _ _ valid, bytes]
      simp [receive, ok]

def build (c : Nat) (chunks : List Chunk) : Ring := chunks.foldl (commit c) {}

private theorem empty_valid (c : Nat) : Valid c {} := by simp [Valid]

theorem build_valid (c : Nat) (chunks : List Chunk) : Valid c (build c chunks) :=
  (simulate c 0 chunks {} initial (empty_valid c) rfl rfl rfl).1

theorem physical_ring_refines_stream (c : Nat) (chunks : List Chunk) :
    view (build c chunks) = keepNewest c chunks.flatten ∧
    (build c chunks).position = advance c 0 chunks.flatten.length := by
  have sim := simulate c 0 chunks {} initial (empty_valid c) rfl rfl rfl
  exact ⟨sim.2.2.trans (successful_ring_refines_newest 0 c chunks),
    sim.2.1.trans (successful_position_tracks_all_bytes 0 c chunks)⟩

theorem failed_write_preserves_logical_bytes (c maximum : Nat) (before after : List Chunk)
    (data : Chunk) (code : Nat) :
    let logical := run maximum c initial before
    let failed := receiveFailure maximum logical data code
    let result := run maximum c failed after
    result.stored = view (build c before) ∧ result.firstError = some code ∧
      result.drainedChunks = before.length + 1 + after.length := by
  have sim := simulate c maximum before {} initial (empty_valid c) rfl rfl rfl
  have ok : (run maximum c initial before).firstError = none := run_firstError _ _ _ _
  have failed := receiveFailure_records_first_and_does_not_write maximum _ data code ok
  have rest := error_run_remains_error_and_drains maximum c _ after code failed.1
  refine ⟨(run_stored_after_error maximum c _ after code failed.1).trans
    (failed.2.1.trans sim.2.2.symm), rest.1, ?_⟩
  rw [rest.2, failed.2.2.2, run_drainedChunks]
  simp [initial]

end HoiminOracle.SpoolPartialWrite
