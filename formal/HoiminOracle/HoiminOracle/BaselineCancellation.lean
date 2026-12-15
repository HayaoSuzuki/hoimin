import HoiminOracle.BaselineDelivery

namespace HoiminOracle.BaselineOutput.Delivery

open Loop

theorem visible_reads (s : State) (ok : Coherent s) :
    (visible s).filterMap readChunk = s.done.filterMap readChunk := by
  unfold visible
  split
  · rename_i full
    rw [List.filterMap_append]
    cases h : s.todo with
    | nil => simp
    | cons op rest =>
      cases op with
      | read =>
        simp [Coherent, h] at ok
        rcases ok with eq | eq <;> simp [eq, Phase.frame] at full
      | _ => simp [readChunk]
  · rfl

-- Dropping the stream future leaves a possibly live blocking task.
-- No driver transition can submit the next operation or join that task.
theorem frozen (s : State) (gone : s.live = false) (events : List Action) :
    let t := runActions s events
    t.done = s.done ∧ t.todo = s.todo ∧ t.live = false := by
  induction events generalizing s with
  | nil => exact ⟨rfl, rfl, gone⟩
  | cons a events ih =>
    have next : (step s a).live = false := by cases a <;> simp [step, gone]
    obtain ⟨done, todo, last⟩ := ih _ next
    exact ⟨done.trans (by cases a <;> simp [step, gone]),
      todo.trans (by cases a <;> simp [step, gone]), last⟩

theorem after_cancel (ops : List Operation) (before after : List Action) :
    let first := runActions (initial ops) before
    let last := runActions (initial ops) (before ++ .cancel :: after)
    last.done = first.done ∧ last.todo = first.todo ∧
      (visible last).filterMap readChunk = (visible first).filterMap readChunk ∧
      visible first <+: visible last ∧ (visible last).length ≤ (visible first).length + 1 := by
  let first := runActions (initial ops) before
  let last := runActions (initial ops) (before ++ .cancel :: after)
  have eq : last = runActions (step first .cancel) after := by
    simp [last, first, runActions]
  have done : last.done = first.done := by rw [eq]; exact (frozen _ rfl after).1
  have todo : last.todo = first.todo := by rw [eq]; exact (frozen _ rfl after).2.1
  refine ⟨done, todo, ?_, ?_, ?_⟩
  · rw [visible_reads _ (coherent _ _), visible_reads _ (coherent _ _), done]
  · change visible first <+: visible last
    rw [eq]
    exact (progress (step first .cancel) after).2.2
  · have len := (visible_bounds first).1.length_le
    have bound := (visible_bounds last).2.2
    rw [done] at bound
    change (visible last).length ≤ (visible first).length + 1
    omega

theorem schedule_bound (reads : List Bytes) (retained : UInt64) (r : Result)
    (ok : run 0 retained [] reads = some r) (events : List Action) :
    let s := runActions (initial (plan r)) events
    ∃ pending, consumed s.done ++ pending = incoming s.done ∧ pending.length ≤ 16387 ∧
      (pending.length ≤ 3 ∨ ∃ e tail, s.todo = .body e :: tail) := by
  let s := runActions (initial (plan r)) events
  have whole : s.done ++ s.todo = plan r := (progress (initial (plan r)) events).1
  obtain ⟨pending, buffered, eq⟩ := Buffered.cut s.done s.todo [] (whole ▸ plan_buffered _ _ _ ok)
  exact ⟨pending, eq, Buffered.bound _ _ buffered⟩

theorem stopped (s : State) (frame : Frame) (failed : s.phase = .stopped frame)
    (events : List Action) :
    let t := runActions s events
    t.done = s.done ∧ t.todo = s.todo ∧ t.phase = .stopped frame := by
  induction events generalizing s with
  | nil => exact ⟨rfl, rfl, failed⟩
  | cons a events ih =>
    have same : (step s a).done = s.done ∧ (step s a).todo = s.todo ∧
        (step s a).phase = .stopped frame := by
      cases a <;> simp [step, failed, worker, poll]
      cases h : s.todo <;> simp [failed, h]
    obtain ⟨done, todo, last⟩ := ih _ same.2.2
    exact ⟨done.trans same.1, todo.trans same.2.1, last⟩

-- A witness that every non-failing schedule of operations can finish.
def finish : Operation → List Action
  | .read _ => [.poll]
  | _ => [.poll, .start, .line, .flush, .poll]

theorem finish_prefix (done ops rest : List Operation) (valid : .read [] ∉ ops) :
    runActions {done, todo := ops ++ rest} (ops.flatMap finish) =
      {done := done ++ ops, todo := rest} := by
  induction ops generalizing done with
  | nil => simp [runActions]
  | cons op ops ih =>
    have head : op ≠ .read [] := by rintro rfl; simp at valid
    have tail : .read [] ∉ ops := fun h => valid (List.mem_cons_of_mem _ h)
    have one : runActions {done, todo := op :: (ops ++ rest)} (finish op) =
        {done := done ++ [op], todo := ops ++ rest} := by
      cases op with
      | read chunk => cases chunk <;> first | contradiction | rfl
      | _ => rfl
    rw [List.cons_append, List.flatMap_cons, runActions, List.foldl_append]
    change runActions (runActions _ _) _ = _
    rw [one, ih _ tail]
    simp

theorem pending_insertion (s : State) (before after : List Action) :
    runActions s (before ++ .pending :: after) = runActions s (before ++ after) := by
  simp [runActions, List.foldl_append, pending_identity]

end HoiminOracle.BaselineOutput.Delivery
