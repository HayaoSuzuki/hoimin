import HoiminOracle.DrainAccounting

namespace HoiminOracle.DrainAccounting

variable {xs ys : List Slot} {es : List Event} {a b : Slot} {e : Event}

theorem merge_assoc (x y z : Counters) : merge (merge x y) z = merge x (merge y z) := by
  simp [merge, Nat.add_assoc, Bool.or_assoc]

theorem merge_comm (x y : Counters) : merge x y = merge y x := by
  simp [merge, Nat.add_comm, Bool.or_comm]

theorem total_append (left right : List Slot) :
    total (left ++ right) = merge (total left) (total right) := by
  induction left with
  | nil => simp [total, merge]
  | cons s rest ih => simp [total, ih, merge_assoc]

theorem focus (left right : List Slot) (s : Slot) :
    total (left ++ s :: right) = merge s.cost (total (left ++ right)) := by
  rw [total_append, total_append, total, ← merge_assoc, merge_comm (total left), merge_assoc]

-- A local decrement always has a live registration in that slot.
-- This also establishes that truncating Nat subtraction loses nothing.
def registered (x : Counters) : Event → Prop
  | .dispose | .finish => 0 < x.tasks
  | .reap _ => 0 < x.processes
  | .join _ => 0 < x.outputs
  | _ => True

theorem update_local (ok : move a e = some b) (other : Counters) :
    registered (merge a.cost other) e ∧
    update (merge a.cost other) e = merge b.cost other := by
  unfold move at ok
  split at ok <;> try contradiction
  all_goals obtain rfl := Option.some.inj ok
  all_goals simp [registered, Slot.cost, update, merge, Bool.toNat, Bool.or_comm] <;> omega

theorem simulate (path : Walk xs es ys) : es.foldl update (total xs) = total ys := by
  induction path with
  | nil => rfl
  | @cons left right a b e rest zs first _ ih =>
    rw [List.foldl_cons, focus, (update_local first _).2, ← focus]
    exact ih

theorem lost_exact (x : Counters) (events : List Event) :
    ((events.foldl update x).reapFailed = true ↔
      x.reapFailed = true ∨ Event.reap false ∈ events) ∧
    ((events.foldl update x).joinFailed = true ↔
      x.joinFailed = true ∨ Event.join false ∈ events) := by
  induction events generalizing x with
  | nil => simp
  | cons op tail ih =>
    rw [List.foldl_cons]
    obtain ⟨p, q⟩ := ih (update x op)
    rw [p, q]
    cases op <;> simp [update, or_assoc] <;> grind

theorem report_merge (x y : Counters) :
    (merge x y).report =
      (x.report.1 && y.report.1, x.report.2 && y.report.2) := by
  have idle : (merge x y).idle = (x.idle && y.idle) := by
    apply Bool.eq_iff_iff.mpr
    simp [Counters.idle, merge, Nat.add_eq_zero_iff]
    grind
  unfold Counters.report
  rw [idle]
  cases x.idle <;> cases y.idle <;> simp [merge]

theorem report_all (slots : List Slot) :
    (total slots).report =
      (slots.all fun s => s.cost.report.1, slots.all fun s => s.cost.report.2) := by
  induction slots with
  | nil => rfl
  | cons s rest ih => simp [total, report_merge, ih]

theorem child_report (child : ChildLifecycle.State) :
    (ofChild child.phase).cost.report = child.report := by
  cases h : child.phase <;> simp [h, ChildLifecycle.State.report, ChildLifecycle.Phase.guards,
    ChildLifecycle.Phase.evidence, ofChild, Slot.cost, Counters.report, Counters.idle]

-- Translate any child transition in the context of arbitrary other slots.
theorem child_step {token : SharedAdmission.Signal} {p q : ChildLifecycle.Phase}
    {c : ChildLifecycle.Change} (ok : ChildLifecycle.next token p c = some q)
    (left right : List Slot) :
    Walk (left ++ ofChild p :: right) (effects c) (left ++ ofChild q :: right) := by
  unfold ChildLifecycle.next at ok
  split at ok <;> try contradiction
  all_goals obtain rfl := Option.some.inj ok
  all_goals simp only [ofChild, effects]
  all_goals first
    | exact Walk.nil _
    | (apply Walk.cons (left := left) (right := right) (b := .disposed) (e := .dispose) (by rfl)
       rename_i r
       apply Walk.cons (left := left) (right := right) (b := .draining false r) (e := .reap r) (by rfl)
       exact Walk.nil _)
    | (apply Walk.cons (left := left) (right := right) _ (Walk.nil _)
       rfl)
    | (rename_i r
       cases h : ChildLifecycle.choose token r <;> exact Walk.nil _)

theorem Walk.append {zs : List Slot} {more : List Event}
    (first : Walk xs es ys) (tail : Walk ys more zs) : Walk xs (es ++ more) zs := by
  induction first with
  | nil => exact tail
  | cons move _ ih => exact Walk.cons move (ih tail)

def childEvents : List ChildLifecycle.Event → List Event
  | [] => []
  | .child c :: rest => effects c ++ childEvents rest
  | _ :: rest => childEvents rest

theorem child_run {d : Nat} {s t : ChildLifecycle.State} {events : List ChildLifecycle.Event}
    (ok : ChildLifecycle.run d s events = some t) (left right : List Slot) :
    Walk (left ++ ofChild s.phase :: right) (childEvents events)
      (left ++ ofChild t.phase :: right) := by
  induction events generalizing s with
  | nil => obtain rfl := Option.some.inj ok; exact Walk.nil _
  | cons e rest ih =>
    obtain ⟨u, head, tail⟩ := Option.bind_eq_some_iff.mp ok
    have further := ih tail
    cases e with
    | detach => obtain rfl := Option.some.inj head; exact further
    | shared a =>
      simp only [ChildLifecycle.step] at head
      split at head
      · contradiction
      obtain ⟨_, _, rfl⟩ := Option.map_eq_some_iff.mp head
      exact further
    | child c =>
      obtain ⟨_, h, rfl⟩ := Option.map_eq_some_iff.mp head
      exact (child_step h left right).append further

theorem authorization (path : Walk xs es ys) (closed joined : Bool) :
    ReduceShutdownCleanup.close ((total ys).drain closed) joined = .authorized ↔
      (total ys).idle = true ∧
      (total xs).reapFailed = false ∧ Event.reap false ∉ es ∧
      (total xs).joinFailed = false ∧ Event.join false ∉ es ∧
      closed = true ∧ joined = true := by
  have lost := lost_exact (total xs) es
  rw [simulate path] at lost
  rw [ReduceShutdownCleanup.authorization_requires_all_evidence]
  simp [Counters.drain, Counters.report]
  split <;> simp_all <;> grind

end HoiminOracle.DrainAccounting
