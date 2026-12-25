import HoiminOracle.EnvironmentDisposalBatch

namespace HoiminOracle.EnvironmentDisposal.Retry

open Batch

-- The initial drain certificates remain part of the batch history.
-- A subsequent cleanup task can invalidate the supervisor's evidence.
-- A waiting caller's own timeout never sets either failure flag.
structure Model (n : Nat) where
  pool : Registry n := {}
  lostReap : Bool := false
  lostOutput : Bool := false

inductive Event (n : Nat) where
  | batch (cmd : Command n)
  | loseReap | loseOutput
  deriving Repr, DecidableEq

variable {n : Nat} {s t : Model n} {e : Event n} {es : List (Event n)}

def intact (s : Model n) := !s.lostReap && !s.lostOutput

def advance (s : Model n) : Event n → Option (Model n)
  | .loseReap => if busy s.pool && !s.lostReap then some { s with lostReap := true } else none
  | .loseOutput => if busy s.pool && !s.lostOutput then some { s with lostOutput := true } else none
  | .batch c =>
    if intact s || c != .submit true then
      (next s.pool c).map fun pool => { s with pool }
    else none

def run (s : Model n) : List (Event n) → Option (Model n)
  | [] => some s
  | e :: es => (advance s e).bind fun u => run u es

def commands (es : List (Event n)) : List (Command n) :=
  es.filterMap fun e => match e with
    | .batch c => some c
    | _ => none

theorem submit_iff (funded : Bool) :
    (advance s (.batch (.submit funded))).isSome ↔
    intact s ∧ s.pool.owner = .ready ∧ quiet s.pool ∧ funded ∧
      busy s.pool = false ∧ pending s.pool := by
  cases funded <;> cases h : intact s <;> simp [advance, h, next, enabled, and_assoc]

private theorem batch_step {c : Command n} (h : advance s (.batch c) = some t) :
    (intact s || c != .submit true) ∧ next s.pool c = some t.pool ∧
      t.lostReap = s.lostReap ∧ t.lostOutput = s.lostOutput := by
  simp [advance] at h
  obtain ⟨ok, p, accepted, rfl⟩ := h
  exact ⟨by simpa using ok, accepted, rfl, rfl⟩

theorem refines (h : run s es = some t) : execute s.pool (commands es) = some t.pool := by
  induction es generalizing s with
  | nil => simp [run] at h; simp [commands, execute, h]
  | cons e es ih =>
    obtain ⟨u, first, rest⟩ := Option.bind_eq_some_iff.mp h
    have tail := ih rest
    cases e with
    | batch c =>
      change execute s.pool (c :: commands es) = some t.pool
      simp [execute, (batch_step first).2.1, tail]
    | loseReap | loseOutput =>
      simp [advance] at first
      obtain ⟨_, rfl⟩ := first
      exact tail

theorem sticky (h : run s es = some t) :
    (s.lostReap → t.lostReap) ∧ (s.lostOutput → t.lostOutput) := by
  induction es generalizing s with
  | nil => simp [run] at h; simp [h]
  | cons e es ih =>
    obtain ⟨u, first, rest⟩ := Option.bind_eq_some_iff.mp h
    have later := ih rest
    cases e with
    | batch c => simpa [(batch_step first).2.2.1, (batch_step first).2.2.2] using later
    | loseReap | loseOutput =>
      simp [advance] at first
      obtain ⟨_, rfl⟩ := first
      simp at later
      grind

theorem no_resubmit (lost : intact s = false) (h : run s es = some t) :
    .submit true ∉ commands es := by
  induction es generalizing s with
  | nil => simp [commands]
  | cons e es ih =>
    obtain ⟨u, first, rest⟩ := Option.bind_eq_some_iff.mp h
    have stable := sticky (s := s) (t := u) (es := [e]) (by simp [run, first])
    have still : intact u = false := by unfold intact at *; grind
    have tail := ih still rest
    cases e with
    | batch c =>
      have different := (batch_step first).1
      simp [lost] at different
      exact List.not_mem_cons_of_ne_of_not_mem (Ne.symm different) tail
    | loseReap | loseOutput => exact tail

-- Previously admitted children can still publish. No later owner can
-- consume a returned command or silently forget its deferred report.
theorem deferred_forever (lost : intact s = false) (h : run s es = some t)
    (i : Fin n) (owed : s.pool.slots i = .owed) :
    t.pool.slots i = .owed ∧ snapshot t.pool i = some .deferred ∧
    (commands es).count (.launch i) = 0 := by
  have accepted := refines h
  have same : t.pool.slots i = .owed := by
    rw [projection accepted i, owed]
    have missing := no_resubmit lost h
    generalize commands es = cs at *
    clear accepted
    induction cs with
    | nil => rfl
    | cons c cs ih =>
      simp at missing
      have unchanged : step .owed (Batch.project i c) = .owed := by
        cases c <;> simp [Batch.project, step] <;> grind [step]
      simp only [List.map_cons, EnvironmentDisposal.run, List.foldl_cons, unchanged]
      exact ih missing.2
  have count := starts accepted i
  simp [owed, same, started] at count
  exact ⟨same, by simp [snapshot, same, observe], count⟩

end HoiminOracle.EnvironmentDisposal.Retry
