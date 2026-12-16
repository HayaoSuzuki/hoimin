import HoiminOracle.TimedAdmission

namespace HoiminOracle.TimedAdmission

-- Projection applies to runs whose process token stays live and where
-- the clock stays strictly below the cutoff. Setup is invisible to the pool.
def Phase.view : Phase → CancellationGate.Stage
  | .idle => .idle
  | .queued | .setup => .queued
  | .attempted => .attempted
  | .entryCancelled | .entryExpired | .expired | .cancelled => .cancelled

def State.view (s : State) : CancellationPool.State :=
  { first := s.published, published := s.published.isSome, task := Phase.view ∘ s.task }

def project (now : Nat) : Action → List CancellationPool.Action
  | .publish => [.record 0 now, .publish 0]
  | .admit i => [.spawn i]
  | _ => []

def history (now : Nat) : List Action → List CancellationPool.Action
  | [] => []
  | .advance n :: rest => history (now + n) rest
  | a :: rest => project now a ++ history now rest

variable {s t : State} {deadline : Nat} {a : Action} {actions : List Action}

theorem project_step (ok : step deadline s a = some t)
    (live : t.stopped = false) (time : t.now < deadline) :
    s.stopped = false ∧ s.now < deadline ∧
    CancellationPool.run s.view (project s.now a) = some t.view := by
  cases a with
  | advance n =>
    simp [step] at ok
    subst t
    exact ⟨live, Nat.lt_of_le_of_lt (Nat.le_add_right ..) time, rfl⟩
  | stop =>
    simp [step] at ok
    obtain ⟨_, rfl⟩ := ok
    contradiction
  | publish =>
    simp [step] at ok
    obtain ⟨none, rfl⟩ := ok
    refine ⟨live, time, ?_⟩
    simp [State.view, project, CancellationPool.run, CancellationPool.step, none]
  | enter i =>
    simp [step] at ok
    obtain ⟨queued, rfl⟩ := ok
    refine ⟨live, time, ?_⟩
    have ready : entry s deadline = .setup := setup_iff.mpr ⟨live, time⟩
    simp [project, CancellationPool.run, State.view, State.set, ready]
    funext j
    by_cases same : j = i <;> simp [same, queued, Phase.view]
  | admit i =>
    simp [step] at ok
    obtain ⟨setup, rfl⟩ := ok
    refine ⟨live, time, ?_⟩
    change s.stopped = false at live
    change s.now < deadline at time
    simp [State.view, project, CancellationPool.run, CancellationPool.step, setup,
      Phase.view, State.set]
    funext j
    by_cases same : j = i
    · cases pub : s.published <;>
        simp [CancellationPool.update, same, admission, live, Nat.not_le.mpr time, pub, Phase.view]
    · simp [CancellationPool.update, same]

theorem project_run (ok : run deadline s actions = some t)
    (live : t.stopped = false) (time : t.now < deadline) :
    s.stopped = false ∧ s.now < deadline ∧
    CancellationPool.run s.view (history s.now actions) = some t.view := by
  induction actions generalizing s with
  | nil =>
    obtain rfl := Option.some.inj ok
    exact ⟨live, time, rfl⟩
  | cons a rest ih =>
    obtain ⟨u, h, tail⟩ := Option.bind_eq_some_iff.mp ok
    obtain ⟨live', time', projected⟩ := ih tail
    obtain ⟨start, early, first⟩ := project_step h live' time'
    refine ⟨start, early, ?_⟩
    have eq : history s.now (a :: rest) = project s.now a ++ history u.now rest := by
      cases a <;> simp [step] at h
      · subst u
        rfl
      all_goals obtain ⟨_, rfl⟩ := h; rfl
    rw [eq, CancellationPool.run_append, first]
    exact projected

-- The placeholder projection for an entry refusal or expiry is never
-- used on these histories, even for an ID that has not yet been polled.
def Phase.visible : Phase → Prop
  | .entryCancelled | .entryExpired | .expired => False
  | _ => True

theorem visible_run (ok : run deadline s actions = some t)
    (live : t.stopped = false) (time : t.now < deadline) (i : Nat)
    (before : (s.task i).visible) : (t.task i).visible := by
  induction actions generalizing s with
  | nil => obtain rfl := Option.some.inj ok; exact before
  | cons a rest ih =>
    obtain ⟨u, h, tail⟩ := Option.bind_eq_some_iff.mp ok
    apply ih tail
    obtain ⟨on, early, _⟩ := project_run ok live time
    have ready := setup_iff.mpr ⟨on, early⟩
    have result : (admission s deadline).visible := by
      simp [admission, on, Nat.not_le.mpr early]
      split <;> exact True.intro
    cases a <;> simp [step] at h
    · subst u
      exact before
    all_goals obtain ⟨_, rfl⟩ := h; simp only [State.set, ready]
    all_goals first | exact before | split <;> first | exact before | exact result | exact True.intro

theorem pair_queued :
    CancellationPool.run {} [.dispatch 0, .insert 0, .dispatch 1, .insert 1] =
      some (initial 2).view := by
  simp [CancellationPool.run, CancellationPool.step, CancellationPool.update, initial, State.view]
  funext i
  simp [Phase.view, CancellationPool.update]
  grind

end HoiminOracle.TimedAdmission
