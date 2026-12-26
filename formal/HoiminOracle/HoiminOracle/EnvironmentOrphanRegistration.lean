import HoiminOracle.EnvironmentRegistration
import HoiminOracle.EnvironmentOrphanStability

namespace HoiminOracle.EnvironmentDisposal.Orphan.RegistrationWalk

-- Dropping a cleanup future only needs its activity counter. Publishing
-- a receipt, even a pre-spawn refusal, requires the registry mutex.
structure Walk (n : Nat) where
  current : Model n
  todo : List (Fin n)

inductive Action (n : Nat) where
  | visit
  | event (e : Event n)
  deriving DecidableEq, Repr

variable {n : Nat} {s t : Model n} {w u : Walk n} {e : Event n}
  {xs : List (Action n)} {i : Fin n}

def underlying (w : Walk n) : Registration.Scan n := ⟨w.current.retry, w.todo⟩

def lift (s : Model n) (scan : Registration.Scan n) : Walk n :=
  ⟨{ s with retry := scan.current }, scan.todo⟩

def enter (s : Model n) := (Registration.enter s.retry).map (lift s)

def concurrent : Event n → Bool
  | .normal x => Registration.concurrent x
  | .disappear .. => true

def next (w : Walk n) : Action n → Option (Walk n)
  | .visit => (Registration.nextScan (underlying w) .visit).map (lift w.current)
  | .event x =>
    if w.todo.isEmpty || concurrent x then
      (advance w.current x).map fun q => { w with current := q }
    else none

def run (w : Walk n) : List (Action n) → Option (Walk n)
  | [] => some w
  | a :: xs => (next w a).bind fun q => run q xs

def projected (w : Walk n) : Model n :=
  { w.current with retry := Registration.complete (underlying w) }

def erase (xs : List (Action n)) :=
  xs.filterMap fun a => match a with
    | .visit => none
    | .event x => some x

theorem mutex (held : w.todo ≠ []) (blocked : concurrent e = false) :
    next w (.event e) = none := by simp [next, held, blocked]

theorem visit (h : next w .visit = some u) :
    projected u = projected w ∧ u.todo.length + 1 = w.todo.length := by
  obtain ⟨q, move, rfl⟩ := Option.map_eq_some_iff.mp h
  obtain ⟨eq, count⟩ := Registration.visit move
  exact ⟨congrArg (fun r => { w.current with retry := r }) eq, count⟩

private theorem registry {p q : Batch.Registry n} (owner : p.owner = q.owner)
    (sealed : p.sealed = q.sealed) (reap : p.reaped = q.reaped) (drain : p.drained = q.drained)
    (slots : ∀ j, p.slots j = q.slots j) : p = q := by
  cases p; cases q
  simp_all
  exact funext slots

private theorem commute (w : Registration.Scan n) (i j : Fin n) (c : Batch.Command n)
    (valid : (c = .reject i ∧ w.current.pool.slots i = .registered) ∨
      (c = .loseReceipt i ∧ w.current.pool.slots i = .running)) :
    let update := fun x => step x (Batch.project j c)
    update ((Registration.complete w).pool.slots j) =
      if j ∈ w.todo then Registration.register (update (w.current.pool.slots j))
      else update (w.current.pool.slots j) := by
  rcases valid with ⟨rfl, held⟩ | ⟨rfl, held⟩ <;> by_cases same : j = i <;>
    simp [same, Batch.project, Registration.complete, Registration.register, held, step]

private theorem drop (w : Registration.Scan n) (b : Bool) {q : Retry.Model n}
    (moved : Retry.advance w.current (encode (.disappear i b)) = some q) :
    Retry.advance (Registration.complete w) (encode (.disappear i b)) =
      some (Registration.complete { w with current := q }) := by
  cases b <;> simp [encode, Retry.advance, Batch.next, Batch.enabled] at moved <;>
    obtain ⟨held, rfl⟩ := moved <;>
    simp [encode, Retry.advance, Batch.next, Batch.enabled, Registration.complete, held,
      Registration.register] <;>
    refine registry rfl rfl rfl rfl (fun j => ?_)
  · exact commute w i j (.reject i) (.inl ⟨rfl, held⟩)
  · exact commute w i j (.loseReceipt i) (.inr ⟨rfl, held⟩)

theorem forward (h : next w (.event e) = some u) :
    advance (projected w) e = some (projected u) := by
  simp [next] at h
  obtain ⟨can, t, moved, rfl⟩ := h
  obtain ⟨q, act, rfl⟩ := Option.map_eq_some_iff.mp moved
  have proj : Retry.advance (Registration.complete (underlying w)) (encode e) =
      some (Registration.complete { underlying w with current := q }) := by
    cases e with
    | disappear _ b => exact drop _ b act
    | normal ev =>
      apply Registration.forward
      simp [underlying, Registration.nextScan, encode] at act ⊢
      exact ⟨can, act⟩
  unfold advance
  rw [show (projected w).retry = Registration.complete (underlying w) from rfl, proj]
  rfl

theorem simulate (path : run w xs = some u) :
    play (projected w) (erase xs) = some (projected u) ∧
    u.todo.length + xs.count .visit = w.todo.length := by
  induction xs generalizing w with
  | nil =>
    obtain rfl := Option.some.inj path
    simp [play, erase]
  | cons x xs ih =>
    obtain ⟨v, head, tail⟩ := Option.bind_eq_some_iff.mp path
    obtain ⟨rest, count⟩ := ih tail
    cases x with
    | visit =>
      obtain ⟨eq, len⟩ := visit head
      change play (projected w) (erase xs) = _ ∧ _
      rw [← eq]
      exact ⟨rest, by simp; omega⟩
    | event ev =>
      change play (projected w) (ev :: erase xs) = _ ∧ _
      refine ⟨by simp [play, forward head, rest], ?_⟩
      simp [next] at head
      obtain ⟨_, _, _, rfl⟩ := head
      simpa using count

theorem atomic (begin : enter s = some w) (path : run w xs = some u) (done : u.todo = []) :
    play s (.normal (.batch (.submit true)) :: erase xs) = some u.current ∧
      xs.count .visit = n := by
  obtain ⟨rest, count⟩ := simulate path
  rw [show projected u = u.current by simp [projected, underlying, Registration.complete, done]]
    at rest
  obtain ⟨scan, start, rfl⟩ := Option.map_eq_some_iff.mp begin
  constructor
  · have first : advance s (.normal (.batch (.submit true))) =
        some (projected (lift s scan)) := by
      simp [advance, encode, Registration.begins start]
      rfl
    simpa [play, first] using rest
  · simp [Registration.enter] at start
    obtain ⟨_, rfl⟩ := start
    simpa [done, lift] using count

private theorem visits {x y : Registration.Scan n} {d : Nat}
    (h : Registration.executeScan x (List.replicate d .visit) = some y) (s : Model n) :
    run (lift s x) (List.replicate d .visit) = some (lift s y) := by
  induction d generalizing x with
  | zero => obtain rfl := Option.some.inj h; rfl
  | succ d ih =>
    rw [List.replicate_succ] at h ⊢
    obtain ⟨v, head, tail⟩ := Option.bind_eq_some_iff.mp h
    have one : next (lift s x) .visit = some (lift s v) := by
      simp [next, show underlying (lift s x) = x from rfl, head]
      rfl
    simpa [run, one] using ih tail

private theorem suffix {es : List (Event n)} (path : play s es = some t) :
    run ⟨s, []⟩ (es.map Action.event) = some ⟨t, []⟩ := by
  induction es generalizing s with
  | nil => obtain rfl := Option.some.inj path; rfl
  | cons e es ih =>
    obtain ⟨v, head, tail⟩ := Option.bind_eq_some_iff.mp path
    simpa [run, next, head] using ih tail

private theorem append {v : Walk n} {ys : List (Action n)} (left : run w xs = some v)
    (right : run v ys = some u) : run w (xs ++ ys) = some u := by
  induction xs generalizing w with
  | nil => obtain rfl := Option.some.inj left; exact right
  | cons x xs ih =>
    obtain ⟨q, head, tail⟩ := Option.bind_eq_some_iff.mp left
    simpa [run, head] using ih tail

-- Every accepted grant and continuation also have an implementation
-- schedule in which children start only after the last visit.
theorem exact_iff {es : List (Event n)} :
    play s (.normal (.batch (.submit true)) :: es) = some t ↔
      ∃ w xs, enter s = some w ∧ run w xs = some ⟨t, []⟩ ∧ erase xs = es ∧ xs.count .visit = n := by
  constructor
  · intro path
    obtain ⟨q, head, rest⟩ := Option.bind_eq_some_iff.mp path
    obtain ⟨r, grant, rfl⟩ := Option.map_eq_some_iff.mp head
    obtain ⟨v, u, opened, scan, done, rfl⟩ := Registration.realize grant
    have finish := visits scan s
    have tail := suffix rest
    rw [show lift s u = ⟨{ s with retry := u.current }, []⟩ by simp [lift, done]] at finish
    have first : enter s = some (lift s v) := by simp [enter, opened]
    have history := append finish tail
    refine ⟨_, _, first, history, ?_, (atomic first history rfl).2⟩
    simp [erase, List.filterMap_map, Function.comp_def]
  · rintro ⟨w, xs, start, history, rfl, _⟩
    exact (atomic start history rfl).1

private def pair : Model 2 := { retry := { pool := EnvironmentHandoff.start 2 } }
private def opened := (enter pair).getD ⟨pair, []⟩
private def early : List (Action 2) := [.visit, .event (.normal (.batch (.launch 0))),
  .event (.normal .loseOutput), .event (.disappear 0 true)]
private def gap := (run opened early).getD opened
private def last := (next gap .visit).getD gap

-- The first activity guard can vanish before the second registration.
-- Treating this intermediate state as a completed walk would give the
-- wrong answer about both the next registration and the second issue.
theorem temporary_zero :
    enter pair = some opened ∧ run opened early = some gap ∧
    Inert gap.current ∧ gap.todo = [1] ∧
    issue gap.current 0 = some .awaitingReceipt ∧ issue gap.current 1 = some .deferred ∧
    next gap (.event (.normal (.batch .observe))) = none ∧
    next gap (.event (.normal (.batch .leave))) = none ∧
    next gap .visit = some last ∧ last.todo = [] ∧ Batch.busy last.current.retry.pool ∧
    issue last.current 0 = some .awaitingReceipt ∧ issue last.current 1 = some .awaitingReceipt ∧
    Retry.intact last.current.retry = false :=
  ⟨rfl, rfl, ⟨rfl, .inl rfl⟩, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl⟩

end HoiminOracle.EnvironmentDisposal.Orphan.RegistrationWalk
