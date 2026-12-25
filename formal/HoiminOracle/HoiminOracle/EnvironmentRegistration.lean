import HoiminOracle.EnvironmentRetry

namespace HoiminOracle.EnvironmentDisposal.Registration

open Batch Retry

-- A single funded submit_pending call holds the registry mutex until
-- every lease has been visited. A child can launch or lose supervisor
-- evidence while the mutex still excludes publication and observation.
structure Scan (n : Nat) where
  current : Model n
  todo : List (Fin n)

inductive Action (n : Nat) where
  | visit
  | event (e : Event n)
  deriving Repr, DecidableEq

variable {n : Nat} {s : Model n} {w u : Scan n} {e : Event n} {xs : List (Action n)}

def enter (s : Model n) : Option (Scan n) :=
  if intact s && enabled s.pool (.submit true) then
    some ⟨{ s with pool := { s.pool with owner := .spent } }, List.finRange n⟩
  else none

def concurrent : Event n → Bool
  | .batch (.launch _) | .loseReap | .loseOutput => true
  | _ => false

def register (x : State) : State := if x = .owed then .registered else x

def nextScan (w : Scan n) : Action n → Option (Scan n)
  | .visit => match w.todo with
    | [] => none
    | i :: rest =>
      let pool := w.current.pool
      let slots := fun j => if j = i then register (pool.slots j) else pool.slots j
      some ⟨{ w.current with pool := { pool with slots } }, rest⟩
  | .event e =>
    if w.todo.isEmpty || concurrent e then
      (Retry.advance w.current e).map fun current => { w with current }
    else none

def executeScan (w : Scan n) : List (Action n) → Option (Scan n)
  | [] => some w
  | a :: rest => (nextScan w a).bind fun v => executeScan v rest

-- Complete the invisible part of the scan in the abstract state.
-- The real pending commands remain untouched until their own visits.
def complete (w : Scan n) : Model n :=
  let pool := w.current.pool
  let slots := fun i => if i ∈ w.todo then register (pool.slots i) else pool.slots i
  { w.current with pool := { pool with slots } }

def eraseVisits (xs : List (Action n)) : List (Event n) :=
  xs.filterMap fun a => match a with
    | .visit => none
    | .event e => some e

theorem enter_iff : (enter s).isSome ↔ (Retry.advance s (.batch (.submit true))).isSome := by
  simp [enter, Retry.submit_iff, enabled, and_assoc]

theorem begins (h : enter s = some w) :
    Retry.advance s (.batch (.submit true)) = some (complete w) := by
  simp [enter] at h
  obtain ⟨⟨good, can⟩, rfl⟩ := h
  simp [Retry.advance, good, submit_effect can, complete, List.mem_finRange]
  funext i
  cases s.pool.slots i <;> rfl

theorem visit (h : nextScan w .visit = some u) :
    complete u = complete w ∧ u.todo.length + 1 = w.todo.length := by
  cases w with
  | mk current todo =>
    cases todo with
    | nil => simp [nextScan] at h
    | cons i rest =>
      simp [nextScan] at h
      subst u
      simp [complete]
      funext j
      by_cases same : j = i
      · subst j
        cases current.pool.slots i <;> simp [register]
      · simp [same]

theorem mutex (held : w.todo ≠ []) (waits : concurrent e = false) :
    nextScan w (.event e) = none := by
  simp [nextScan, held, waits]

private theorem busy_complete (h : busy w.current.pool) : busy (complete w).pool := by
  simp [busy, List.mem_finRange] at h ⊢
  obtain ⟨i, live⟩ := h
  exact ⟨i, by rcases live with eq | eq <;> simp [complete, eq, register]⟩

private theorem launch {i : Fin n} {t : Model n}
    (h : Retry.advance w.current (.batch (.launch i)) = some t) :
    Retry.advance (complete w) (.batch (.launch i)) =
      some (complete { w with current := t }) := by
  simp [Retry.advance, launch_effect] at h
  obtain ⟨held, rfl⟩ := h
  simp [Retry.advance, launch_effect, complete, held, register]
  funext j
  by_cases same : j = i <;> simp [same]

theorem forward (h : nextScan w (.event e) = some u) :
    Retry.advance (complete w) e = some (complete u) := by
  simp [nextScan] at h
  obtain ⟨can, t, step, rfl⟩ := h
  rcases can with idle | early
  · simpa [complete, idle] using step
  cases e with
  | batch c =>
    cases c <;> simp [concurrent] at early
    exact launch step
  | loseReap | loseOutput =>
    simp [Retry.advance] at step
    obtain ⟨⟨live, ok⟩, rfl⟩ := step
    simp [Retry.advance, busy_complete live, show (complete w).lostReap = w.current.lostReap from rfl,
      show (complete w).lostOutput = w.current.lostOutput from rfl, ok]
    <;> rfl

theorem simulate (h : executeScan w xs = some u) :
    Retry.run (complete w) (eraseVisits xs) = some (complete u) := by
  induction xs generalizing w with
  | nil => simp [executeScan] at h; simp [eraseVisits, Retry.run, h]
  | cons a xs ih =>
    obtain ⟨v, first, rest⟩ := Option.bind_eq_some_iff.mp h
    cases a with
    | visit =>
      change Retry.run (complete w) (eraseVisits xs) = _
      rw [← (visit first).1]
      exact ih rest
    | event e =>
      change Retry.run (complete w) (e :: eraseVisits xs) = _
      simp [Retry.run, forward first, ih rest]

theorem atomic (start : enter s = some w) (h : executeScan w xs = some u)
    (released : u.todo = []) :
    Retry.run s (.batch (.submit true) :: eraseVisits xs) = some u.current := by
  have replay := simulate h
  rw [show complete u = u.current by simp [complete, released]] at replay
  simp [Retry.run, begins start, replay]

theorem visit_count (h : executeScan w xs = some u) :
    u.todo.length + xs.count .visit = w.todo.length := by
  induction xs generalizing w with
  | nil => simp [executeScan] at h; simp [h]
  | cons a xs ih =>
    obtain ⟨v, first, rest⟩ := Option.bind_eq_some_iff.mp h
    have tail := ih rest
    cases a with
    | visit =>
      have one := (visit first).2
      simp
      omega
    | event e =>
      simp [nextScan] at first
      obtain ⟨_, _, _, rfl⟩ := first
      simpa using tail

private theorem finish_visits (w : Scan n) :
    ∃ u, executeScan w (List.replicate w.todo.length .visit) = some u ∧ u.todo = [] := by
  cases todo : w.todo with
  | nil => exact ⟨w, rfl, todo⟩
  | cons i rest =>
    have can : (nextScan w .visit).isSome := by simp [nextScan, todo]
    obtain ⟨v, first⟩ := Option.isSome_iff_exists.mp can
    have fewer := (visit first).2
    rw [todo, List.length_cons] at fewer
    obtain ⟨u, tail, empty⟩ := finish_visits v
    refine ⟨u, ?_, empty⟩
    rw [List.length_cons, List.replicate_succ, executeScan, first, ← Nat.succ.inj fewer]
    exact tail
termination_by w.todo.length
decreasing_by exact Nat.lt_of_succ_le (Nat.le_of_eq (visit first).2)

-- Conversely the scheduler can let registration finish before any
-- child runs. Every admitted atomic batch has this concrete execution.
theorem realize {t : Model n} (h : Retry.advance s (.batch (.submit true)) = some t) :
    ∃ w u, enter s = some w ∧ executeScan w (List.replicate n .visit) = some u ∧
      u.todo = [] ∧ u.current = t := by
  obtain ⟨w, start⟩ := Option.isSome_iff_exists.mp ((enter_iff (s := s)).mpr (by simp [h]))
  obtain ⟨u, done, empty⟩ := finish_visits w
  have size : w.todo.length = n := by
    simp [enter] at start
    obtain ⟨_, rfl⟩ := start
    simp
  rw [size] at done
  refine ⟨w, u, start, done, empty, ?_⟩
  have actual := atomic start done empty
  have none : eraseVisits (n := n) (List.replicate n .visit) = [] := by
    simp [eraseVisits]
  rw [none] at actual
  simpa [Retry.run, h] using actual.symm

end HoiminOracle.EnvironmentDisposal.Registration
