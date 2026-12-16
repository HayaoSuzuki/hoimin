import HoiminOracle.EffectRouting

namespace HoiminOracle.EffectRouting

open ShellDrain (State Path Step)
open DispatchRegistration (dispatches inserts Trace)
open CancellationPool (Action)

variable {s t u : State} {gs tail : List Action} {o : Offer} {os : List Offer}

def Offer.eligible (o : Offer) : Bool :=
  o.pending && worker o.kind && o.prepared

private theorem project (ok : attempt s o = some (gs, t)) :
    (Step s gs t ∨ (s = t ∧ gs = [])) ∧
    gs.countP dispatches ≤ (if o.eligible then 1 else 0) := by
  unfold attempt at ok
  split at ok
  · contradiction
  rename_i h
  have pc : s.pc = .scheduling := by simpa using h
  split at ok
  · obtain ⟨rfl, rfl⟩ := Prod.mk.inj (Option.some.inj ok)
    exact ⟨.inr ⟨rfl, rfl⟩, Nat.zero_le _⟩
  rename_i enabled
  split at ok
  · rename_i refusal
    obtain ⟨rfl, rfl⟩ := Prod.mk.inj (Option.some.inj ok)
    exact ⟨.inl (.refused pc refusal), Nat.zero_le _⟩
  rename_i d admit
  split at ok
  · rename_i ready
    obtain ⟨g, grant, eq⟩ := Option.map_eq_some_iff.mp ok
    obtain ⟨rfl, rfl⟩ := Prod.mk.inj eq
    refine ⟨.inl (.process pc admit grant), ?_⟩
    simp at enabled ready
    simp [Offer.eligible, enabled, ready, dispatches]
  · obtain ⟨rfl, rfl⟩ := Prod.mk.inj (Option.some.inj ok)
    exact ⟨.inl (.charge pc admit), Nat.zero_le _⟩

private theorem count_zero (skip : gs.any dispatches = false) :
    gs.countP dispatches = 0 := by
  simpa using skip

theorem History.projected (h : History s os gs t) :
    Path s gs t ∧ gs.countP dispatches ≤ os.countP Offer.eligible := by
  induction h with
  | nil => exact ⟨.nil _, Nat.le_refl _⟩
  | offer ok _ ih =>
    obtain ⟨step, n⟩ := project ok
    constructor
    · rcases step with step | ⟨rfl, rfl⟩
      · exact .cons step ih.1
      · exact ih.1
    · rw [List.countP_append, List.countP_cons]
      have := ih.2
      omega
  | other step skip _ ih =>
    exact ⟨.cons step ih.1, by simpa [List.countP_append, count_zero skip] using ih.2⟩

def held (s : State) : Nat :=
  match s.pc with
  | .granted _ => 1
  | _ => 0

private theorem reasons (d : DiskGuard.State) (rs : List DiskGuard.StopReason) :
    (DiskGuard.recordReasons d rs).dispatched = d.dispatched := by
  induction rs generalizing d with
  | nil => rfl
  | cons r rs ih =>
    rw [DiskGuard.recordReasons, ih]
    split
    · rfl
    · unfold DiskGuard.addSecondary
      split <;> rfl

private theorem charged {d f : DiskGuard.State} {e : DiskGuard.Event}
    (ok : DiskGuard.transition d e = some f) :
    f.dispatched = d.dispatched + (if e = .dispatch then 1 else 0) := by
  unfold DiskGuard.transition at ok
  split at ok
  · contradiction
  cases e <;> simp only at ok
  repeat' split at ok
  all_goals first | contradiction | obtain rfl := Option.some.inj ok
  all_goals simp [reasons]

-- A held grant reserves one possible insertion. Publication can refuse
-- a dispatch after charging it, and analysis never takes the lock.
private theorem account (step : Step s gs t) :
    gs.countP inserts + held t ≤ held s + gs.countP dispatches ∧
    s.disk.dispatched + gs.countP dispatches ≤ t.disk.dispatched := by
  cases step with
  | worker kind ok =>
    rename_i a g
    cases a <;> simp_all [ShellDrain.independent, held, inserts, dispatches]
  | process pc admit grant =>
    simp [held, pc, inserts, dispatches, charged admit]
    split <;> decide
  | charge pc admit => simp [held, charged admit]
  | refused pc _ | beginInner pc => simp [held, pc]
  | insert pc _ => simp [held, pc, dispatches, inserts]
  | leave pc => rcases pc with h | h <;> simp [held, h]
  | resume pc ok => simp [held, pc, charged ok]
  | disk _ ok => simp [held, charged ok]

theorem accounting (path : Path s gs t) :
    gs.countP inserts + held t ≤ held s + gs.countP dispatches ∧
    s.disk.dispatched + gs.countP dispatches ≤ t.disk.dispatched := by
  induction path with
  | nil => simp
  | cons step _ ih =>
    have := account step
    simp only [List.countP_append]
    omega

theorem registration_bounds {xs es ys} (history : History {} os gs t)
    (trace : Trace xs gs es ys) :
    es.count .register + held t ≤ os.countP Offer.eligible ∧
    es.count .register + held t ≤ t.disk.dispatched := by
  obtain ⟨path, eligible⟩ := history.projected
  obtain ⟨gate, disk⟩ := accounting path
  rw [trace.conservation]
  have h : held {} = 0 := rfl
  omega

-- The aggregate bound alone would allow one worker's admission to be
-- spent on an unrelated ID. Trace the particular grant back to its offer.
private theorem source {i : Nat} (step : Step s gs t)
    (used : Action.insert i ∈ gs ∨ t.pc = .granted i) :
    s.pc = .granted i ∨ Action.dispatch i ∈ gs := by
  cases step with
  | worker kind ok =>
    rename_i a g
    cases a <;> simp_all [ShellDrain.independent]
  | process _ _ _ =>
    simp at used
    split at used <;> simp_all
  | insert pc _ => simp_all
  | _ => simp_all

private theorem offered {i : Nat} (ok : attempt s o = some (gs, t))
    (sent : Action.dispatch i ∈ gs) : o.id = i ∧ o.eligible = true := by
  unfold attempt at ok
  split at ok
  · contradiction
  split at ok
  · simp_all
  rename_i enabled
  split at ok
  · simp_all
  split at ok
  · rename_i ready
    obtain ⟨_, _, eq⟩ := Option.map_eq_some_iff.mp ok
    obtain ⟨rfl, rfl⟩ := Prod.mk.inj eq
    simp at enabled ready sent
    simp [Offer.eligible, enabled, ready, sent]
  · simp_all

private theorem origin {i : Nat} (h : History s os gs t)
    (used : Action.insert i ∈ gs ∨ t.pc = .granted i) :
    s.pc = .granted i ∨ ∃ o ∈ os, o.id = i ∧ o.eligible = true := by
  induction h with
  | nil => simp_all
  | @offer s o gs t os tail u ok _ ih =>
    have first : Action.insert i ∈ gs ∨ t.pc = .granted i ∨
        ∃ a ∈ os, a.id = i ∧ a.eligible = true := by
      rw [List.mem_append] at used
      exact used.elim (fun hit => hit.imp_right (fun z => ih (.inl z))) (fun z => .inr (ih (.inr z)))
    rcases or_assoc.mpr first with early | ⟨a, mem, ok⟩
    · rcases (project ok).1 with step | ⟨rfl, rfl⟩
      · exact (source step early).imp_right fun sent => ⟨o, by simp, offered ok sent⟩
      · simp_all
    · exact .inr ⟨a, List.mem_cons_of_mem _ mem, ok⟩
  | other step skip _ ih =>
    rw [List.mem_append] at used
    have first := used.elim (fun hit => hit.imp_right (fun z => ih (.inl z))) (fun z => .inr (ih (.inr z)))
    rcases or_assoc.mpr first with early | later
    · rcases source step early with start | sent
      · exact .inl start
      · simp at skip
        exact absurd (skip _ sent) (by simp [dispatches])
    · exact .inr later

theorem insertion_origin {i : Nat} (h : History {} os gs t) (used : Action.insert i ∈ gs) :
    ∃ o ∈ os, o.id = i ∧ o.pending = true ∧ o.prepared = true ∧
      (o.kind = .runBaseline ∨ o.kind = .runMutant) := by
  obtain ⟨o, mem, id, eligible⟩ := (origin h (.inl used)).resolve_left (by simp)
  simp [Offer.eligible, worker_iff] at eligible
  exact ⟨o, mem, id, eligible.1.1, eligible.2, eligible.1.2⟩

end HoiminOracle.EffectRouting
