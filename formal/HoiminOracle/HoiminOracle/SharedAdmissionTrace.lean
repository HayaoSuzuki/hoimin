import HoiminOracle.SharedAdmissionGraph

namespace HoiminOracle.SharedAdmission.Graph

def walk (f : Frame) : List Op → Option Frame
  | [] => some f
  | op :: rest => (move f op).bind fun next => walk next rest

-- Restrict the unbounded model to the two workers in the graph.
-- After their last check only pending publications are observable.
def allowed (s : State) : Action → Prop
  | .advance _ | .request _ => (active (s.task 0) || active (s.task 1)) = true
  | .read i _ => i = 0 ∨ i = 1
  | .publish _ => True

instance (s : State) (a : Action) : Decidable (allowed s a) := by
  cases a <;> unfold allowed <;> infer_instance

def concrete (d : Nat) (s : State) : List Action → Option State
  | [] => some s
  | a :: rest =>
    if allowed s a then
      (step d s a).bind fun next => concrete d next rest
    else none

variable {d : Nat} {s t : State} {a : Action} {actions : List Action} {op : Op}

theorem original (ok : concrete d s actions = some t) : run d s actions = some t := by
  induction actions generalizing s with
  | nil => exact ok
  | cons a rest ih =>
    simp only [concrete] at ok
    split at ok
    · obtain ⟨u, h, tail⟩ := Option.bind_eq_some_iff.mp ok
      simp [run, h, ih tail]
    contradiction

theorem forward_step (scope : allowed s a) (ok : step d s a = some t) :
    frame d t = frame d s ∨ ∃ op, move (frame d s) op = some (frame d t) := by
  cases a with
  | advance n =>
    simp [step] at ok
    subst t
    exact (advance d s n scope).imp_right (fun h => ⟨.expire, h⟩)
  | read i p =>
    have ready : s.task i = .next p := by
      by_cases h : s.task i = .next p
      · exact h
      simp [step, read, h] at ok
    right
    rcases (show i = 0 ∨ i = 1 from scope) with rfl | rfl
    · refine ⟨.first, ?_⟩
      rw [equivalent d s _ (by decide)]
      simp [event, frame, poll, ready, ok]
    · refine ⟨.second, ?_⟩
      rw [equivalent d s _ (by decide)]
      simp [event, frame, poll, ready, ok]
  | request c =>
    right
    change (active (s.task 0) || active (s.task 1)) = true at scope
    cases c
    · refine ⟨.askExternal, ?_⟩
      rw [equivalent d s _ (by decide)]
      simp [event, frame, scope, ok]
    · refine ⟨.askToken, ?_⟩
      rw [equivalent d s _ (by decide)]
      simp [event, frame, scope, ok]
  | publish c =>
    right
    cases c
    · refine ⟨.publishExternal, ?_⟩
      rw [equivalent d s _ (by decide)]
      simp [event, ok]
    · refine ⟨.publishToken, ?_⟩
      rw [equivalent d s _ (by decide)]
      simp [event, ok]

theorem forward (ok : concrete d s actions = some t) :
    ∃ route, walk (frame d s) route = some (frame d t) := by
  induction actions generalizing s with
  | nil => obtain rfl := Option.some.inj ok; exact ⟨[], rfl⟩
  | cons a rest ih =>
    simp only [concrete] at ok
    split at ok
    · rename_i scope
      obtain ⟨u, h, tail⟩ := Option.bind_eq_some_iff.mp ok
      obtain ⟨route, found⟩ := ih tail
      rcases forward_step scope h with same | ⟨op, progressed⟩
      · exact ⟨route, same ▸ found⟩
      · exact ⟨op :: route, by simp [walk, progressed, found]⟩
    contradiction

theorem in_scope (h : event (frame d s) op = some a) : allowed s a := by
  cases op with
  | first => cases c : s.task 0 <;> simp [event, frame, poll, c] at h
             subst a; exact Or.inl rfl
  | second => cases c : s.task 1 <;> simp [event, frame, poll, c] at h
              subst a; exact Or.inr rfl
  | _ =>
    simp [event, frame] at h
    first
      | subst a; trivial
      | obtain ⟨busy, rfl⟩ := h; simp [allowed]; grind

-- For a unit cutoff, the original state and its representative have
-- exactly the same successor frame even on the expiration step.
theorem backward_step {g : Frame} (h : move (frame 1 s) op = some g) :
    ∃ a t, allowed s a ∧ step 1 s a = some t ∧ frame 1 t = g := by
  by_cases change : op = .expire
  · subst op
    by_cases expired : 1 ≤ s.now
    · simp [move, event, frame, expired] at h
    have zero : s.now = 0 := by omega
    have busy : (active (s.task 0) || active (s.task 1)) = true := by
      cases b : active (s.task 0) || active (s.task 1)
      · simp [move, event, frame, b] at h
      rfl
    refine ⟨.advance 1, { s with now := s.now + 1 }, busy, rfl, ?_⟩
    simpa [move, event, frame, Frame.restore, busy, zero, step] using h
  rw [equivalent 1 s op change] at h
  obtain ⟨a, ev, result⟩ := Option.bind_eq_some_iff.mp h
  cases next : step 1 s a with
  | none => simp [next] at result
  | some u => exact ⟨a, u, in_scope ev, next, by simpa [next] using result⟩

theorem backward {route : List Op} {g : Frame}
    (ok : walk (frame 1 s) route = some g) :
    ∃ actions t, concrete 1 s actions = some t ∧ frame 1 t = g := by
  induction route generalizing s with
  | nil => exact ⟨[], s, rfl, Option.some.inj ok⟩
  | cons op rest ih =>
    obtain ⟨_, h, tail⟩ := Option.bind_eq_some_iff.mp ok
    obtain ⟨a, u, scope, first, eq⟩ := backward_step h
    rw [← eq] at tail
    obtain ⟨actions, t, concreteRun, result⟩ := ih tail
    exact ⟨a :: actions, t, by simp [concrete, scope, first, concreteRun], result⟩

theorem exact_frames (g : Frame) :
    (∃ d actions t, concrete d {} actions = some t ∧ frame d t = g) ↔
    ∃ route, walk (frame 1 {}) route = some g := by
  constructor
  · rintro ⟨d, actions, t, ok, rfl⟩
    obtain ⟨route, path⟩ := forward ok
    cases d with
    | zero => exact ⟨.expire :: route, path⟩
    | succ n =>
      have start : frame (n + 1) {} = frame 1 {} := by simp [frame]
      exact ⟨route, start ▸ path⟩
  · rintro ⟨route, path⟩
    exact ⟨1, backward path⟩

end HoiminOracle.SharedAdmission.Graph
