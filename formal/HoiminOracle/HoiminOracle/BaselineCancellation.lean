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

-- Every complete line on the wire belongs to the original stream,
-- with the very same offset, bytes and decoded text. This includes a
-- line that reached the sink before its flush or join failed.
theorem delivered_prefix (reads : List Bytes) (missing : Nat) (retained : UInt64)
    (legal : Legal reads) (account : retained.toNat = reads.flatten.length + missing)
    (actions : List Action) :
    ∃ r, run 0 retained [] reads = some r ∧
      let s := runActions (initial (plan r)) actions
      s.done.filterMap body <+: (visible s).filterMap body ∧
      (visible s).filterMap body <+: (stream (missing == 0) 0 [] reads).events ∧
      (visible s).filterMap readChunk = s.done.filterMap readChunk := by
  obtain ⟨r, ran, _, bodies, _⟩ := plan_exact _ _ _ legal account
  let s := runActions (initial (plan r)) actions
  have eq : sequence s = plan r := (progress (initial (plan r)) actions).1
  obtain ⟨left, right, _⟩ := visible_bounds s
  rw [eq] at right
  refine ⟨r, ran, left.filterMap body, ?_, visible_reads _ (coherent _ _)⟩
  rw [← bodies]
  exact right.filterMap body

theorem finish_complete (reads : List Bytes) (retained : UInt64)
    (legal : Legal reads) (account : retained.toNat = reads.flatten.length) :
    ∃ r, run 0 retained [] reads = some r ∧
      let s := runActions (initial (plan r)) ((plan r).flatMap finish)
      s.todo = [] ∧ consumed s.done = reads.flatten ∧
      ((visible s).filterMap body).flatMap Entry.text = decode reads.flatten := by
  obtain ⟨r, ran, chunks, bodies, _⟩ := plan_exact reads 0 retained legal account
  have nonempty : Operation.read [] ∉ plan r := by
    intro h
    have found : [] ∈ (plan r).filterMap readChunk := List.mem_filterMap.mpr ⟨_, h, rfl⟩
    simp [chunks] at found
    have := (legal [] found).1
    simp at this
  have reaches := finish_prefix [] (plan r) [] nonempty
  simp only [List.append_nil, List.nil_append] at reaches
  refine ⟨r, ran, ?_⟩
  simp only [initial, reaches, visible, Phase.frame, consumed, bodies, ↓reduceIte,
    reduceCtorEq, beq_self_eq_true]
  exact ⟨trivial, (complete reads).2.1, (complete reads).2.2.1⟩

end HoiminOracle.BaselineOutput.Delivery
