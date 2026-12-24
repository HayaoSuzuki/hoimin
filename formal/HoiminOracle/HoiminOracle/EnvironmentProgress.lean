import HoiminOracle.EnvironmentHandoff

namespace HoiminOracle.EnvironmentHandoff.Progress

open EnvironmentDisposal EnvironmentDisposal.Batch

-- Count remaining local milestones. A funded submit can pay for many
-- registrations at once. Repeated polls and cutoffs have no such bound.
def cost : State → Nat
  | .owed => 3
  | .registered => 2
  | .running => 1
  | .terminal _ | .lost | .rejected => 0

variable {n : Nat} {s t : Registry n} {c : Command n}

def remaining (s : Registry n) : Nat :=
  ((List.finRange n).map fun i => cost (s.slots i)).sum

private theorem sum_decreases (f g : Fin n → Nat) (weak : ∀ i, g i ≤ f i)
    (xs : List (Fin n)) :
    (xs.map g).sum ≤ (xs.map f).sum ∧
      (∀ i ∈ xs, g i < f i → (xs.map g).sum < (xs.map f).sum) := by
  induction xs with
  | nil => simp
  | cons x xs ih =>
    have head := weak x
    simp only [List.map_cons, List.sum_cons]
    refine ⟨Nat.add_le_add head ih.1, fun i mem strict => ?_⟩
    rcases List.mem_cons.mp mem with rfl | tail
    · exact Nat.add_lt_add_of_lt_of_le strict ih.1
    · exact Nat.add_lt_add_of_le_of_lt head (ih.2 i tail strict)

-- Only these commands consume milestones. Finishes may publish any
-- supplied outcome, including timeouts or failed exit codes.
def consumes : Command n → Bool
  | .submit funded => funded
  | .launch _ | .finish _ _ => true
  | _ => false

theorem decreases (h : next s c = some t) (move : consumes c) :
    remaining t < remaining s := by
  have enabledAt : enabled s c := by simpa [next] using congrArg Option.isSome h
  have atSlot (i : Fin n) : t.slots i = step (s.slots i) (Batch.project i c) :=
    projection (cs := [c]) (by simp [execute, h]) i
  have weak (i : Fin n) : cost (t.slots i) ≤ cost (s.slots i) := by
    rw [atSlot]
    cases c <;> simp [consumes] at move <;> simp [Batch.project, move] <;>
      (try split) <;> cases s.slots i <;> simp [cost, step]
  have strict : ∃ i, cost (t.slots i) < cost (s.slots i) := by
    cases c <;> simp [consumes] at move
    · subst_vars
      simp [enabled, pending, List.mem_finRange] at enabledAt
      obtain ⟨i, owed⟩ := enabledAt.2
      exact ⟨i, by simp [atSlot, Batch.project, owed, cost, step]⟩
    · rename_i i
      simp [enabled] at enabledAt
      exact ⟨i, by simp [atSlot, Batch.project, enabledAt, cost, step]⟩
    · rename_i i _
      simp [enabled] at enabledAt
      exact ⟨i, by simp [atSlot, Batch.project, enabledAt, cost, step]⟩
  obtain ⟨i, less⟩ := strict
  exact (sum_decreases _ _ weak (List.finRange n)).2 i (List.mem_finRange i) less

private theorem append {u : Registry n} {xs ys : List (Command n)}
    (first : execute s xs = some t) (second : execute t ys = some u) :
    execute s (xs ++ ys) = some u := by
  induction xs generalizing s with
  | nil => simp [execute] at first; exact first.symm ▸ second
  | cons c xs ih =>
    obtain ⟨v, head, tail⟩ := Option.bind_eq_some_iff.mp first
    simp [execute, head, ih tail]

-- A cooperative suffix uses available funding, launches each registered
-- child and eventually receives its result. No new rejection, lost
-- receipt, cutoff or observation-only loop is required.
def cooperative (outcomes : Fin n → Outcome) : Command n → Prop
  | .acquire | .leave | .submit true | .launch _ => True
  | .finish i result => result = outcomes i
  | _ => False

private theorem advance_some (proof : quiet s) (openWork : ¬ Settled s)
    (outcomes : Fin n → Outcome) :
    ∃ cs t, execute s cs = some t ∧ quiet t ∧ remaining t < remaining s ∧
      cs.length ≤ 3 ∧ ∀ c ∈ cs, cooperative outcomes c := by
  by_cases active : busy s
  · simp [busy, List.mem_finRange] at active
    obtain ⟨i, waiting⟩ := active
    let c : Command n := if s.slots i = .registered then .launch i else .finish i (outcomes i)
    have can : (next s c).isSome := by
      rcases waiting with slot | slot <;> simp [c, next, enabled, slot]
    obtain ⟨t, h⟩ := Option.isSome_iff_exists.mp can
    refine ⟨[c], t, by simp [execute, h], quiet_next h proof,
      decreases h (by unfold c; split <;> rfl), by simp, ?_⟩
    simp only [List.mem_singleton, forall_eq]
    unfold c
    split <;> simp [cooperative]
  · have idle : busy s = false := by simpa using active
    have owed : pending s := by unfold Settled at openWork; simp_all
    let ready := { s with owner := Owner.ready }
    have can : (next ready (.submit true)).isSome :=
      (submit_iff true).mpr ⟨rfl, proof, rfl, idle, owed⟩
    obtain ⟨t, h⟩ := Option.isSome_iff_exists.mp can
    have one : execute ready [.submit true] = some t := by simp [execute, h]
    refine ⟨_, t, append (renew proof) one, quiet_next h proof,
      decreases (s := ready) h rfl, ?_, ?_⟩
    · cases s.owner <;> simp [renewal]
    · cases s.owner <;> simp [renewal, cooperative]

theorem settle {s : Registry n} (proof : quiet s) (outcomes : Fin n → Outcome) :
    ∃ cs t, execute s cs = some t ∧ Settled t ∧
      cs.length ≤ 3 * remaining s ∧ ∀ c ∈ cs, cooperative outcomes c := by
  by_cases done : Settled s
  · exact ⟨[], s, rfl, done, by simp, by simp⟩
  obtain ⟨xs, u, left, stable, less, size, good⟩ := advance_some proof done outcomes
  obtain ⟨ys, t, right, final, bound, rest⟩ := settle stable outcomes
  refine ⟨xs ++ ys, t, append left right, final, by rw [List.length_append]; omega, ?_⟩
  intro c mem
  exact (List.mem_append.mp mem).elim (good c) (rest c)
termination_by remaining s

theorem bounded (outcomes : Fin n → Outcome) :
    ∃ cs t, execute (start n) cs = some t ∧ Settled t ∧
      cs.length ≤ 9 * n ∧ ∀ c ∈ cs, cooperative outcomes c := by
  obtain ⟨cs, t, accepted, done, bound, good⟩ := settle (s := start n) rfl outcomes
  refine ⟨cs, t, accepted, done, ?_, good⟩
  simp [remaining, start, cost, List.map_const', List.sum_replicate_nat] at bound
  omega

def retryCycle : List (Command 1) := [.submit true, .cutoff 0, .leave, .acquire]

-- One funded attempt returns the same command, even with fresh owners.
-- Observe the entire one-worker registry, including the owner's credit.
private def fields (s : Registry 1) :=
  (s.owner, s.sealed, s.reaped, s.drained, s.slots 0)

private theorem cycle_once : execute (start 1) retryCycle = some (start 1) := by
  have check : (execute (start 1) retryCycle).map fields = some (fields (start 1)) := by
    decide +kernel
  obtain ⟨⟨owner, sealed, reaped, drained, slots⟩, accepted, same⟩ :=
    Option.map_eq_some_iff.mp check
  simp [fields, start] at same
  obtain ⟨rfl, rfl, rfl, rfl, zero⟩ := same
  have allOwed : slots = fun _ => .owed := by
    funext i
    rw [show i = 0 by omega, zero]
  subst slots
  exact accepted

theorem repeated_cutoff (k : Nat) :
    execute (start 1) (List.replicate k retryCycle).flatten = some (start 1) ∧
    ¬ Settled (start 1) := by
  refine ⟨?_, fun done => Bool.noConfusion (show true = false from done.1)⟩
  induction k with
  | zero => rfl
  | succ k ih =>
    rw [List.replicate_succ, List.flatten_cons]
    exact append cycle_once ih

end HoiminOracle.EnvironmentHandoff.Progress
