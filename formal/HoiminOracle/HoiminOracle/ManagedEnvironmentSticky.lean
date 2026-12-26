import HoiminOracle.ManagedEnvironmentClaims

namespace HoiminOracle.ManagedEnvironment.Contention.Sticky

open DrainAccounting (Counters)
open EnvironmentDisposal (Origin Termination Output)

-- Only the tests that actually leave a reusable handle need both reads.
-- Early refusals, hook failure and owner interruption can retire without
-- reaching either load. Other reasons for retirement stay abstract.
inductive Check where
  | pending
  | first (reapFailed : Bool)
  | both (r : Completion.Reads)
  deriving DecidableEq, Repr

def accepts : Check → Bool
  | .both r => !r.reapFailed && !r.joinFailed
  | _ => false

theorem necessary (r : Completion.Reads) (o : Origin) (t : Termination) (out : Output) :
    Completion.reusable (Completion.test r o t out) ↔
      accepts (.both r) ∧ out = .complete ∧ t ≠ .cancelled := by
  rw [Completion.reusable_iff]
  simp [accepts]
  grind

def Lost (x : Counters) : Prop := x.reapFailed ∨ x.joinFailed

-- At a cut, fill each missing load with the current flag. A later loss
-- can remove a candidate, never restore one.
def possible (x : Counters) : Check → Bool
  | .pending => !x.reapFailed && !x.joinFailed
  | .first bad => !bad && !x.joinFailed
  | .both r => accepts (.both r)

variable {k : Nat}

structure Monitor (k : Nat) where
  registry : State k := {}
  counters : Counters := {}
  checks : Fin k → Check := fun _ => .pending

inductive Input (k : Nat) where
  | request (c : Command k)
  | supervisor (e : DrainAccounting.Event)
  | reap (i : Fin k)
  | output (i : Fin k)
  deriving DecidableEq, Repr

def project : Input k → Option (Command k)
  | .request c => some c
  | _ => none

def write (m : Monitor k) (i : Fin k) (v : Check) : Monitor k :=
  { m with checks := fun j => if j = i then v else m.checks j }

-- Start a new observation on each claim. A true publication must carry
-- both successful loads. Neither flag participates in reserve.
def checked (m : Monitor k) : Command k → Option (Monitor k)
  | .act i .claim => some (write m i .pending)
  | .act i (.publish true) => if accepts (m.checks i) then some m else none
  | _ => some m

def advance (a : Fin k → Nat) (m : Monitor k) : Input k → Option (Monitor k)
  | .request c => do
    let n ← checked m c
    let q ← next a m.registry c
    some { n with registry := q }
  | .supervisor e => some { m with counters := DrainAccounting.update m.counters e }
  | .reap i =>
    if (m.registry.jobs i).phase = .holding ∧ m.checks i = .pending then
      some (write m i (.first m.counters.reapFailed))
    else none
  | .output i =>
    match m.checks i with
    | .first bad =>
      if (m.registry.jobs i).phase = .holding then
        some (write m i (.both ⟨bad, m.counters.joinFailed⟩))
      else none
    | _ => none

def execute (a : Fin k → Nat) (m : Monitor k) : List (Input k) → Option (Monitor k)
  | [] => some m
  | x :: xs => (advance a m x).bind fun n => execute a n xs

variable {a : Fin k → Nat} {m n : Monitor k} {i j : Fin k} {w : Nat}
    {x : Input k} {xs : List (Input k)} {c : Command k} {cs : List (Command k)}

theorem projection (path : execute a m xs = some n) :
    run a m.registry (xs.filterMap project) = some n.registry := by
  induction xs generalizing m with
  | nil => obtain rfl := Option.some.inj path; rfl
  | cons x xs ih =>
    obtain ⟨p, head, rest⟩ := Option.bind_eq_some_iff.mp path
    specialize ih rest
    cases x with
    | request c =>
      obtain ⟨_, _, more⟩ := Option.bind_eq_some_iff.mp head
      obtain ⟨_, ok, rhs⟩ := Option.bind_eq_some_iff.mp more
      obtain rfl := Option.some.inj rhs
      simpa [project, run, ok] using ih
    | supervisor e => obtain rfl := Option.some.inj head; exact ih
    | reap i =>
      simp [advance] at head
      obtain ⟨_, rfl⟩ := head
      exact ih
    | output i =>
      cases v : m.checks i <;> simp [advance, v] at head
      obtain ⟨_, rfl⟩ := head
      exact ih

def candidate (m : Monitor k) (i : Fin k) : Prop :=
  (m.registry.jobs i).reply = .reusable ∨
  ((m.registry.jobs i).phase = .holding ∧ possible m.counters (m.checks i))

private theorem monotone (x : Counters) (e : DrainAccounting.Event) (u : Check) :
    (Lost x → Lost (DrainAccounting.update x e)) ∧
    (possible (DrainAccounting.update x e) u → possible x u) := by
  cases e <;> cases u <;> simp [Lost, possible, DrainAccounting.update] <;> grind

private theorem request_step (loss : Lost m.counters)
    (h : advance a m (.request c) = some n) (i : Fin k) :
    Lost n.counters ∧ (candidate n i → candidate m i) := by
  obtain ⟨p, check, more⟩ := Option.bind_eq_some_iff.mp h
  obtain ⟨q, step, rhs⟩ := Option.bind_eq_some_iff.mp more
  obtain rfl := Option.some.inj rhs
  cases c with
  | close =>
    obtain rfl := Option.some.inj check
    simp [next] at step
    obtain ⟨_, rfl⟩ := step
    exact ⟨loss, id⟩
  | act j op =>
    obtain ⟨⟨y, s⟩, ok, rfl⟩ := Option.map_eq_some_iff.mp step
    by_cases same : i = j
    · subst i
      cases op with
      | claim =>
        obtain rfl := Option.some.inj check
        simp [move] at ok
        obtain ⟨queued, eq⟩ := ok
        split at eq <;> obtain ⟨rfl, rfl⟩ := Option.some.inj eq <;>
          simp [candidate, replace, write, possible, Lost, queued] at loss ⊢ <;> grind
      | publish good =>
        simp [move] at ok
        obtain ⟨held, rfl, rfl⟩ := ok
        cases good <;> simp [checked] at check
        · subst p; simp [loss, candidate, replace]
        · obtain ⟨passed, rfl⟩ := check
          cases v : m.checks j <;> simp [loss, v, candidate, replace, held, possible, accepts] at passed ⊢
          exact Or.inr passed
      | _ =>
        obtain rfl := Option.some.inj check
        simp [move] at ok
        obtain ⟨_, rfl, rfl⟩ := ok
        simp [loss, candidate, replace] <;> grind
    · cases op
      case' publish good => cases good
      all_goals simp [checked] at check
      all_goals try obtain ⟨_, rfl⟩ := check
      all_goals try subst p
      all_goals simp [loss, candidate, replace, write, same]

private theorem backwards (loss : Lost m.counters) (h : advance a m x = some n) :
    Lost n.counters ∧ ∀ i, candidate n i → candidate m i := by
  cases x with
  | request c =>
    refine ⟨?_, fun i => (request_step loss h i).2⟩
    cases c with
    | act i _ => exact (request_step loss h i).1
    | close =>
      obtain ⟨_, _, rhs⟩ := Option.bind_eq_some_iff.mp h
      obtain rfl := Option.some.inj rhs
      exact loss
  | supervisor e =>
    obtain rfl := Option.some.inj h
    refine ⟨(monotone _ _ .pending).1 loss, fun i => ?_⟩
    exact Or.imp_right (And.imp_right (monotone _ _ _).2)
  | reap j =>
    simp [advance] at h
    obtain ⟨⟨_, eq⟩, rfl⟩ := h
    refine ⟨loss, fun i => ?_⟩
    by_cases same : i = j <;> simp [candidate, write, same, eq, possible]
  | output j =>
    cases v : m.checks j <;> simp [advance, v] at h
    obtain ⟨_, rfl⟩ := h
    refine ⟨loss, fun i => ?_⟩
    by_cases same : i = j <;> simp [candidate, write, same, v, possible, accepts]

theorem cannot_restore (loss : Lost m.counters) (path : execute a m xs = some n) :
    Lost n.counters ∧ ∀ i, candidate n i → candidate m i := by
  induction xs generalizing m with
  | nil => obtain rfl := Option.some.inj path; exact ⟨loss, fun _ => id⟩
  | cons x xs ih =>
    obtain ⟨_, step, rest⟩ := Option.bind_eq_some_iff.mp path
    obtain ⟨lost, first⟩ := backwards loss step
    obtain ⟨last, tail⟩ := ih lost rest
    exact ⟨last, fun i h => first i (tail i h)⟩

theorem late (loss : Lost m.counters) (path : execute a m xs = some n)
    (fresh : (m.registry.jobs i).reply ≠ .reusable)
    (ok : Reports a n.registry w .reusable i) :
    Owns a m.registry w i ∧ possible m.counters (m.checks i) := by
  have old := (cannot_restore loss path).2 i (.inl ok.2)
  obtain ⟨held, check⟩ := old.resolve_left fresh
  exact ⟨⟨ok.1, held⟩, check⟩

theorem last_success (before : run a {} cs = some m.registry)
    (loss : Lost m.counters) (path : execute a m xs = some n)
    (fi : (m.registry.jobs i).reply ≠ .reusable)
    (fj : (m.registry.jobs j).reply ≠ .reusable)
    (hi : Reports a n.registry w .reusable i)
    (hj : Reports a n.registry w .reusable j) : i = j :=
  exclusive before (late loss path fi hi).1 (late loss path fj hj).1

def later (a : Fin k → Nat) (m : Monitor k) (w : Nat) (xs : List (Input k)) :=
  claims a w m.registry (xs.filterMap project)

private theorem split_claims (before : run a {} cs = some m.registry)
    (path : execute a m xs = some n) (w : Nat) :
    ((claims a w {} cs) ++ (later a m w xs)).Nodup := by
  rw [later, ← append_claims before]
  exact distinct (append_run before (projection path)) w

theorem no_reuse (before : run a {} cs = some m.registry)
    (loss : Lost m.counters) (path : execute a m xs = some n)
    (h : i ∈ later a m w xs) :
    Owns a n.registry w i ∨ Reports a n.registry w .retired i := by
  have post := append_run before (projection path)
  have all : i ∈ claims a w {} (cs ++ xs.filterMap project) :=
    (append_claims before _).symm ▸ List.mem_append_right _ h
  rcases (attributed post).mp all with held | good | bad
  · exact .inl held
  · have candidate := (cannot_restore loss path).2 i (.inl good.2)
    have prior : i ∈ claims a w {} cs := by
      rw [attributed before]
      rcases candidate with r | ⟨active, _⟩
      · exact .inr (.inl ⟨good.1, r⟩)
      · exact .inl ⟨good.1, active⟩
    have disjoint := (List.nodup_append.mp (split_claims before path w)).2.2
    exact False.elim (disjoint i prior i h rfl)
  · exact .inr bad

private theorem no_owner {q : State k} (path : run a {} cs = some q)
    (retired : Reports a q w .retired i) (held : Owns a q w j) : False := by
  have endState : prior (q.slots w) = .retired := by
    rcases accounted path w with clear | done
    · exact False.elim (clear.1 i retired)
    exact done.2
  rcases reachable path w with quiet | ⟨reserved, _⟩
  · exact quiet.2 j held
  rcases reserved with h | h <;> simp [h, prior] at endState

-- Claims are granted reservations, not attempts. Refused attempts and
-- old replies can be interleaved anywhere in this suffix.
theorem per_worker (before : run a {} cs = some m.registry)
    (loss : Lost m.counters) (path : execute a m xs = some n) (w : Nat) :
    (later a m w xs).length ≤ 1 := by
  have post := append_run before (projection path)
  have unique : ∀ i ∈ later a m w xs, ∀ j ∈ later a m w xs, i = j := by
    intro i hi j hj
    rcases no_reuse before loss path hi with first | first <;>
      rcases no_reuse before loss path hj with second | second
    · exact exclusive post first second
    · exact False.elim (no_owner post second first)
    · exact False.elim (no_owner post first second)
    · exact only_retirement post first second
  have nodup := (List.nodup_append.mp (split_claims before path w)).2.1
  generalize later a m w xs = ys at *
  match ys with
  | [] | [_] => simp
  | i :: j :: rest =>
    have eq := unique i (by simp) j (by simp)
    exact False.elim ((List.nodup_cons.mp nodup).1 (by simp [eq]))

def pendingReads (i : Fin k) : Check → List (Input k)
  | .pending => [.reap i, .output i]
  | .first _ => [.output i]
  | .both _ => []

-- No further failures in this witness. A held request with a complete
-- non-cancelled receipt can still publish exactly when its remaining
-- loads would succeed now.
theorem finish_now (a : Fin k → Nat) (held : (m.registry.jobs i).phase = .holding) :
    (execute a m (pendingReads i (m.checks i) ++ [.request (.act i (.publish true))])).isSome =
      possible m.counters (m.checks i) := by
  cases v : m.checks i <;>
    simp [pendingReads, execute, advance, checked, held, v, possible, write, accepts, next, move]
  all_goals split <;> simp_all

-- Shutdown uses a separate series of loads. At its first observation
-- the activity counts may have changed, but published failures persist.
theorem blocked {r : Drain.Reads} {last : DispatchRegistration.Frame}
    (loss : Lost m.counters) (path : execute a m xs = some n)
    (same : n.counters.reapFailed = last.counts.reapFailed ∧
      n.counters.joinFailed = last.counts.joinFailed)
    (gap : DispatchRegistration.Gap last r.lifecycle) (ordered : Drain.Ordered r)
    (workers now deadline : Nat) :
    Drain.authorize workers (snapshot workers n.registry) r now deadline = none := by
  apply Drain.permanent gap _ ordered
  rw [← same.1, ← same.2]
  exact (cannot_restore loss path).1

private def worker (_ : Fin 3) : Nat := 0

private def beginCall (i : Fin 3) : List (Input 3) :=
  [.request (.act i .submit), .request (.act i .poll), .request (.act i .claim)]

private def prefixSteps : List (Input 3) :=
  beginCall 0 ++ [.reap 0, .supervisor (.reap false)]

private def suffixSteps : List (Input 3) :=
  [.output 0, .request (.act 0 (.publish true)), .request (.act 0 .release)] ++
  beginCall 1 ++ [.reap 1, .output 1, .request (.act 1 (.publish false)),
    .request (.act 1 .release)] ++ beginCall 2 ++ [.request (.act 2 .release)]

private def start : Monitor 3 := { counters := DrainAccounting.total [.spawned, .queued] }
private def cut := (execute worker start prefixSteps).getD {}
private def final := (execute worker cut suffixSteps).getD {}

-- Start from the same failed peer as Completion.stale_reap. The first
-- caller has not collected its result when the last reset is granted.
theorem tight :
    execute worker start prefixSteps = some cut ∧ Lost cut.counters ∧
    execute worker cut suffixSteps = some final ∧
    later worker cut 0 suffixSteps = [1] ∧
    (cut.registry.jobs 0).reply = .pending ∧
    (final.registry.jobs 0).reply = .reusable ∧
    (final.registry.jobs 1).reply = .retired ∧
    (final.registry.jobs 2).reply = .unavailable ∧ final.registry.slots 0 = .retired :=
  ⟨rfl, .inl rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl⟩

end HoiminOracle.ManagedEnvironment.Contention.Sticky
