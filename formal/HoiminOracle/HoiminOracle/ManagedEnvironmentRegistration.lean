import HoiminOracle.ManagedEnvironmentContention
import HoiminOracle.ManagedEnvironmentDrain

namespace HoiminOracle.ManagedEnvironment.Contention

open DispatchRegistration (Frame Ticket Gap)

-- Erase the child and the extra registration owned by its destructor.
-- This projection counts only the outer guard. A full observation may
-- contain additional activity and independent evidence failures.
def Job.ticket (x : Job) : Ticket :=
  match x.phase with
  | .free => .free
  | .submitted => .submitted
  | .discarded => .discarded
  | .finished => .owned x.waiting (.finished false true true)
  | _ => .owned x.waiting .queued

def Job.active (x : Job) : Bool :=
  match x.phase with
  | .submitted | .queued | .holding | .returning => true
  | _ => false

def Job.Well (x : Job) : Prop :=
  (x.phase = .submitted → x.waiting) ∧
  (x.phase = .free ∨ x.phase = .discarded → x.waiting = false) ∧
  (x.reply ≠ .pending ↔ x.phase = .returning ∨ x.phase = .finished)

variable {k : Nat} {a : Fin k → Nat} {p q : State k} {w : Nat} {i : Fin k}
  {c : Command k} {cs : List (Command k)} {j y : Job} {s t : Slot} {b : Bool} {op : Op}

private theorem step_well (well : j.Well) (h : move b j s op = some (y, t)) : y.Well := by
  cases op with
  | claim =>
    simp [move] at h
    obtain ⟨_, eq⟩ := h
    split at eq <;> obtain ⟨rfl, rfl⟩ := Option.some.inj eq <;> simp [Job.Well] <;> grind [Job.Well]
  | publish ok =>
    cases ok <;> simp [move] at h <;> obtain ⟨_, rfl, rfl⟩ := h <;> simp [Job.Well]
  | _ =>
    simp [move] at h
    obtain ⟨_, rfl, rfl⟩ := h
    simp [Job.Well] <;> grind [Job.Well]

private theorem well_step (well : ∀ i, (p.jobs i).Well) (h : next a p c = some q) :
    ∀ i, (q.jobs i).Well := by
  cases c with
  | close =>
    simp [next] at h
    obtain ⟨_, rfl⟩ := h
    exact well
  | act i op =>
    obtain ⟨⟨y, t⟩, ok, rfl⟩ := Option.map_eq_some_iff.mp h
    intro l
    by_cases eq : l = i
    · simpa [replace, eq] using step_well (well i) ok
    · simpa [replace, eq] using well l

theorem well_run (well : ∀ i, (p.jobs i).Well) (h : run a p cs = some q) :
    ∀ i, (q.jobs i).Well := by
  induction cs generalizing p with
  | nil => obtain rfl := Option.some.inj h; exact well
  | cons c cs ih =>
    obtain ⟨_, head, rest⟩ := Option.bind_eq_some_iff.mp h
    exact ih (well_step well head) rest

theorem well_formed (path : run a {} cs = some p) : ∀ i, (p.jobs i).Well :=
  well_run (by simp [Job.Well]) path

private theorem transfer (well : j.Well) (h : move b j s op = some (y, t)) :
    (op ≠ .submit ∧ j.ticket = y.ticket) ∨
      ∃ u, DispatchRegistration.next j.ticket u = some y.ticket ∧
        (op = .submit ↔ u = .submit) := by
  cases op with
  | claim =>
    simp [move] at h
    obtain ⟨phase, eq⟩ := h
    split at eq <;> obtain ⟨rfl, rfl⟩ := Option.some.inj eq <;>
      exact .inl ⟨by decide, by simp [Job.ticket, phase]⟩
  | publish =>
    simp [move] at h
    obtain ⟨phase, rfl, rfl⟩ := h
    exact .inl ⟨by simp, by simp [Job.ticket, phase]⟩
  | submit =>
    simp [move] at h
    obtain ⟨phase, rfl, rfl⟩ := h
    exact .inr ⟨.submit, by simp [Job.ticket, phase, DispatchRegistration.next], by simp⟩
  | poll =>
    simp [move] at h
    obtain ⟨phase, rfl, rfl⟩ := h
    exact .inr ⟨.poll, by simp [Job.ticket, phase, well.1 phase, DispatchRegistration.next], by simp⟩
  | leave =>
    simp [move] at h
    obtain ⟨wait, rfl, rfl⟩ := h
    refine .inr ⟨.drop, ?_, by simp⟩
    cases phase : j.phase <;> simp [Job.ticket, phase, wait, DispatchRegistration.next] <;>
      grind [Job.Well]
  | cancelQueued | release =>
    simp [move] at h
    obtain ⟨phase, rfl, rfl⟩ := h
    exact .inr ⟨.inner .finish, by simp [Job.ticket, phase, DispatchRegistration.next,
      DrainAccounting.move], by simp⟩

def frame (p : State k) : Frame := Drain.frame (List.ofFn fun i => (p.jobs i).ticket)

def active (p : State k) : Nat :=
  (List.ofFn fun i => (p.jobs i).active).count true

private theorem idle (x : Job) :
    x.ticket.slot.cost.report = (true, true) ↔ x.active = false := by
  rcases x with ⟨phase, wait, reply⟩
  cases phase <;> simp [Job.ticket, Job.active, Ticket.slot, DrainAccounting.Slot.cost,
    DrainAccounting.Counters.report, DrainAccounting.Counters.idle]

theorem clear_iff (p : State k) : Drain.Clear (frame p) ↔ active p = 0 := by
  simp [Drain.Clear, frame, Drain.frame, List.mem_ofFn, idle, active, List.count_eq_zero]

private theorem split_at (p : State k) (i : Fin k) (y : Job) (t : Slot) (w : Nat) :
    ∃ l r, l.length = i.val ∧ (frame p).tickets = l ++ (p.jobs i).ticket :: r ∧
      (frame (replace p i w y t)).tickets = l ++ y.ticket :: r := by
  let xs := (frame p).tickets
  have inRange : i.val < xs.length := by simp [xs, frame, Drain.frame]
  have eq (j : Job) : (frame (replace p i w j t)).tickets = xs.set i.val j.ticket := by
    apply List.ext_getElem
    · simp [xs, frame, Drain.frame]
    intro h left right
    rw [List.getElem_set]
    simp only [xs, frame, Drain.frame, replace, List.getElem_ofFn]
    split <;> split <;> first | rfl | grind [Fin.ext_iff]
  refine ⟨xs.take i.val, xs.drop (i.val + 1), ?_, ?_, ?_⟩
  · simp [List.length_take, Nat.min_eq_left (Nat.le_of_lt inRange)]
  · have old := eq (p.jobs i)
    rw [List.set_eq_take_append_cons_drop, ite_eq_left inRange] at old
    rw [← old]
    simp only [frame, Drain.frame, replace]
    congr 1
    funext l
    by_cases same : l = i <;> simp [same]
  · rw [eq, List.set_eq_take_append_cons_drop, ite_eq_left inRange]

def insert : Command k → List CancellationPool.Action
  | .act i .submit => [.insert i.val]
  | _ => []

-- Every real submission corresponds to one shell insertion. A claim,
-- publication or seal may stutter in this projection.
theorem registration (well : ∀ i, (p.jobs i).Well) (path : run a p cs = some q) :
    ∃ es, DispatchRegistration.Trace (frame p).tickets (cs.flatMap insert) es (frame q).tickets := by
  induction cs generalizing p with
  | nil => obtain rfl := Option.some.inj path; exact ⟨[], .nil _⟩
  | cons c cs ih =>
    obtain ⟨u, first, rest⟩ := Option.bind_eq_some_iff.mp path
    obtain ⟨es, tail⟩ := ih (well_step well first) rest
    rw [List.flatMap_cons]
    cases c with
    | close =>
      simp [next] at first
      obtain ⟨_, rfl⟩ := first
      exact ⟨es, tail⟩
    | act i op =>
      obtain ⟨⟨y, t⟩, h, rfl⟩ := Option.map_eq_some_iff.mp first
      obtain ⟨l, r, len, old, new⟩ := split_at p i y t (a i)
      change DispatchRegistration.Trace (frame (replace p i (a i) y t)).tickets _ _ _ at tail
      rw [new] at tail
      rw [old]
      rcases transfer (well i) h with ⟨no, unchanged⟩ | ⟨event, moved, eq⟩
      · rw [unchanged, show insert (Command.act i op) = [] by cases op <;> first | rfl | contradiction]
        exact ⟨es, tail⟩
      · have tag : insert (Command.act i op) = DispatchRegistration.insertions l.length event := by
          by_cases submit : op = .submit
          · rw [submit, eq.mp submit, len]
            rfl
          · have no := mt eq.mpr submit
            have left : insert (Command.act i op) = [] := by cases op <;> first | rfl | contradiction
            rw [left]
            cases event <;> first | rfl | contradiction
        rw [tag]
        exact ⟨_, .worker moved tail⟩

theorem gap (well : ∀ i, (p.jobs i).Well) (path : run a p cs = some q)
    (halted : cs.flatMap insert = []) : Gap (frame p) (frame q) := by
  obtain ⟨es, trace⟩ := registration well path
  rw [halted] at trace
  exact ⟨[], es, trace, ⟨rfl, .inr rfl⟩, rfl⟩

private theorem task_count (xs : List Job) :
    (DrainAccounting.total (xs.map fun x => x.ticket.slot)).tasks =
      (xs.map Job.active).count true := by
  induction xs with
  | nil => rfl
  | cons x xs ih =>
    simp only [List.map_cons, List.count_cons, DrainAccounting.total, DrainAccounting.merge, ih]
    rcases x with ⟨phase, wait, reply⟩
    cases phase <;> simp [Job.ticket, Job.active, Ticket.slot, DrainAccounting.Slot.cost, Nat.add_comm]

theorem tasks (p : State k) : (frame p).counts.tasks = active p := by
  simpa [frame, Drain.frame, DispatchRegistration.Frame.counts, active, List.map_ofFn,
    Function.comp_def] using task_count (List.ofFn p.jobs)

end HoiminOracle.ManagedEnvironment.Contention
