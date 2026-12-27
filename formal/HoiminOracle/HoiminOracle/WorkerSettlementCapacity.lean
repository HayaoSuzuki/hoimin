import HoiminOracle.WorkerSettlementFailureProofs
import HoiminOracle.WorkerSettlementOwnership

namespace HoiminOracle.WorkerSettlement.Stream

-- Reading reserves a physical slot but has not created a journal yet.
def occupied : Slot → Bool
  | .lookup _ | .busy _ => true
  | _ => false

def unfinished (w : Team.Worker) : Bool := !w.closed

def Balanced (s : State) : Prop :=
  s.team.workers.countP unfinished = s.slots.countP occupied

variable {i id : Nat} {p : Plan} {s t : State} {o : Outcome}

private theorem count_set {α : Type} (f : α → Bool) {xs : List α} {old : α} (new : α)
    (found : xs[i]? = some old) :
    (xs.set i new).countP f + (if f old then 1 else 0) =
      xs.countP f + (if f new then 1 else 0) := by
  induction xs generalizing i with
  | nil => simp at found
  | cons a xs ih =>
    cases i with
    | zero =>
      simp at found
      subst old
      simp [List.countP_cons, Nat.add_right_comm]
    | succ i =>
      have := ih (i := i) (by simpa using found)
      simp only [List.set_cons_succ, List.countP_cons]
      omega

private theorem fill (xs : List Slot) :
    (xs.set (xs.idxOf .idle) .reading).countP occupied = xs.countP occupied := by
  induction xs with
  | nil => rfl
  | cons a xs ih =>
    by_cases h : a = .idle
    · subst a; rfl
    · have ne : (a == Slot.idle) = false := by simpa using h
      simp [List.idxOf_cons, ne, List.countP_cons, ih]

private theorem scheduled (xs : List Slot) (eof : Bool) :
    (schedule xs eof).countP occupied = xs.countP occupied := by
  unfold schedule
  split
  · rfl
  · exact fill _

private theorem load_balanced (h : Balanced s) (reading : s.slots[i]? = some .reading) :
    Balanced (load p s i) := by
  unfold Balanced at *
  unfold load
  dsimp only
  split
  · have count := count_set occupied
      (if p.lookup s.team.workers.length then .lookup s.team.workers.length
       else .busy s.team.workers.length) reading
    have openSlot : unfinished (p.fresh s.team.workers.length) = true := by
      unfold Plan.fresh
      split <;> rfl
    simp only [resume, scheduled, List.countP_append, h]
    cases test : p.lookup s.team.workers.length <;>
      simp [test, occupied, openSlot] at count ⊢ <;> omega
  · have count := count_set occupied .idle reading
    simpa [resume, scheduled, h, occupied] using count.symm

private theorem resolve_balanced (h : Balanced s) (lookup : s.slots[i]? = some (.lookup id))
    (ok : resolve p s i id = some t) : Balanced t := by
  have same := count_set occupied (.busy id) lookup
  simp [occupied] at same
  unfold resolve at ok
  dsimp only at ok
  split at ok
  · cases ok
    simpa only [Balanced, same] using h
  · rename_i hit _
    split at ok
    · rename_i found
      cases ok
      have replace := Nat.add_right_cancel (count_set unfinished (seed hit) found :
        _ + 1 = _ + 1)
      simp only [Balanced, resume, scheduled, same, replace]
      exact h
    · contradiction

private theorem updated {session : Bool} {xs ys : List Team.Worker} {w : Team.Worker}
    (ran : Team.update session (.ack o false) xs id = some ys) (found : ys[id]? = some w) :
    ys.countP unfinished + (if w.closed then 1 else 0) = xs.countP unfinished := by
  induction xs generalizing ys id with
  | nil => simp [Team.update] at ran
  | cons x xs ih =>
    cases id with
    | zero =>
      cases h : step session x.phase (.ack o false) with
      | none => simp [Team.update, h] at ran
      | some c =>
        have before : unfinished x = true := by
          cases phase : x.phase <;> simp [unfinished, Team.Worker.closed, phase]
          all_goals simp [step, phase] at h
        simp [Team.update, h] at ran
        subst ys
        simp at found
        rw [List.countP_cons, List.countP_cons, found, before]
        cases eq : w.closed <;> simp [unfinished, eq]
    | succ n =>
      simp only [Team.update, Option.map_eq_some_iff] at ran
      obtain ⟨zs, ok, rfl⟩ := ran
      have := ih ok (by simpa using found)
      simp only [List.countP_cons]
      omega

private theorem work_balanced (h : Balanced s) (slot : s.slots[i]? = some (.busy id))
    (ok : work p s i id o = some t) : Balanced t := by
  simp only [work, bind, Option.bind_eq_some_iff] at ok
  obtain ⟨ys, ran, w, found, eq⟩ := ok
  cases eq
  have journals := updated ran found
  have freed := count_set occupied .idle slot
  unfold Balanced at h ⊢
  simp only [resume, scheduled]
  cases closed : w.closed <;> simp [occupied, closed] at journals freed ⊢ <;> omega

private theorem reply_balanced (h : Balanced s) (ok : reply p s i o = some t) : Balanced t := by
  unfold reply at ok
  split at ok
  · rename_i reading
    cases ok
    exact load_balanced h reading
  · exact resolve_balanced h (by assumption) ok
  · exact work_balanced h (by assumption) ok
  · contradiction

-- Delegation to shutdown never returns to active scheduling.
private theorem inactive {cmd : Team.Command} (shutdown : match cmd with
    | .stop _ | .drain _ | .global => True
    | _ => False) (ok : delegated p s cmd = some t) : t.team.mode ≠ .active := by
  simp only [delegated, bind, Option.bind_eq_some_iff] at ok
  obtain ⟨u, ran, eq⟩ := ok
  cases eq
  change u.mode ≠ .active
  cases cmd <;> try contradiction
  all_goals
    cases mode : s.team.mode <;> simp only [Team.transition, mode] at ran <;> try contradiction
  all_goals
    repeat' split at ran
    all_goals try (simp only [bind, Option.bind_eq_some_iff] at ran; obtain ⟨_, _, _, _, ran⟩ := ran)
    all_goals cases ran <;> simp [Team.withdraw, Team.afterDrain] <;> grind

private theorem following (ok : follow p s = some t) : t.team.mode ≠ .active := by
  unfold follow at ok
  dsimp only at ok
  split at ok
  · cases ok; simp
  · split at ok
    · simp only [bind, Option.bind_eq_some_iff] at ok
      obtain ⟨_, _, ran⟩ := ok
      exact inactive trivial ran
    · exact inactive trivial ok

theorem Reached.balanced (path : Reached p s) (active : s.team.mode = .active) :
    Balanced s := by
  induction path with
  | start =>
    simp [Balanced, initial, scheduled]
    generalize p.jobs = n
    induction n <;> simp_all [List.replicate_succ, occupied]
  | @next before after e _ ran ih =>
    cases e <;> simp only [transition] at ran
    · split at ran
      · exact reply_balanced (ih (eq_of_beq (by assumption))) ran
      · contradiction
    · split at ran
      · exact False.elim (inactive trivial ran active)
      · contradiction
    · exact False.elim (following ran active)

theorem capacity (path : Reached p s) (active : s.team.mode = .active) :
    s.team.workers.countP unfinished ≤ p.jobs := by
  rw [path.balanced active, ← path.ownership.size]
  exact List.countP_le_length

theorem drain_bound (session : Bool) (ws : List Team.Worker) :
    Team.remaining (ws.map (Team.Worker.withdraw session)) ≤ 2 * ws.countP unfinished := by
  induction ws with
  | nil => exact Nat.le_refl 0
  | cons w ws ih =>
    have localBound : Team.outputCost (w.withdraw session) ≤
        2 * (if unfinished w then 1 else 0) := by
      cases h : w.phase <;>
        simp [Team.outputCost, Team.Worker.withdraw, stop, h, unfinished, Team.Worker.closed]
    rw [List.countP_cons, List.map_cons]
    change Team.outputCost (w.withdraw session) + Team.remaining _ ≤ _
    omega

theorem failure_bound (path : Reached p s) (active : s.team.mode = .active) :
    Failure.cost p.session s .effect ≤ 2 * p.jobs + (if p.session then 4 else 3) := by
  have := capacity path active
  have limit := drain_bound p.session s.team.workers
  simp only [Failure.cost, Team.finalCost, ite_true]
  omega

-- Finished candidates cost no further replies, and unread candidates
-- cost none on failure. This bound therefore holds even for a long run.
theorem failure_limit (path : Reached p s) (active : s.team.mode = .active) :
    Failure.cost p.session s .effect ≤
      2 * min p.jobs p.total + (if p.session then 4 else 3) := by
  have bySlots := failure_bound path active
  have byRecords := Team.remaining_bound
    (s.team.workers.map (Team.Worker.withdraw p.session))
  rw [List.length_map] at byRecords
  have size := path.accounting.bound
  simp only [Failure.cost, Team.finalCost, ite_true] at bySlots ⊢
  omega

end HoiminOracle.WorkerSettlement.Stream
