import HoiminOracle.EnvironmentHandoff
import HoiminOracle.EnvironmentRetry

namespace HoiminOracle.EnvironmentHandoff.Global

open ManagedEnvironment EnvironmentDisposal

variable {n : Nat} {p q : Pool.State} {workers : List Nat}

-- Keep the original batch order and translate each dense index exactly
-- once. A rejection emits two adjacent events for the same worker.
def emit (ws : List Nat) (c : Batch.Command ws.length) : List Pool.Command :=
  match c with
  | .reject i | .launch i | .finish i _ | .loseReceipt i =>
    (events i c).map (Pool.Command.worker (ws.get i))
  | _ => []

def translate (ws : List Nat) (cs : List (Batch.Command ws.length)) :=
  cs.flatMap (emit ws)

private theorem projected {cs : List (Batch.Command (ids n p).length)}
    (i : Fin (ids n p).length) :
    Pool.project ((ids n p).get i) (translate (ids n p) cs) = cs.flatMap (events i) := by
  have same (j : Fin (ids n p).length) :
      (ids n p).get i = (ids n p).get j ↔ i = j :=
    ⟨unique i j, fun h => h ▸ rfl⟩
  unfold translate
  induction cs with
  | nil => rfl
  | cons c cs ih =>
    cases c <;> simp [-List.get_eq_getElem, emit, events, Pool.project, same, ih] <;>
      split <;> simp_all

private theorem outside (w : Nat) (absent : w ∉ workers) (cs : List (Batch.Command workers.length)) :
    Pool.project w (translate workers cs) = [] := by
  have diff (i : Fin workers.length) : w ≠ workers.get i :=
    fun eq => absent (eq ▸ workers.get_mem i)
  unfold translate
  induction cs with
  | nil => rfl
  | cons c cs ih =>
    cases c <;> simp [-List.get_eq_getElem, emit, events, Pool.project, diff, ih]

theorem support (cs : List (Batch.Command workers.length)) (cmd : Pool.Command)
    (mem : cmd ∈ translate workers cs) :
    ∃ w ∈ workers, ∃ e, cmd = .worker w e := by
  obtain ⟨c, _, emitted⟩ := List.mem_flatMap.mp mem
  cases c <;> simp only [emit, List.mem_map, List.not_mem_nil] at emitted
  all_goals
    obtain ⟨e, _, rfl⟩ := emitted
    exact ⟨_, workers.get_mem _, e, rfl⟩

-- In a drained pool, gate and reservation count cannot couple the
-- individual cleanup steps. Reassemble all projections in input order.
private theorem assemble (drained : p.gate = .drained) {cs : List Pool.Command}
    (bounded : ∀ c ∈ cs, ∃ w, w < n ∧ ∃ e, c = .worker w e)
    (can : ∀ w, ∃ result, replay (p.slots w) (Pool.project w cs) = some result) :
    ∃ q, Pool.run n p cs = some q ∧ q.gate = .drained ∧
      ∀ w, replay (p.slots w) (Pool.project w cs) = some (q.slots w) := by
  induction cs generalizing p with
  | nil => exact ⟨p, rfl, drained, fun _ => rfl⟩
  | cons c cs ih =>
    obtain ⟨i, hi, e, rfl⟩ := bounded c List.mem_cons_self
    obtain ⟨result, one⟩ := can i
    simp only [Pool.project, ite_true, replay, List.foldlM_cons] at one
    obtain ⟨slot, first, rest⟩ := Option.bind_eq_some_iff.mp one
    let u := Pool.update p i e slot
    have next : Pool.next n p (.worker i e) = some u := by
      simp [Pool.next, hi, drained, first, u]
    have closed : u.gate = .drained := by simp [u, Pool.update, drained, closeGate]
    have agree (w : Nat) :
        replay (p.slots w) (Pool.project w (.worker i e :: cs)) =
        replay (u.slots w) (Pool.project w cs) := by
      by_cases atId : w = i
      · subst w
        simp [Pool.project, replay, u, Pool.update, first]
      · simp [Pool.project, u, Pool.update, atId]
    obtain ⟨q, tail, gate, done⟩ := ih closed (fun c mem => bounded c (List.mem_cons_of_mem _ mem))
      (fun w => by rw [← agree]; exact can w)
    exact ⟨q, by simp [Pool.run, next, tail], gate, fun w => (agree w).trans (done w)⟩

structure Aligned (n : Nat) (p : Pool.State) (s : Batch.Registry (ids n p).length)
    (q : Pool.State) : Prop where
  drained : q.gate = .drained
  selected : ∀ i, q.slots ((ids n p).get i) = view (p.slots ((ids n p).get i)) (s.slots i)
  other : ∀ w, w ∉ ids n p → q.slots w = p.slots w

theorem refinement_all (drained : p.gate = .drained)
    {cs : List (Batch.Command (ids n p).length)} {t}
    (h : Batch.execute (start _) cs = some t) :
    ∃ q, Pool.run n p (translate (ids n p) cs) = some q ∧ Aligned n p t q := by
  have localRun (w : Nat) :
      ∃ result, replay (p.slots w) (Pool.project w (translate (ids n p) cs)) = some result := by
    by_cases member : w ∈ ids n p
    · obtain ⟨i, rfl⟩ := List.mem_iff_get.mp member
      rw [projected i]
      exact ⟨_, refinement h i⟩
    · rw [outside w member]
      exact ⟨_, rfl⟩
  have range (c) (mem : c ∈ translate (ids n p) cs) :
      ∃ w, w < n ∧ ∃ e, c = Pool.Command.worker w e := by
    obtain ⟨w, hw, rest⟩ := support cs c mem
    exact ⟨w, List.mem_range.mp (List.mem_filter.mp hw).1, rest⟩
  obtain ⟨q, accepted, gate, done⟩ := assemble drained range localRun
  refine ⟨q, accepted, gate, fun i => ?_, fun w missing => ?_⟩
  · have one := done ((ids n p).get i)
    rw [projected i, refinement h i] at one
    exact (Option.some.inj one).symm
  · have one := done w
    rw [outside w missing] at one
    exact (Option.some.inj one).symm

end HoiminOracle.EnvironmentHandoff.Global
