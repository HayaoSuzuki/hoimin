import HoiminOracle.ManagedEnvironmentPool
import HoiminOracle.EnvironmentDisposalBatch

namespace HoiminOracle.EnvironmentHandoff

open EnvironmentDisposal
open ManagedEnvironment

-- Take one snapshot of the drained pool before any batch submission.
-- Batch indices are dense. The worker numbers they refer to need not be.
def ids (n : Nat) (p : Pool.State) : List Nat :=
  (List.range n).filter fun w => (Pool.next n p (.worker w .destroy)).isSome

variable {n w : Nat} {p : Pool.State} {history : List Pool.Command}

theorem coverage (h : Pool.run n {} history = some p) (drained : p.gate = .drained)
    (hw : w < n) :
    (∃ i, (ids n p).get i = w) ↔
    (Pool.project w history).count .destroy < (Pool.project w history).count .create := by
  rw [← List.mem_iff_get, ← Pool.destroy_iff_owed h drained hw]
  simp [ids, hw]

theorem unique (i j : Fin (ids n p).length)
    (same : (ids n p).get i = (ids n p).get j) : i = j := by
  have distinct : (ids n p).Nodup := List.Pairwise.filter _ List.nodup_range
  have different := List.pairwise_iff_getElem.mp distinct
  rcases Nat.lt_trichotomy i.val j.val with lt | eq | gt
  · exact False.elim (different _ _ i.isLt j.isLt lt same)
  · exact Fin.ext eq
  · exact False.elim (different _ _ j.isLt i.isLt gt same.symm)

theorem eligible (i : Fin (ids n p).length) :
    p.gate = .drained ∧
      (p.slots ((ids n p).get i) = .retired ∨ p.slots ((ids n p).get i) = .dirty) := by
  have enabled := (List.mem_filter.mp ((ids n p).get_mem i)).2
  simp only [Pool.next] at enabled
  split at enabled
  · exact destroy_after_drain _ _ (by simpa using enabled)
  · contradiction

-- The first owner already holds the lock and both drain certificates.
def start (size : Nat) : Batch.Registry size :=
  { owner := .ready, sealed := true, reaped := true, drained := true }

theorem funded_iff :
    (Batch.next (start (ids n p).length) (.submit true)).isSome ↔ ids n p ≠ [] := by
  rw [Batch.submit_iff]
  cases h : ids n p <;> simp [start, Batch.quiet, Batch.pending, Batch.busy, List.mem_finRange]

theorem registers_all {t : Batch.Registry n}
    (h : Batch.next (start n) (.submit true) = some t) (i : Fin n) :
    t.slots i = .registered :=
  (Batch.registers_iff_owed h i).mpr rfl

-- A registration is revocable. Commit the abstract destroy at launch
-- or permanent rejection. A rejected command has zero child starts.
def events (i : Fin n) : Batch.Command n → List Event
  | .reject j => if i = j then [.destroy, .leak] else []
  | .launch j => if i = j then [.destroy] else []
  | .finish j o => if i = j then [if o = ⟨.exit 0, true⟩ then .removed else .leak] else []
  | .loseReceipt j => if i = j then [.leak] else []
  | _ => []

def view (prior : Slot) : EnvironmentDisposal.State → Slot
  | .owed | .registered => prior
  | .running => .destroying
  | .rejected | .lost => .leaked
  | .terminal o => if (observe (.terminal o)).isNone then .done else .leaked

def replay (s : Slot) (es : List Event) := es.foldlM (ManagedEnvironment.step .drained) s

variable {s t : Batch.Registry n} {prior : Slot} {c : Batch.Command n}
  {cs : List (Batch.Command n)}

private theorem sim_step (old : prior = .retired ∨ prior = .dirty)
    (h : Batch.next s c = some t) (i : Fin n) :
    replay (view prior (s.slots i)) (events i c) = some (view prior (t.slots i)) := by
  have run : Batch.execute s [c] = some t := by simp [Batch.execute, h]
  rw [Batch.projection run i]
  have enabled : Batch.enabled s c := by simpa [Batch.next] using congrArg Option.isSome h
  cases c <;> simp [Batch.enabled] at enabled <;>
    simp [events, Batch.project, EnvironmentDisposal.run, replay]
  all_goals try split <;> subst_vars
  all_goals simp_all [view, EnvironmentDisposal.step, ManagedEnvironment.step, clean_iff]
  case submit => cases s.slots i <;> rfl
  case finish.isTrue _ outcome =>
    by_cases good : outcome = ⟨.exit 0, true⟩ <;> simp [good]
  all_goals rcases old with rfl | rfl <;> rfl

private theorem simulate (old : prior = .retired ∨ prior = .dirty)
    (h : Batch.execute s cs = some t) (i : Fin n) :
    replay (view prior (s.slots i)) (cs.flatMap (events i)) = some (view prior (t.slots i)) := by
  induction cs generalizing s with
  | nil =>
    simp [Batch.execute] at h
    subst t
    rfl
  | cons c cs ih =>
    obtain ⟨u, first, rest⟩ := Option.bind_eq_some_iff.mp h
    have one := sim_step old first i
    unfold replay at one ⊢
    rw [List.flatMap_cons, List.foldlM_append, one]
    exact ih rest

-- Every accepted batch prefix refines an execution of the drained
-- worker, including prefixes ending in a retry or a live child.
theorem refinement {final : Batch.Registry (ids n p).length}
    {commands : List (Batch.Command (ids n p).length)}
    (h : Batch.execute (start _) commands = some final) (i : Fin (ids n p).length) :
    replay (p.slots ((ids n p).get i)) (commands.flatMap (events i)) =
      some (view (p.slots ((ids n p).get i)) (final.slots i)) :=
  simulate (eligible i).2 h i

private theorem trace_of_replay {es : List Event} {last : Slot}
    (h : replay prior es = some last) : Trace prior es last := by
  induction es generalizing prior with
  | nil =>
    simp [replay] at h
    subst last
    exact .nil _
  | cons e es ih =>
    obtain ⟨u, first, rest⟩ := Option.bind_eq_some_iff.mp h
    exact .cons first (ih rest)

-- Conditional completeness. Owed commands, registrations and live
-- children all prevent settlement, even if their owner has gone away.
def Settled (registry : Batch.Registry n) : Prop :=
  Batch.pending registry = false ∧ Batch.busy registry = false

theorem settlement (old : prior = .retired ∨ prior = .dirty)
    (h : Batch.execute (start n) cs = some t) (done : Settled t) (i : Fin n) :
    (cs.flatMap (events i)).count .destroy = 1 ∧
    Batch.registrations i (start n) cs = cs.count (.cutoff i) + 1 ∧
    (view prior (t.slots i) = .done ↔ Batch.snapshot t i = none) ∧
    (view prior (t.slots i) = .leaked ↔ (Batch.snapshot t i).isSome) := by
  have count := (accounting (trace_of_replay (simulate old h i))).2
  have balance := Batch.registration_balance h i
  obtain ⟨pending, idle⟩ := done
  simp [Batch.busy, Batch.pending, List.mem_finRange] at pending idle
  have fixed := And.intro (pending i) (idle i)
  have initial : destroyed prior = 0 := by rcases old with rfl | rfl <;> rfl
  change destroyed prior + _ = _ at count
  rw [initial, Nat.zero_add] at count
  cases result : t.slots i <;> simp [result, start, view, destroyed, Batch.held,
    Batch.snapshot, observe] at fixed count balance ⊢ <;> grind

end HoiminOracle.EnvironmentHandoff
