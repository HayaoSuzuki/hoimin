import HoiminOracle.CandidateDispatch

namespace HoiminOracle.CandidateDispatch

variable {p : Plan} {s : State} {records applied : List Nat} {e : Event} {c : Change}

private theorem fold_mem (id : Nat) (xs acc : List Nat) :
    id ∈ xs.foldl insertFirst acc ↔ id ∈ acc ∨ id ∈ xs := by
  induction xs generalizing acc with
  | nil => simp
  | cons x xs ih =>
    rw [List.foldl_cons, ih]
    by_cases found : x ∈ acc
    · simp [insertFirst, found]
      grind
    · simp [insertFirst, found, or_assoc]

theorem mem_firsts (id : Nat) (xs : List Nat) :
    id ∈ firsts xs ↔ id ∈ xs := by
  simpa [firsts] using fold_mem id xs []

private theorem fold_nodup (xs acc : List Nat) (unique : acc.Nodup) :
    (xs.foldl insertFirst acc).Nodup := by
  induction xs generalizing acc with
  | nil => exact unique
  | cons x xs ih =>
    apply ih
    by_cases found : x ∈ acc
    · simpa [insertFirst, found] using unique
    · simp [insertFirst, found, List.nodup_append, unique]
      grind

theorem firsts_nodup (xs : List Nat) : (firsts xs).Nodup :=
  fold_nodup xs [] (by simp)

theorem firsts_snoc (xs : List Nat) (id : Nat) :
    firsts (xs ++ [id]) = if id ∈ xs then firsts xs else firsts xs ++ [id] := by
  simp only [firsts, List.foldl_append, List.foldl_cons, List.foldl_nil, insertFirst]
  simp [fold_mem]

theorem priority_nodup (plan : Plan) : plan.priority.Nodup := by
  unfold Plan.priority
  split
  · exact (List.mergeSort_perm _ _).nodup_iff.mpr (firsts_nodup _)
  · exact firsts_nodup _

theorem priority_mem (plan : Plan) (id : Nat) :
    id ∈ plan.priority ↔ id ∈ plan.requested := by
  unfold Plan.priority
  split <;> simp [List.mem_mergeSort, mem_firsts]

theorem explicit_sorted (h : p.mode = .explicitIds) :
    p.priority.Pairwise (· ≤ ·) := by
  have sorted := List.pairwise_mergeSort (le := fun a b : Nat => decide (a ≤ b))
    (fun a b c ab bc => by simp at ab bc ⊢; exact Nat.le_trans ab bc)
    (fun a b => by simp; exact Nat.le_total _ _) (firsts p.requested)
  simpa [Plan.priority, h] using sorted

theorem missing_first (plan : Plan) (seen : List Nat) (id : Nat) :
    plan.missing seen = some id ↔ id ∉ seen ∧
      ∃ before after, plan.priority = before ++ id :: after ∧ ∀ n ∈ before, n ∈ seen := by
  simp [Plan.missing, List.find?_eq_some_iff_append]

theorem all_found (plan : Plan) (seen : List Nat) :
    plan.missing seen = none ↔ ∀ n ∈ plan.requested, n ∈ seen := by
  simp [Plan.missing, List.find?_eq_none, priority_mem]

def discovered (plan : Plan) (xs : List Nat) : List Nat :=
  firsts (xs.filter fun id => decide (id ∈ plan.requested))

theorem discovered_mem (plan : Plan) (xs : List Nat) (id : Nat) :
    id ∈ discovered plan xs ↔ id ∈ xs ∧ id ∈ plan.requested := by
  simp [discovered, mem_firsts]

private theorem discovered_snoc (plan : Plan) (xs : List Nat) (id : Nat) :
    discovered plan (xs ++ [id]) =
      if id ∈ plan.requested ∧ id ∉ discovered plan xs
      then discovered plan xs ++ [id] else discovered plan xs := by
  by_cases wanted : id ∈ plan.requested
  · by_cases seen : id ∈ xs <;>
      simp [discovered, wanted, List.filter_append, firsts_snoc, mem_firsts, seen]
  · simp [discovered, wanted, List.filter_append]

private theorem found_step (found : s.found = discovered p records)
    (ran : step p s e = some c) :
    c.state.found = discovered p (records ++ supplied e) := by
  cases e with
  | supply id =>
    rw [supplied, discovered_snoc, ← found]
    cases phase : s.phase <;> simp only [step, phase] at ran
    all_goals
      repeat' split at ran
      all_goals cases ran <;> simp_all
  | _ =>
    simp only [supplied, List.append_nil, ← found]
    cases phase : s.phase <;> simp only [step, phase] at ran
    all_goals
      repeat' split at ran
      all_goals cases ran <;> rfl

theorem Path.found (path : Path p s records applied) :
    s.found = discovered p records := by
  induction path with
  | start => rfl
  | next _ ran ih => exact found_step ih ran

def Valid (plan : Plan) (state : State) (sent : List Nat) : Prop :=
  match state.phase with
  | .scanning => sent = if plan.mode = .ordered then [] else state.found
  | .applying id => plan.mode = .explicitIds ∧ sent = state.found ∧
      ∃ prior, sent = prior ++ [id]
  | .fetching id rest => plan.mode = .ordered ∧ plan.missing state.found = none ∧
      sent ++ (id :: rest) = plan.priority
  | .finished => plan.missing state.found = none ∧
      sent = if plan.mode = .ordered then plan.priority else state.found

private theorem valid_fetch {seen rest : List Nat} (ordered : p.mode = .ordered)
    (ready : p.missing seen = none) (order : applied ++ rest = p.priority) :
    Valid p ⟨seen, fetch rest⟩ applied := by
  cases rest <;> simp [Valid, fetch, ordered, ready] at order ⊢ <;> exact order

private theorem valid_step (h : Valid p s applied) (ran : step p s e = some c) :
    Valid p c.state (applied ++ c.dispatch.toList) := by
  rcases s with ⟨seen, phase⟩
  cases phase <;> cases e <;> simp only [step] at ran <;> try contradiction
  · rename_i id
    split at ran
    · split at ran
      · rename_i explicitMode
        cases ran
        simp [Valid, explicitMode] at h ⊢
        exact h
      · rename_i ordered
        cases ran
        simpa [Valid, ordered] using h
    · cases ran
      simpa using h
  · split at ran
    · cases ran
      simpa using h
    · rename_i ready
      cases ran
      by_cases ordered : p.mode = .ordered
      · simp [Valid, ordered] at h
        subst applied
        simp only [ordered, ite_true, Option.toList_none, List.append_nil]
        exact valid_fetch ordered ready (List.nil_append _)
      · simpa [Valid, ordered, ready] using h
  · cases ran
    simpa using h
  · cases ran
    simp only [Valid] at h
    simp [Valid, h.1, h.2.1]
  · cases ran
    simpa using h
  · split at ran
    · cases ran
      simp only [Valid] at h
      apply valid_fetch h.1 h.2.1
      simpa using h.2.2
    · cases ran
      simpa using h

theorem Path.valid (path : Path p s records applied) : Valid p s applied := by
  induction path with
  | start => simp [Valid]
  | next _ ran ih => exact valid_step ih ran

theorem explicit_order (path : Path p s records applied) (mode : p.mode = .explicitIds) :
    applied = discovered p records := by
  have h := path.valid
  rw [← path.found]
  cases phase : s.phase <;> simp [Valid, phase, mode] at h <;> grind

theorem ordered_prefix (path : Path p s records applied) (mode : p.mode = .ordered) :
    ∃ rest, applied ++ rest = firsts p.requested := by
  have h := path.valid
  cases phase : s.phase <;> simp [Valid, phase, mode, Plan.priority] at h
  · exact ⟨firsts p.requested, by simp [h]⟩
  · exact ⟨_, h.2⟩
  · exact ⟨[], by simp [h.2]⟩

theorem at_most_once (path : Path p s records applied) : applied.Nodup := by
  cases mode : p.mode with
  | explicitIds => rw [explicit_order path mode]; exact firsts_nodup _
  | ordered =>
    obtain ⟨rest, eq⟩ := ordered_prefix path mode
    have unique := firsts_nodup p.requested
    rw [← eq] at unique
    exact (List.nodup_append.mp unique).1

theorem finished_exact (path : Path p s records applied) (done : s.phase = .finished) :
    (∀ id ∈ p.requested, id ∈ records) ∧
    (∀ id, id ∈ applied ↔ id ∈ p.requested) ∧
    (p.mode = .ordered → applied = firsts p.requested) := by
  have h := path.valid
  simp only [Valid, done, all_found] at h
  have complete (id : Nat) (want : id ∈ p.requested) : id ∈ records := by
    have present := h.1 id want
    rw [path.found, discovered_mem] at present
    exact present.1
  refine ⟨complete, ?_, fun ordered => by simpa [Plan.priority, ordered] using h.2⟩
  intro id
  rw [h.2]
  split
  · exact priority_mem _ _
  · rw [path.found, discovered_mem]
    exact ⟨And.right, fun want => ⟨complete id want, want⟩⟩

theorem ordered_barrier (path : Path p s records applied) (ordered : p.mode = .ordered)
    (started : applied ≠ []) : ∀ id ∈ p.requested, id ∈ records := by
  have h := path.valid
  have full : p.missing s.found = none := by
    cases phase : s.phase <;> simp [Valid, phase, ordered] at h <;> grind
  rw [all_found, path.found] at full
  exact fun id want => ((discovered_mem p records id).mp (full id want)).1

theorem rejected (ran : step p s e = some c) (bad : c.result ≠ .accepted) :
    c.state = s ∧ c.dispatch = none ∧ supplied e = [] := by
  unfold step at ran
  split at ran
  all_goals
    repeat' split at ran
    all_goals cases ran <;> first | exact ⟨rfl, rfl, rfl⟩ | contradiction

theorem indexed_identity {id : Nat} {rest : List Nat} {body : Option Nat}
    (waiting : s.phase = .fetching id rest) (ran : step p s (.body body) = some c) :
    (c.dispatch = some id ↔ body = some id) ∧
    (body ≠ some id → c.result = .mismatch id body ∧ c.state = s) := by
  by_cases eq : body = some id <;> simp [step, waiting, eq] at ran <;>
    subst c <;> simp [eq]

private theorem consume {seen : List Nat}
    (path : Path p ⟨seen, .scanning⟩ records applied) (id : Nat) :
    ∃ found order, Path p ⟨found, .scanning⟩ (records ++ [id]) order := by
  by_cases selected : id ∈ p.requested ∧ id ∉ seen
  · cases mode : p.mode with
    | explicitIds =>
      have issue : step p ⟨seen, .scanning⟩ (.supply id) =
          some ⟨⟨seen ++ [id], .applying id⟩, .accepted, some id⟩ := by
        simp [step, selected, mode]
      have done : step p ⟨seen ++ [id], .applying id⟩ .complete =
          some { state := ⟨seen ++ [id], .scanning⟩ } := rfl
      refine ⟨seen ++ [id], applied ++ [id], ?_⟩
      simpa [supplied] using (path.next issue).next done
    | ordered =>
      have scan : step p ⟨seen, .scanning⟩ (.supply id) =
          some { state := ⟨seen ++ [id], .scanning⟩ } := by simp [step, selected, mode]
      exact ⟨_, _, path.next scan⟩
  · have skip : step p ⟨seen, .scanning⟩ (.supply id) =
        some { state := ⟨seen, .scanning⟩ } := by simp [step, selected]
    exact ⟨_, _, path.next skip⟩

private theorem scan {seen : List Nat}
    (path : Path p ⟨seen, .scanning⟩ records applied) (tail : List Nat) :
    ∃ found order, Path p ⟨found, .scanning⟩ (records ++ tail) order := by
  induction tail generalizing seen records applied with
  | nil => exact ⟨seen, applied, by simpa using path⟩
  | cons id rest ih =>
    obtain ⟨_, _, next⟩ := consume path id
    simpa using ih next

private theorem dispatch_all {seen rest : List Nat}
    (path : Path p ⟨seen, fetch rest⟩ records applied) :
    ∃ order, Path p ⟨seen, .finished⟩ records order := by
  induction rest generalizing applied with
  | nil => exact ⟨_, path⟩
  | cons id tail ih =>
    have body : step p ⟨seen, fetch (id :: tail)⟩ (.body (some id)) =
        some { state := ⟨seen, fetch tail⟩, dispatch := some id } := by simp [step, fetch]
    apply ih (applied := applied ++ [id])
    simpa [supplied] using path.next body

-- The witness supplies correct indexed bodies and completes each explicit
-- apply. It proves existence of a schedule, without assuming fairness.
theorem can_finish (plan : Plan) (xs : List Nat) :
    (∃ seen sent, Path plan ⟨seen, .finished⟩ xs sent) ↔
    ∀ id ∈ plan.requested, id ∈ xs := by
  constructor
  · rintro ⟨_, _, path⟩
    exact (finished_exact path rfl).1
  intro full
  obtain ⟨seen, sent, path⟩ := scan (Path.start (p := plan)) xs
  have complete : plan.missing seen = none := by
    apply (all_found _ _).mpr
    intro id want
    have found : seen = discovered plan xs := path.found
    rw [found, discovered_mem]
    exact ⟨full id want, want⟩
  let rest := if plan.mode = .ordered then plan.priority else []
  have eof : step plan ⟨seen, .scanning⟩ .eof = some { state := ⟨seen, fetch rest⟩ } := by
    by_cases ordered : plan.mode = .ordered <;> simp [step, complete, ordered, rest, fetch]
  refine ⟨seen, dispatch_all (applied := sent) (rest := rest) ?_⟩
  simpa [supplied] using path.next eof

end HoiminOracle.CandidateDispatch
