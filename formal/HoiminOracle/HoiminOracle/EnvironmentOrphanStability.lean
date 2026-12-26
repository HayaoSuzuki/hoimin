import HoiminOracle.EnvironmentOrphanSettlement
import HoiminOracle.EnvironmentLiveness

namespace HoiminOracle.EnvironmentDisposal.Orphan

open Batch Batch.Bounds

variable {n : Nat} {s t : Model n} {es : List (Event n)} {e : Event n}

-- The registry may still contain deferred commands (lost supervisor
-- evidence), or awaiting receipts (lost tasks). Neither need be actionable.
def Inert (s : Model n) : Prop :=
  busy s.retry.pool = false ∧ (Retry.intact s.retry = false ∨ pending s.retry.pool = false)

private theorem idle_event (stop : Inert s) (h : advance s e = some t) :
    ∃ c, e = .normal (.batch c) ∧ overhead c := by
  obtain ⟨idle, block⟩ := stop
  have free (i : Fin n) : s.retry.pool.slots i ≠ .registered ∧
      s.retry.pool.slots i ≠ .running := by
    simp [busy, List.mem_finRange] at idle
    exact idle i
  obtain ⟨q, moved, _⟩ := Option.map_eq_some_iff.mp h
  cases e with
  | disappear i b =>
    cases b <;> simp [encode, Retry.advance, next, enabled, (free i).1, (free i).2] at moved
  | normal ev =>
    cases ev with
    | loseReap | loseOutput => simp [encode, Retry.advance, idle] at moved
    | batch c =>
      refine ⟨c, rfl, ?_⟩
      cases c with
      | submit funded =>
        have grant := (Retry.submit_iff (s := s.retry) funded).mp (by
          change Retry.advance s.retry (.batch (.submit funded)) = some q at moved
          simp [moved])
        grind
      | cutoff i | reject i | launch i | finish i _ | loseReceipt i =>
        simp [encode, Retry.advance, next, enabled, (free i).1, (free i).2] at moved
      | _ => rfl

theorem fixed (stop : Inert s) (h : play s es = some t) :
    t.retry.pool.slots = s.retry.pool.slots ∧ t.gone = s.gone ∧
    t.retry.lostReap = s.retry.lostReap ∧ t.retry.lostOutput = s.retry.lostOutput ∧
    ∀ c ∈ log es, overhead c := by
  induction es generalizing s with
  | nil =>
    obtain rfl := Option.some.inj h
    simp [log, Retry.commands]
  | cons e es ih =>
    obtain ⟨u, head, tail⟩ := Option.bind_eq_some_iff.mp h
    obtain ⟨c, rfl, overhead⟩ := idle_event stop head
    obtain ⟨q, moved, rfl⟩ := Option.map_eq_some_iff.mp head
    have same : q.pool.slots = s.retry.pool.slots := by
      apply Classical.byContradiction
      intro different
      have changed := (Retry.Liveness.changes_iff moved).mpr different
      simp [encode, Retry.Liveness.changes, overhead] at changed
    simp [encode, Retry.advance] at moved
    obtain ⟨_, p, _, rfl⟩ := moved
    have stay : Inert { s with retry := { s.retry with pool := p } } := by
      change p.slots = _ at same
      simpa [Inert, Retry.intact, busy, pending, same] using stop
    obtain ⟨slots, gone, reap, output, events⟩ := ih stay tail
    refine ⟨slots.trans same, gone, reap, output, ?_⟩
    simp only [log, List.map_cons, Retry.commands, encode, List.filterMap_cons,
      List.mem_cons]
    rintro x (rfl | mem)
    · exact overhead
    · exact events x mem

theorem frozen (stop : Inert s) (h : play s es = some t) (name : Fin n → String) :
    Command.submit true ∉ log es ∧ (∀ i, Command.launch i ∉ log es) ∧
    (∀ i, issue t i = issue s i) ∧ Report.collect name (raw t) = Report.collect name (raw s) := by
  obtain ⟨slots, gone, _, _, events⟩ := fixed stop h
  refine ⟨fun grant => Bool.false_ne_true (events _ grant),
    fun i start => Bool.false_ne_true (events _ start), ?_, ?_⟩
  · simp [issue, raw, snapshot, slots, gone]
  · simp [Report.collect, Report.rows, raw, snapshot, slots, gone]

-- A remaining live task can publish, even after evidence was lost.
-- A deferred command alone needs both a fresh owner and intact evidence.
theorem inert_iff (valid : Sound s) (proof : quiet s.retry.pool) :
    Inert s ↔ ∀ es t, play s es = some t → ∀ i, issue t i = issue s i := by
  constructor
  · exact fun stop _ _ path => (frozen stop path (fun _ => "")).2.2.1
  intro stable
  constructor
  · rw [← Bool.not_eq_true]
    intro busy
    obtain ⟨i, was, here⟩ := (live valid).mp busy
    obtain ⟨c, enabled, other, altered⟩ : ∃ c, Batch.enabled s.retry.pool c ∧
        c ≠ .submit true ∧ observe (step (s.retry.pool.slots i) (Batch.project i c)) ≠
          some .awaitingReceipt := by
      rcases ((waiting s i).mp was).resolve_left (by simp [here]) with slot | slot
      · exact ⟨.reject i, by simp [enabled, slot], by simp,
          by simp [Batch.project, slot, step, observe]⟩
      · exact ⟨.loseReceipt i, by simp [enabled, slot], by simp,
          by simp [Batch.project, slot, step, observe]⟩
    let ev : Event n := .normal (.batch c)
    obtain ⟨t, moved⟩ : ∃ t, advance s ev = some t := by
      simp [ev, advance, encode, Retry.advance, next, enabled, other]
    have path : play s [ev] = some t := by simp [play, moved]
    have gone := history path i
    simp [ev, here] at gone
    apply altered
    have eq := (stable _ _ path i).trans was
    simpa [visible, gone, snapshot, projection (projects path), ev, log, Retry.commands,
      encode, run] using eq
  · cases ok : Retry.intact s.retry
    · exact .inl rfl
    right
    rw [← Bool.not_eq_true, pending_iff valid]
    rintro ⟨i, deferred⟩
    obtain ⟨es, t, path, _, _, _, endReport⟩ := best_case proof (.inl ok)
    have fresh : s.gone i = false := by
      cases lost : s.gone i
      · rfl
      · simp [visible, lost] at deferred
    have eq := (endReport i).symm.trans ((stable es t path i).trans deferred)
    simp [retained, fresh, deferred, Retry.retained] at eq

end HoiminOracle.EnvironmentDisposal.Orphan
