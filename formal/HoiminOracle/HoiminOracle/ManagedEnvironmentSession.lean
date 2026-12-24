import HoiminOracle.ManagedEnvironmentPool

namespace HoiminOracle.ManagedEnvironment.Pool.Session

-- Pool models a local nonzero exit as .kill. Only the scheduler knows
-- whether it belongs to an admitted mutant or to the baseline.
structure Model where
  pool : State := {}
  passed : Bool := false
  kills : Nat := 0

def allowed (s : Model) : Command → Bool
  | .worker w _ => s.passed || w == 0
  | _ => true

def baselineFailure (s : Model) (c : Command) : Bool :=
  !s.passed && s.pool.gate == .accepting && (c == .worker 0 .kill || c == .worker 0 .timeout)

def expand (s : Model) (c : Command) : List Command :=
  if baselineFailure s c then [c, .stop] else [c]

def score (s : Model) (c : Command) : Nat :=
  if s.passed && s.pool.gate == .accepting then
    match c with
    | .worker _ .kill => 1
    | _ => 0
  else 0

def next (n : Nat) (s : Model) (c : Command) : Option Model :=
  if allowed s c then
    (Pool.run n s.pool (expand s c)).map fun pool =>
      { pool, passed := s.passed || (s.pool.gate == .accepting && c == .worker 0 .pass)
        kills := s.kills + score s c }
  else none

def run (n : Nat) (s : Model) : List Command → Option Model
  | [] => some s
  | c :: cs => (next n s c).bind fun t => run n t cs

variable {n : Nat} {s t : Model} {c : Command} {cs : List Command}

theorem transition (h : next n s c = some t) :
    allowed s c ∧ Pool.run n s.pool (expand s c) = some t.pool ∧
    t.passed = (s.passed || (s.pool.gate == .accepting && c == .worker 0 .pass)) ∧
    t.kills = s.kills + score s c := by
  simp [next] at h
  obtain ⟨ok, p, accepted, rfl⟩ := h
  exact ⟨ok, accepted, rfl, rfl⟩

private theorem append_run {p q r : State} {xs ys : List Command}
    (h : Pool.run n p xs = some q) (g : Pool.run n q ys = some r) :
    Pool.run n p (xs ++ ys) = some r := by
  induction xs generalizing p with
  | nil => simp [Pool.run] at h; exact h.symm ▸ g
  | cons x xs ih =>
    obtain ⟨u, first, rest⟩ := Option.bind_eq_some_iff.mp h
    simp [Pool.run, first, ih rest]

-- Every scheduled session inherits the arbitrary-pool accounting and
-- admission theorems, including the stop paired with a failed baseline.
theorem refines (h : run n s cs = some t) :
    ∃ events, Pool.run n s.pool events = some t.pool := by
  induction cs generalizing s with
  | nil =>
    simp [run] at h
    subst t
    exact ⟨[], rfl⟩
  | cons c cs ih =>
    obtain ⟨u, first, rest⟩ := Option.bind_eq_some_iff.mp h
    obtain ⟨events, tail⟩ := ih rest
    exact ⟨_, append_run (transition first).2.1 tail⟩

theorem before_pass (h : run n s cs = some t) (base : s.passed = false)
    (missing : Command.worker 0 .pass ∉ cs) :
    t.passed = false ∧ t.kills = s.kills ∧
      ∀ w e, Command.worker w e ∈ cs → w = 0 := by
  induction cs generalizing s with
  | nil =>
    simp [run] at h
    subst t
    simp [base]
  | cons c cs ih =>
    obtain ⟨u, first, rest⟩ := Option.bind_eq_some_iff.mp h
    obtain ⟨ok, _, pass, hits⟩ := transition first
    simp at missing
    have notPass : (c == .worker 0 .pass) = false := by simp [Ne.symm missing.1]
    simp [base, score, notPass] at pass hits
    obtain ⟨final, count, peers⟩ := ih rest pass missing.2
    refine ⟨final, count.trans hits, fun w e mem => ?_⟩
    rcases List.mem_cons.mp mem with rfl | later
    · simp [allowed, base] at ok
      exact ok
    · exact peers _ _ later

theorem failure_closes (h : next n s c = some t) (bad : baselineFailure s c) :
    t.pool.gate = .closed ∧ t.passed = false ∧ t.kills = s.kills := by
  obtain ⟨_, accepted, pass, hits⟩ := transition h
  rw [expand, if_pos bad] at accepted
  obtain ⟨p, _, tail⟩ := Option.bind_eq_some_iff.mp accepted
  simp [Pool.run, Pool.next] at tail
  have closed := congrArg State.gate tail.2
  simp [baselineFailure] at bad
  rcases bad with ⟨⟨base, _⟩, rfl | rfl⟩ <;> simp_all [score]

-- Once the scheduler stops, late results still settle leases. They
-- cannot pass a pending baseline or affect an already reported score.
theorem closed_results (h : run n s cs = some t) (closed : s.pool.gate ≠ .accepting) :
    t.passed = s.passed ∧ t.kills = s.kills ∧ Pool.run n s.pool cs = some t.pool := by
  induction cs generalizing s with
  | nil => simp [run] at h; simp [Pool.run, h]
  | cons c cs ih =>
    obtain ⟨u, first, rest⟩ := Option.bind_eq_some_iff.mp h
    obtain ⟨_, one, pass, kills⟩ := transition first
    have shut : (s.pool.gate == .accepting) = false := by simp [closed]
    simp [expand, baselineFailure, score, shut] at one pass kills
    obtain ⟨final, count, tail⟩ := ih rest (stays_closed closed one)
    exact ⟨final.trans pass, count.trans kills, append_run one tail⟩

theorem finalization_only {u : Model} (h : next n s c = some t) (bad : baselineFailure s c)
    (rest : run n t cs = some u) (i : Nat) :
    Pool.next n u.pool (.worker i .create) = none ∧
    Pool.next n u.pool (.worker i .reset) = none ∧
    Pool.next n u.pool (.worker i .launch) = none := by
  obtain ⟨_, history⟩ := refines rest
  exact no_new_work (by simp [(failure_closes h bad).1]) history i

end HoiminOracle.ManagedEnvironment.Pool.Session
