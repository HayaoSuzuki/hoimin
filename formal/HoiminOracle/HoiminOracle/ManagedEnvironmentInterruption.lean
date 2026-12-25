import HoiminOracle.ManagedEnvironmentSealed

namespace HoiminOracle.ManagedEnvironment.Contention.Interruption

-- Cancellation before reserve is the normal command cancelQueued.
-- A runtime can also drop the owned future between reserve and publication.
-- Keep the raw registry unchanged. The lost flags are ghost state, one
-- per worker. Only the guard disappears from the supervisor's count.
structure Model (k : Nat) where
  raw : State k := {}
  lost : Nat → Bool := fun _ => false

inductive Input (k : Nat) where
  | normal (c : Command k)
  | interrupt (i : Fin k)
  deriving DecidableEq, Repr

variable {k : Nat}

def effective (lost : Bool) (s : Slot) : Slot := if lost then .retired else s

def view (p : Model k) : State k :=
  { p.raw with slots := fun w => effective (p.lost w) (p.raw.slots w) }

def lostTask (p : Model k) (i : Fin k) (w : Nat) : Model k :=
  { raw := { p.raw with jobs := fun j => if j = i then
      { p.raw.jobs i with phase := .finished, reply := .retired } else p.raw.jobs j }
    lost := fun v => if v = w then true else p.lost v }

def advance (a : Fin k → Nat) (p : Model k) : Input k → Option (Model k)
  | .normal c => (next a p.raw c).map fun q => { p with raw := q }
  | .interrupt i =>
    if (p.raw.jobs i).phase = .holding then some (lostTask p i (a i)) else none

def execute (a : Fin k → Nat) (p : Model k) : List (Input k) → Option (Model k)
  | [] => some p
  | x :: xs => (advance a p x).bind fun q => execute a q xs

-- Logical retirement is a refinement for admission, guard accounting
-- and disposal. It does not fabricate a hook receipt or a test return.
def encode : Input k → List (Command k)
  | .normal c => [c]
  | .interrupt i => [.act i (.publish false), .act i .release]

def Retained (p : Model k) : Prop := ∀ w, p.lost w → Reserved (p.raw.slots w)

variable {a : Fin k → Nat} {p q : Model k} {i : Fin k} {w : Nat}
  {x : Input k} {xs : List (Input k)} {j u : Job} {s t : Slot} {b l : Bool} {op : Op}

private theorem owner (valid : Valid a (view p)) (held : (p.raw.jobs i).phase = .holding) :
    p.lost (a i) = false ∧ Reserved (p.raw.slots (a i)) := by
  rcases valid (a i) with quiet | busy
  · exact False.elim (quiet.2 i ⟨rfl, held⟩)
  have res := busy.1
  cases h : p.lost (a i) <;> simp [view, effective, h, Reserved] at res ⊢ <;> exact res

private theorem substitute (prior : l → Reserved s) (nobody : l → j.phase ≠ .holding)
    (ok : move b j s op = some (u, t)) :
    move b j (effective l s) op = some (u, effective l t) ∧ (l → t = s) := by
  cases l with
  | false => exact ⟨ok, by simp⟩
  | true =>
    have h := prior rfl
    have no := nobody rfl
    cases op with
    | claim =>
      have queued := ok
      simp [move] at queued
      rw [unavailable queued.1 (.inr (.inl h))] at ok
      obtain ⟨rfl, rfl⟩ := Option.some.inj ok
      exact ⟨unavailable queued.1 (.inr (.inr rfl)), by simp⟩
    | publish => simp [move, no] at ok
    | _ =>
      simp [move] at ok
      obtain ⟨phase, rfl, rfl⟩ := ok
      simp [move, phase]

private theorem replace_view (p : Model k) (i : Fin k) (w : Nat) (j : Job) (s : Slot) :
    view { p with raw := replace p.raw i w j s } =
      replace (view p) i w j (effective (p.lost w) s) := by
  simp only [view, replace]
  congr 1
  funext v
  by_cases same : v = w <;> simp [same]

private theorem drop_view (p : Model k) (i : Fin k) (a : Fin k → Nat)
    (held : (p.raw.jobs i).phase = .holding) :
    run a (view p) (encode (.interrupt i)) = some (view (lostTask p i (a i))) := by
  simp [run, encode, next, view, move, held, replace, lostTask]
  constructor
  · funext j
    by_cases same : j = i <;> simp [same]
  · funext v
    by_cases same : v = a i <;> simp [same, effective]

def Preserved (p q : Model k) : Prop :=
  ∀ w, p.lost w → q.lost w ∧ q.raw.slots w = p.raw.slots w

private theorem simulate (retained : Retained p) (valid : Valid a (view p))
    (h : advance a p x = some q) :
    run a (view p) (encode x) = some (view q) ∧ Retained q ∧ Preserved p q := by
  cases x with
  | interrupt i =>
    simp [advance] at h
    obtain ⟨held, rfl⟩ := h
    refine ⟨drop_view p i a held, ?_, ?_⟩
    · intro w lost
      by_cases same : w = a i
      · subst w
        exact (owner valid held).2
      · exact retained w (by simpa [lostTask, same] using lost)
    · intro w lost
      exact ⟨by simp [lostTask, lost], rfl⟩
  | normal c =>
    obtain ⟨r, step, rfl⟩ := Option.map_eq_some_iff.mp h
    cases c with
    | close =>
      simp [next] at step
      obtain ⟨openGate, rfl⟩ := step
      exact ⟨by simp [encode, run, next, view, openGate], retained, fun _ loss => ⟨loss, rfl⟩⟩
    | act i op =>
      obtain ⟨⟨j, s⟩, ok, rfl⟩ := Option.map_eq_some_iff.mp step
      obtain ⟨changed, fixed⟩ := substitute (retained (a i))
        (fun lost held => by simpa [lost] using (owner valid held).1) ok
      constructor
      · rw [encode, run, next]
        simp only [view, changed, Option.map_some, Option.bind_some, run]
        exact congrArg some (replace_view p i (a i) j s).symm
      · have keep : ∀ w, p.lost w → (replace p.raw i (a i) j s).slots w = p.raw.slots w := by
          intro w loss
          by_cases same : w = a i
          · subst w
            exact by simpa [replace] using fixed loss
          · simp [replace, same]
        refine ⟨?_, fun w loss => ⟨loss, keep w loss⟩⟩
        intro w lost
        change p.lost w = true at lost
        exact (keep w lost).symm ▸ retained w lost

theorem refinement (retained : Retained p) (valid : Valid a (view p))
    (path : execute a p xs = some q) :
    run a (view p) (xs.flatMap encode) = some (view q) ∧ Retained q ∧ Preserved p q := by
  induction xs generalizing p with
  | nil => obtain rfl := Option.some.inj path; exact ⟨rfl, retained, fun _ loss => ⟨loss, rfl⟩⟩
  | cons x xs ih =>
    obtain ⟨r, head, rest⟩ := Option.bind_eq_some_iff.mp path
    obtain ⟨first, intact, keep⟩ := simulate retained valid head
    obtain ⟨tail, result, stable⟩ := ih intact (valid_run valid first) rest
    refine ⟨append_run first tail, result, fun w loss => ?_⟩
    obtain ⟨gone, eq⟩ := keep w loss
    obtain ⟨last, same⟩ := stable w gone
    exact ⟨last, same.trans eq⟩

theorem from_empty (path : execute a {} xs = some p) :
    run a {} (xs.flatMap encode) = some (view p) ∧ Retained p := by
  have h := refinement (by simp [Retained]) (by simp [Valid, view, effective, Stable, Owns]) path
  exact ⟨h.1, h.2.1⟩

theorem permanent {ys : List (Input k)} (path : execute a {} xs = some p)
    (loss : p.lost w) (future : execute a p ys = some q) :
    q.lost w ∧ q.raw.slots w = p.raw.slots w ∧
      ∀ closed, Admission.reserve (q.raw.slots w) closed = none := by
  obtain ⟨proj, raw⟩ := from_empty path
  obtain ⟨_, kept, stable⟩ := refinement raw (reachable proj) future
  obtain ⟨gone, same⟩ := stable w loss
  refine ⟨gone, same, fun closed => ?_⟩
  rcases kept w gone with h | h <;> cases closed <;> simp [h, Admission.reserve, step]

theorem loss_iff (path : execute a {} xs = some p) (w : Nat) :
    p.lost w ↔ Reserved (p.raw.slots w) ∧ ∀ i, ¬ Owns a p.raw w i := by
  obtain ⟨projected, raw⟩ := from_empty path
  constructor
  · intro loss
    refine ⟨raw w loss, fun i owns => ?_⟩
    have h := (owner (reachable projected) (i := i) owns.2).1
    simp [owns.1, loss] at h
  · rintro ⟨busy, empty⟩
    cases lost : p.lost w with
    | true => rfl
    | false =>
      rcases reachable projected w with quiet | ⟨_, i, unique⟩
      · have stable := quiet.1
        simp [view, effective, lost] at stable
        grind [Stable, Reserved]
      · exact False.elim (empty i ((unique i).mpr rfl))

theorem same_admission (path : execute a {} xs = some p) (w : Nat) (closed : Bool) :
    Admission.reserve (p.raw.slots w) closed = Admission.reserve ((view p).slots w) closed := by
  cases lost : p.lost w with
  | false => simp [view, effective, lost]
  | true =>
    rcases (from_empty path).2 w lost with h | h <;> cases closed <;>
      simp [view, lost, effective, h, Admission.reserve, step]

theorem same_handle (path : execute a {} xs = some p) (w : Nat) :
    (view p).slots w = .unused ↔ p.raw.slots w = .unused := by
  cases lost : p.lost w with
  | false => simp [view, effective, lost]
  | true =>
    rcases (from_empty path).2 w lost with h | h <;> simp [view, effective, lost, h]

-- Read the physical obligation from the registry even if a task never
-- returned. The cleanup table still requires the full drain certificate.
theorem table {n now deadline : Nat} {r : Drain.Reads} {t : Pool.State}
    (path : execute a {} xs = some p)
    (ok : Drain.authorize n (snapshot n (view p)) r now deadline = some t)
    (w : Nat) (hw : w < n) :
    w ∈ EnvironmentHandoff.ids n t ↔ p.raw.slots w ≠ .unused := by
  rw [Contention.table (from_empty path).1 ok w hw, ne_eq, same_handle path]

theorem submission {n now deadline : Nat} {r : Drain.Reads}
    {extra : List DispatchRegistration.Ticket}
    (path : execute a {} xs = some p) (closed : p.raw.sealed)
    (first : r.lifecycle.tickets = (frame p.raw).tickets ++ extra) (ordered : Drain.Ordered r) :
    Drain.submits n (snapshot n (view p)) r now deadline ↔
      now < deadline ∧ active p.raw = 0 ∧
      (∀ t ∈ extra, t.slot.cost.report = (true, true)) ∧
      ∃ w, w < n ∧ p.raw.slots w ≠ .unused := by
  rw [submits_iff (from_empty path).1 closed (extra := extra) first ordered]
  simp only [ne_eq, same_handle path]
  rfl

private def depth : Phase → Nat
  | .submitted => 1
  | .queued => 2
  | .holding => 3
  | _ => 0

private theorem one (ok : move b j s op = some (u, t)) :
    depth u.phase ≤ depth j.phase + 1 := by
  cases op with
  | claim =>
    simp [move] at ok
    obtain ⟨phase, eq⟩ := ok
    split at eq <;> obtain ⟨rfl, rfl⟩ := Option.some.inj eq <;> simp [phase, depth]
  | _ =>
    simp [move] at ok
    obtain ⟨phase, rfl, rfl⟩ := ok
    cases e : j.phase <;> simp_all [depth]

private def Bound (p : Model k) (n : Nat) :=
  (∀ w, p.lost w → 4 ≤ n) ∧ (∀ i, depth (p.raw.jobs i).phase ≤ n)

private theorem bound_step {n : Nat} (bound : Bound p n) (ok : advance a p x = some q) :
    Bound q (n + 1) := by
  obtain ⟨loss, jobs⟩ := bound
  cases x with
  | interrupt i =>
    simp [advance] at ok
    obtain ⟨held, rfl⟩ := ok
    have cost := jobs i
    rw [held, depth] at cost
    refine ⟨fun _ _ => by omega, fun j => ?_⟩
    by_cases same : j = i
    · simp [lostTask, same, depth]
    · simpa [lostTask, same] using Nat.le_succ_of_le (jobs j)
  | normal c =>
    obtain ⟨r, head, rfl⟩ := Option.map_eq_some_iff.mp ok
    refine ⟨fun w h => Nat.le_succ_of_le (loss w h), fun j => ?_⟩
    cases c with
    | close =>
      simp [next] at head
      obtain ⟨_, rfl⟩ := head
      exact Nat.le_succ_of_le (jobs j)
    | act i op =>
      obtain ⟨⟨y, t⟩, step, rfl⟩ := Option.map_eq_some_iff.mp head
      by_cases same : j = i
      · simpa [replace, same] using Nat.le_trans (one step) (Nat.succ_le_succ (jobs i))
      · simpa [replace, same] using Nat.le_succ_of_le (jobs j)

private theorem bound {n : Nat} (start : Bound q n) (h : execute a q xs = some p) :
    Bound p (n + xs.length) := by
  induction xs generalizing q n with
  | nil => obtain rfl := Option.some.inj h; exact start
  | cons x xs ih =>
    obtain ⟨_, first, rest⟩ := Option.bind_eq_some_iff.mp h
    rw [List.length_cons, ← Nat.add_assoc, Nat.add_right_comm]
    exact ih (bound_step start first) rest

theorem minimum (path : execute a {} xs = some p) (loss : p.lost w) : 4 ≤ xs.length := by
  simpa using (bound (n := 0) (by simp [Bound, depth]) path).1 w loss

-- The first three operations are submit, poll and claim. Losing the
-- task at the fourth leaves no guard and still owes the initial ID.
theorem shortest_witness :
    let a : Fin 1 → Nat := fun _ => 0
    let xs := [Input.normal (.act 0 .submit), .normal (.act 0 .poll),
      .normal (.act 0 .claim), .interrupt 0]
    ∃ p, execute a {} xs = some p ∧ p.raw.slots 0 = .creating ∧
      active p.raw = 0 ∧ (view p).slots 0 = .retired := by
  exact ⟨_, rfl, rfl, rfl, rfl⟩

end HoiminOracle.ManagedEnvironment.Contention.Interruption
