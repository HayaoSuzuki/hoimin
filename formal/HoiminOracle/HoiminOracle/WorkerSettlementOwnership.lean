import HoiminOracle.WorkerSettlementStreamProofs

namespace HoiminOracle.WorkerSettlement.Stream

-- The single sequential cursor uses key zero. Lookup and execution
-- have the same exclusive claim to candidate id, even across a miss.
def Slot.key : Slot → Option Nat
  | .idle => none
  | .reading => some 0
  | .lookup id | .busy id => some (id + 1)

def claim (xs : List Slot) (i : Nat) : Option Nat := xs[i]?.bind Slot.key

structure Ownership (jobs n : Nat) (xs : List Slot) : Prop where
  size : xs.length = jobs
  bounded : ∀ i k, claim xs i = some k → k ≤ n
  exclusive : ∀ i j k, claim xs i = some k → claim xs j = some k → i = j

variable {jobs n i : Nat} {xs : List Slot} {p : Plan} {s t : State}

private theorem Ownership.grow (h : Ownership jobs n xs) : Ownership jobs (n+1) xs :=
  ⟨h.size, fun i k eq => Nat.le_succ_of_le (h.bounded i k eq), h.exclusive⟩

private theorem Ownership.change (h : Ownership jobs n xs) (i : Nat) (v : Slot)
    (bound : ∀ k, v.key = some k → k ≤ n)
    (fresh : ∀ j k, v.key = some k → claim xs j = some k → i = j) :
    Ownership jobs n (xs.set i v) := by
  by_cases valid : i < xs.length
  · have same : claim (xs.set i v) i = v.key := by
      simp [claim, List.getElem?_set_self valid]
    have other : ∀ j, i ≠ j → claim (xs.set i v) j = claim xs j := by
      intro j ne
      simp only [claim, List.getElem?_set_ne ne]
    refine ⟨by simp [h.size], ?_, ?_⟩
    · intro j k eq
      by_cases hj : i = j
      · subst j
        exact bound k (same.symm.trans eq)
      · exact h.bounded j k ((other j hj).symm.trans eq)
    · intro j l k a b
      by_cases hj : i = j <;> by_cases hl : i = l
      · exact hj.symm.trans hl
      · subst j
        exact fresh l k (same.symm.trans a) ((other l hl).symm.trans b)
      · subst l
        exact (fresh j k (same.symm.trans b) ((other j hj).symm.trans a)).symm
      · exact h.exclusive j l k ((other j hj).symm.trans a) ((other l hl).symm.trans b)
  · rw [List.set_eq_of_length_le (Nat.le_of_not_lt valid)]
    exact h

private theorem Ownership.release (h : Ownership jobs n xs) (i : Nat) :
    Ownership jobs n (xs.set i .idle) :=
  h.change i _ (by simp [Slot.key]) (by simp [Slot.key])

private theorem Ownership.schedule (h : Ownership jobs n xs) (eof : Bool) :
    Ownership jobs n (schedule xs eof) := by
  unfold Stream.schedule
  split
  · exact h
  · rename_i free
    simp at free
    apply h.change _ _ (by simp [Slot.key])
    intro j k key old
    simp [Slot.key] at key
    subst k
    cases found : xs[j]? with
    | none => simp [claim, found] at old
    | some slot =>
      cases slot <;> simp [claim, found, Slot.key] at old
      exact False.elim (free.2 (List.mem_of_getElem? found))

private theorem Ownership.assign (h : Ownership jobs n xs) (i : Nat) (session : Bool) :
    Ownership jobs (n+1) (xs.set i (if session then .lookup n else .busy n)) := by
  have key : (if session then Slot.lookup n else .busy n).key = some (n+1) := by
    cases session <;> rfl
  apply h.grow.change _ _ (by simp [key])
  intro j k eq old
  rw [key] at eq
  cases eq
  have := h.bounded j _ old
  omega

private theorem Ownership.miss (h : Ownership jobs n xs) {id : Nat}
    (found : xs[i]? = some (.lookup id)) : Ownership jobs n (xs.set i (.busy id)) := by
  have same : claim xs i = (Slot.busy id).key := by simp [claim, found, Slot.key]
  exact h.change i _ (fun k eq => h.bounded i k (same.trans eq))
    (fun j k eq => h.exclusive i j k (same.trans eq))

def Owned (p : Plan) (s : State) : Prop :=
  Ownership p.jobs s.team.workers.length s.slots

private theorem reply_owned (path : Reached p s) (h : Owned p s) {o : Outcome}
    (ok : reply p s i o = some t) : Owned p t := by
  unfold Owned at *
  unfold reply at ok
  split at ok
  · cases ok
    unfold load
    dsimp only
    split
    · simp only [resume, List.length_append, List.length_cons, List.length_nil]
      exact (h.assign i (p.lookup s.team.workers.length)).schedule false
    · exact (h.release i).schedule true
  · rename_i id found
    unfold resolve at ok
    dsimp only at ok
    split at ok
    · cases ok
      exact h.miss found
    · split at ok
      · cases ok
        simp only [resume, List.length_set]
        exact (h.miss found).schedule _
      · contradiction
  · rename_i id _
    cases ran : Team.update p.session (.ack o false) s.team.workers id with
    | none => simp [work, ran] at ok
    | some ws =>
      cases found : ws[id]? with
      | none => simp [work, ran, found] at ok
      | some w =>
        have size := (Team.update_valid path.accounting.journals.localPaths ran).1
        simp [work, ran, found] at ok
        subst t
        simp only [resume, size]
        apply Ownership.schedule
        split
        · exact h.release i
        · exact h
  · contradiction

private theorem unassigned (jobs n : Nat) :
    Ownership jobs n (List.replicate jobs .idle) := by
  have idle : ∀ i, claim (List.replicate jobs .idle) i = none := by
    intro i
    simp only [claim, List.getElem?_replicate]
    split <;> rfl
  exact ⟨List.length_replicate, by simp [idle], by simp [idle]⟩

private theorem delegated_owned {cmd : Team.Command}
    (ok : delegated p s cmd = some t) : Owned p t := by
  cases ran : Team.transition p.session s.team cmd with
  | none => simp [delegated, ran] at ok
  | some next =>
    simp [delegated, ran] at ok
    subst t
    exact unassigned _ _

private theorem follow_owned (h : Owned p s)
    (ok : follow p s = some t) : Owned p t := by
  unfold follow at ok
  dsimp only at ok
  split at ok
  · cases ok
    simp only [Owned, List.length_append, List.length_cons, List.length_nil]
    exact Ownership.grow h
  · split at ok
    · cases head : (Team.queue s.team.workers).head? with
      | none => simp [head] at ok
      | some n =>
        exact delegated_owned (cmd := .drain n) (by simpa [head] using ok)
    · exact delegated_owned ok

theorem Reached.ownership (path : Reached p s) : Owned p s := by
  induction path with
  | start =>
    exact (unassigned _ _).schedule _
  | @next prev next cmd path ok ih =>
    cases cmd <;> simp only [transition] at ok
    · split at ok
      · exact reply_owned path ih ok
      · contradiction
    · split at ok
      · exact delegated_owned ok
      · contradiction
    · exact follow_owned ih ok

theorem one_reader (path : Reached p s) {i j : Nat}
    (left : s.slots[i]? = some .reading) (right : s.slots[j]? = some .reading) : i = j :=
  Ownership.exclusive path.ownership i j 0 (by simp [claim, left, Slot.key])
    (by simp [claim, right, Slot.key])

theorem one_owner (path : Reached p s) {i j id : Nat}
    (left : claim s.slots i = some (id+1)) (right : claim s.slots j = some (id+1)) :
    i = j ∧ id < s.team.workers.length :=
  ⟨Ownership.exclusive path.ownership i j _ left right,
    Ownership.bounded path.ownership i _ left⟩

end HoiminOracle.WorkerSettlement.Stream
