import HoiminOracle.EffectRouting

namespace HoiminOracle.EffectRouting

open ShellDrain (State Path Step)
open DispatchRegistration (dispatches inserts Trace)
open CancellationPool (Action)

variable {s t u : State} {gs tail : List Action} {o : Offer} {os : List Offer}

def Offer.eligible (o : Offer) : Bool :=
  o.pending && worker o.kind && o.prepared

def Offer.target (o : Offer) : Option Nat :=
  if o.eligible then some o.id else none

def requestId : Action → Option Nat
  | .dispatch i => some i
  | _ => none

def insertId : Action → Option Nat
  | .insert i => some i
  | _ => none

def outstanding (s : State) : List Nat := s.pc.owner.toList

private theorem project (ok : attempt s o = some (gs, t)) :
    (Step s gs t ∨ (s = t ∧ gs = [])) ∧
    (gs.filterMap requestId).Sublist o.target.toList := by
  unfold attempt at ok
  split at ok
  · contradiction
  rename_i h
  have pc : s.pc = .scheduling := by simpa using h
  split at ok
  · obtain ⟨rfl, rfl⟩ := Prod.mk.inj (Option.some.inj ok)
    exact ⟨.inr ⟨rfl, rfl⟩, List.nil_sublist _⟩
  rename_i enabled
  split at ok
  · rename_i refusal
    obtain ⟨rfl, rfl⟩ := Prod.mk.inj (Option.some.inj ok)
    exact ⟨.inl (.refused pc refusal), List.nil_sublist _⟩
  rename_i d admit
  split at ok
  · rename_i ready
    obtain ⟨g, grant, eq⟩ := Option.map_eq_some_iff.mp ok
    obtain ⟨rfl, rfl⟩ := Prod.mk.inj eq
    refine ⟨.inl (.process pc admit grant), ?_⟩
    simp at enabled ready
    simp [Offer.target, Offer.eligible, enabled, ready, requestId]
  · obtain ⟨rfl, rfl⟩ := Prod.mk.inj (Option.some.inj ok)
    exact ⟨.inl (.charge pc admit), List.nil_sublist _⟩

theorem History.projected (h : History s os gs t) :
    Path s gs t ∧ (gs.filterMap requestId).Sublist (os.filterMap Offer.target) := by
  induction h with
  | nil => exact ⟨.nil _, .refl _⟩
  | @offer s o gs mid os tail t ok _ ih =>
    obtain ⟨step, ids⟩ := project ok
    constructor
    · rcases step with step | ⟨rfl, rfl⟩
      · exact .cons step ih.1
      · exact ih.1
    · rw [List.filterMap_append]
      have both := ids.append ih.2
      cases h : o.target <;> simpa [List.filterMap_cons, h] using both
  | @other s first mid os rest t step skip _ ih =>
    have empty : first.filterMap requestId = [] := by
      rw [List.filterMap_eq_nil_iff]
      simp at skip
      intro a mem
      specialize skip a mem
      cases a <;> simp_all [dispatches, requestId]
    exact ⟨.cons step ih.1, by simpa [List.filterMap_append, empty] using ih.2⟩

-- The grant can span several background steps. Include it as a final
-- unspent ID so that an insertion must consume exactly its own grant.
attribute [local simp] List.filterMap_cons in
private theorem ordered_step (step : Step s gs t) :
    (gs.filterMap insertId ++ outstanding t).Sublist
      (outstanding s ++ gs.filterMap requestId) := by
  cases step with
  | worker kind ok =>
    rename_i a g
    cases a <;> simp_all [ShellDrain.independent, outstanding, insertId, requestId]
  | process pc _ _ =>
    simp [outstanding, pc, insertId, requestId]
    split <;> simp [ShellDrain.Position.owner]
  | leave pc => rcases pc with h | h <;> simp [outstanding, h, ShellDrain.Position.owner]
  | _ => simp_all [outstanding, insertId, requestId, ShellDrain.Position.owner]

private theorem ordered_path (path : Path s gs t) :
    (gs.filterMap insertId ++ outstanding t).Sublist
      (outstanding s ++ gs.filterMap requestId) := by
  induction path with
  | nil => simp
  | @cons s mid t first rest step _ ih =>
    rw [List.filterMap_append, List.filterMap_append, List.append_assoc]
    apply (ih.append_left (first.filterMap insertId)).trans
    simpa [List.append_assoc] using (ordered_step step).append_right (rest.filterMap requestId)

theorem submission_order_from_free (h : History s os gs t) (free : s.pc = .scheduling) :
    (gs.filterMap insertId ++ outstanding t).Sublist (os.filterMap Offer.target) := by
  obtain ⟨path, requests⟩ := h.projected
  have empty : outstanding s = [] := by simp [outstanding, free, ShellDrain.Position.owner]
  have ids := ordered_path path
  rw [empty, List.nil_append] at ids
  exact ids.trans requests

theorem submission_order (h : History {} os gs t) :
    (gs.filterMap insertId ++ outstanding t).Sublist (os.filterMap Offer.target) :=
  submission_order_from_free h rfl

theorem insertion_origin {i : Nat} (h : History {} os gs t) (used : Action.insert i ∈ gs) :
    ∃ o ∈ os, o.id = i ∧ o.pending = true ∧ o.prepared = true ∧
      (o.kind = .runBaseline ∨ o.kind = .runMutant) := by
  have member : i ∈ gs.filterMap insertId := List.mem_filterMap.mpr ⟨_, used, rfl⟩
  obtain ⟨o, mem, target⟩ := List.mem_filterMap.mp
    ((submission_order h).subset (List.mem_append.mpr (.inl member)))
  simp [Offer.target, Offer.eligible, worker_iff] at target
  exact ⟨o, mem, target.2, target.1.1.1, target.1.2, target.1.1.2⟩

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

-- Analysis and failed preparation can consume disk admissions, and
-- cancellation can reject a prepared request at the lock.
private theorem charge_bound (step : Step s gs t) :
    s.disk.dispatched + gs.countP dispatches ≤ t.disk.dispatched := by
  cases step with
  | worker kind ok =>
    rename_i a g
    cases a <;> simp_all [ShellDrain.independent, dispatches]
  | process _ admit _ | charge _ admit => simp [dispatches, charged admit]
  | resume _ ok | disk _ ok => simp [charged ok]
  | _ => simp [dispatches]

theorem accounting (path : Path s gs t) :
    s.disk.dispatched + gs.countP dispatches ≤ t.disk.dispatched := by
  induction path with
  | nil => simp
  | cons step _ ih =>
    have := charge_bound step
    rw [List.countP_append]
    omega

theorem registration_bounds {xs es ys} (history : History {} os gs t)
    (trace : Trace xs gs es ys) :
    es.count .register + (outstanding t).length ≤ os.countP Offer.eligible ∧
    es.count .register + (outstanding t).length ≤ t.disk.dispatched := by
  obtain ⟨path, eligible⟩ := history.projected
  have disk := accounting path
  have bound := (ordered_path path).length_le
  have offered := eligible.length_le
  have req : (fun a => (requestId a).isSome) = dispatches := by funext a; cases a <;> rfl
  have ins : (fun a => (insertId a).isSome) = inserts := by funext a; cases a <;> rfl
  have target : (fun o => (Offer.target o).isSome) = Offer.eligible := by
    funext o
    cases e : o.eligible <;> simp [Offer.target, e]
  simp only [List.length_append, List.length_filterMap_eq_countP, req, ins, target] at bound offered
  have h : (outstanding {}).length = 0 := rfl
  rw [trace.conservation]
  omega

-- Stale work, failed preparation, an accepted baseline and a worker
-- refused by cancellation. Three charges lead to a single registration.
theorem mixed_history :
    let offers : List Offer := [⟨.runMutant, 2, false, true⟩, ⟨.runMutant, 3, true, false⟩,
      ⟨.runBaseline, 0, true, true⟩, ⟨.runMutant, 1, true, true⟩]
    let actions : List Action := [.dispatch 0, .insert 0, .record 7 42, .publish 7, .dispatch 1]
    ∃ t, History {} offers actions t ∧ t.disk.dispatched = 3 ∧ outstanding t = [] ∧
      Trace [.free, .free] actions [.register] [.submitted, .free] := by
  refine ⟨_, .offer (gs := []) rfl (.offer (gs := []) rfl
    (.offer (gs := [.dispatch 0]) rfl
      (.other (.insert (i := 0) rfl rfl) rfl
        (.other (.worker (a := .record 7 42) rfl rfl) rfl
          (.other (.worker (a := .publish 7) rfl rfl) rfl
            (.offer (gs := [.dispatch 1]) rfl (.nil _))))))), rfl, rfl, ?_⟩
  exact .gate rfl (.worker (left := []) (right := [.free]) (s := .free)
    (t := .submitted) (op := .submit) rfl (.gate rfl (.gate rfl (.gate rfl (.nil _)))))

end HoiminOracle.EffectRouting
