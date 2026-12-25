import HoiminOracle.ManagedEnvironmentOrder

namespace HoiminOracle.ManagedEnvironment.Contention

-- Look just before the unfinished reservation, if there is one.
def prior : Slot → Slot
  | .creating => .unused
  | .resetting => .dirty
  | s => s

def outstanding : Slot → List Event
  | .creating => [.create]
  | .resetting => [.reset]
  | _ => []

-- A publication supplies the outcome of an owned request with an open
-- registry at reservation time. All remaining inputs are arbitrary.
structure Evidence where
  waiting : Bool
  hook : Admission.Sample
  test : Admission.Sample
  deadline : Nat
  receipt : Option EnvironmentDisposal.Outcome
  result : Completion.Result

def Evidence.request (e : Evidence) : Reuse.Request :=
  ⟨.owned e.waiting .queued, false, e.hook, e.test, e.deadline, e.receipt, e.result⟩

def Evidence.reusable (e : Evidence) : Bool :=
  Reuse.decideRequest .unused e.request == .attempted && Completion.reusable e.result

-- There is evidence for either label, independently of the prior slot.
-- A nonzero hook suffices to force retirement even with a passing test.
def witness (ok : Bool) : Evidence :=
  let live : Admission.Sample := ⟨⟨0, 0⟩, fun _ => 0⟩
  ⟨true, live, live, 1, some ⟨.exit (if ok then 0 else 75), true⟩, .returned (.exit 0)⟩

theorem realizes (ok : Bool) : (witness ok).reusable = ok := by cases ok <;> rfl

variable {k : Nat} {a : Fin k → Nat} {p q : State k} {w : Nat} {i : Fin k}
  {c : Command k} {cs : List (Command k)} {s : Slot} {rs : List Evidence}

theorem result (r : Reserved s) (e : Evidence) :
    Reuse.finish (prior s) e.request = if e.reusable then .dirty else .retired := by
  have h := Admission.reusable_iff (prior := prior s) (sealed := false) (waiting := e.waiting)
    (hook := e.hook) (test := e.test) (deadline := e.deadline)
    (confirmed := EnvironmentDisposal.admitted e.receipt)
    (by rcases r with rfl | rfl <;> rfl) (Completion.reusable e.result)
  have eq : Reuse.decideRequest (prior s) e.request = Reuse.decideRequest .unused e.request := by
    rcases r with rfl | rfl <;> rfl
  change Reuse.finish (prior s) e.request = .dirty ↔
    Reuse.decideRequest (prior s) e.request = .attempted ∧ Completion.reusable e.result at h
  rw [eq] at h
  simp only [Evidence.reusable, Bool.and_eq_true, beq_iff_eq, ← h]
  rcases r with rfl | rfl <;>
    simp [Reuse.finish, Reuse.decideRequest, Evidence.request, prior, Admission.decideRun,
      Admission.reserve, step] <;> split <;> simp [Admission.after] <;> grind [Admission.after]

private theorem no_publication (h : next a p c = some q) (no : publication a w c = none) :
    prior (q.slots w) = prior (p.slots w) := by
  cases c with
  | close =>
    simp [next] at h
    obtain ⟨_, rfl⟩ := h
    rfl
  | act i op =>
    obtain ⟨⟨y, t⟩, ok, rfl⟩ := Option.map_eq_some_iff.mp h
    by_cases same : a i = w
    · subst w
      simp only [replace, if_true]
      cases op with
      | claim =>
        simp [move] at ok
        obtain ⟨_, eq⟩ := ok
        split at eq
        · rename_i _ res
          obtain ⟨rfl, rfl⟩ := Option.some.inj eq
          obtain ⟨openGate, old⟩ := Admission.reservation_iff.mp
            (Option.isSome_iff_exists.mpr ⟨t, res⟩)
          rcases old with h | h <;> simp [Admission.reserve, step, openGate, h] at res <;>
            simp [h, ← res, prior]
        · obtain ⟨rfl, rfl⟩ := Option.some.inj eq
          rfl
      | publish => simp [publication] at no
      | _ => simp [move] at ok; grind
    · simp [replace, Ne.symm same]

private theorem posted {e : Evidence} (v : Valid a p) (h : next a p c = some q)
    (yes : publication a w c = some (i, e.reusable)) :
    prior (q.slots w) = Reuse.finish (prior (p.slots w)) e.request := by
  unfold publication at yes
  split at yes <;> try contradiction
  rename_i _ j _
  simp at yes
  obtain ⟨rfl, eq, rfl⟩ := yes
  subst j
  obtain ⟨⟨_, _⟩, ok, rfl⟩ := Option.map_eq_some_iff.mp h
  simp [move] at ok
  obtain ⟨owner, rfl, rfl⟩ := ok
  rcases v (a i) with quiet | busy
  · exact False.elim (quiet.2 i ⟨rfl, owner⟩)
  rw [result busy.1]
  cases e.reusable <;> simp [prior, replace]

-- Only a published result advances the completed history. A refusal,
-- detached waiter or guard release cannot add a completed request.
theorem serialized (v : Valid a p) (path : run a p cs = some q)
    (labels : (cs.filterMap (publication a w)).map Prod.snd = rs.map Evidence.reusable) :
    (rs.map Evidence.request).foldl Reuse.finish (prior (p.slots w)) = prior (q.slots w) := by
  induction cs generalizing p rs with
  | nil =>
    obtain rfl := Option.some.inj path
    simp at labels
    simp [labels]
  | cons c cs ih =>
    obtain ⟨t, h, rest⟩ := Option.bind_eq_some_iff.mp path
    cases reply : publication a w c with
    | none =>
      simp [reply] at labels
      rw [← no_publication h reply]
      exact ih (preserves v h) rest labels
    | some pair =>
      obtain ⟨i, ok⟩ := pair
      cases rs with
      | nil => simp [reply] at labels
      | cons e es =>
        simp [reply] at labels
        obtain ⟨rfl, tail⟩ := labels
        simp only [List.map_cons, List.foldl_cons, ← posted v h reply]
        exact ih (preserves v h) rest tail

private theorem pending_trace (v : Valid a p) (w : Nat) :
    Trace (prior (p.slots w)) (outstanding (p.slots w)) (p.slots w) ∧ destroyed (p.slots w) = 0 := by
  rcases v w with quiet | busy
  · rcases quiet.1 with h | h | h <;> rw [h] <;> exact ⟨.nil _, rfl⟩
  · rcases busy.1 with h | h <;> rw [h] <;> exact ⟨.cons (g := .accepting) rfl (.nil _), rfl⟩

theorem replay (path : run a {} cs = some p)
    (labels : (cs.filterMap (publication a w)).map Prod.snd = rs.map Evidence.reusable) :
    let es := Reuse.history .unused (rs.map Evidence.request) ++ outstanding (p.slots w)
    Trace .unused es (p.slots w) ∧ es.filterMap Reuse.mark =
      Reuse.pairs (es.count .reset) ++ Reuse.pending (p.slots w) := by
  have h := serialized (by simp [Valid, Stable, Owns]) path labels
  have done := Reuse.replay .unused (rs.map Evidence.request)
  change (rs.map Evidence.request).foldl Reuse.finish .unused = _ at h
  rw [h] at done
  obtain ⟨tail, intact⟩ := pending_trace (reachable path) w
  have full := Reuse.append done tail
  obtain ⟨_, order, eq⟩ := Reuse.alternating full
  rw [eq intact] at order
  exact ⟨full, order⟩

end HoiminOracle.ManagedEnvironment.Contention
