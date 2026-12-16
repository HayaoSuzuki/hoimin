import HoiminOracle.ShellDrain

namespace HoiminOracle.ShellDrain

open DispatchRegistration (dispatches Trace Ticket Gap)
open CancellationPool (Action)

private theorem reasons (s : DiskGuard.State) (rs : List DiskGuard.StopReason) :
    (DiskGuard.recordReasons s rs).processDrain = s.processDrain := by
  induction rs generalizing s with
  | nil => rfl
  | cons r rs ih =>
    rw [DiskGuard.recordReasons, ih]
    split
    · rfl
    · unfold DiskGuard.addSecondary
      split <;> rfl

variable {d f : DiskGuard.State} {event : DiskGuard.Event}

theorem underlying (ok : DiskGuard.step d event = some f) :
    DiskGuard.transition d event = some f := by
  obtain ⟨_, h, accepted⟩ := Option.bind_eq_some_iff.mp ok
  unfold DiskGuard.acceptStep at accepted
  split at accepted
  · obtain rfl := Option.some.inj accepted
    exact h
  · contradiction

-- This property also applies to the raw transition, without relying on
-- the invariant filter or on the corpus of representative disk states.
theorem never_pending (prior : d.processDrain ≠ .pending)
    (ok : DiskGuard.transition d event = some f) : f.processDrain ≠ .pending := by
  unfold DiskGuard.transition at ok
  split at ok
  · contradiction
  cases event <;> simp only at ok
  repeat' split at ok
  all_goals first | contradiction | obtain rfl := Option.some.inj ok
  all_goals first | exact prior | simp [reasons, prior]

theorem observed {r : Bool} (ok : DiskGuard.transition d (result r) = some f) :
    f.processDrain = (if r then .succeeded else .failed) ∧ f.active = 0 := by
  have h := ok
  cases r <;> simp [DiskGuard.transition, result] at h <;>
    obtain ⟨_, _, rfl⟩ := h <;> exact ⟨rfl, rfl⟩

theorem rejected (prior : d.processDrain ≠ .pending) :
    DiskGuard.transition d .dispatch = none := by
  simp [DiskGuard.transition, prior]

variable {s t : State} {gs : List Action}

theorem Step.closed (step : Step s gs t) (start : s.closed) :
    t.closed ∧ gs.any dispatches = false := by
  unfold State.closed at *
  cases step with
  | worker kind ok =>
    refine ⟨start, ?_⟩
    rename_i a g
    cases a <;> simp_all [independent, dispatches]
  | process pc admit _ | analysis pc admit =>
    rw [pc] at start
    rw [rejected start] at admit
    contradiction
  | insert pc _ => simp [pc] at start
  | beginInner | refused | leave => exact ⟨trivial, rfl⟩
  | resume _ ok =>
    refine ⟨?_, rfl⟩
    simp [(observed ok).1]
    split <;> decide
  | disk _ ok =>
    refine ⟨?_, rfl⟩
    cases h : s.pc <;> simp [h] at start ⊢
    exact never_pending start ok

theorem Path.closed (path : Path s gs t) (start : s.closed) :
    t.closed ∧ gs.any dispatches = false := by
  induction path with
  | nil => exact ⟨start, rfl⟩
  | cons head _ ih =>
    obtain ⟨now, skip⟩ := head.closed start
    obtain ⟨last, rest⟩ := ih now
    exact ⟨last, by simp [List.any_append, skip, rest]⟩

theorem Path.stopped (path : Path s gs t) (aligned : s.aligned) (start : s.closed) :
    DispatchRegistration.Stopped s.gate gs := by
  refine ⟨aligned.trans ?_, Or.inr (path.closed start).2⟩
  cases h : s.pc <;> simp [State.closed, h, Position.owner] at start ⊢

theorem no_registration {past : List Action} {xs ys es}
    (entered : Path {} past s) (waiting : s.pc = .draining ∨ s.pc = .outer)
    (future : Path s gs t) (trace : Trace xs gs es ys) :
    DrainAccounting.Event.register ∉ es := by
  have closed : s.closed := by rcases waiting with h | h <;> simp [State.closed, h]
  have stop := future.stopped (entered.aligned rfl) closed
  rw [trace.registered, (DispatchRegistration.no_insert stop future.gate).1]
  decide

-- A queued child can still attempt a spawn after drain entry. Neither
-- publication nor a disk stop is needed for the next dispatch to fail.
theorem queued_example :
    ∃ s t, Path {} [.dispatch 0, .insert 0] s ∧ s.pc = .draining ∧
      Path s [.spawn 0] t ∧ t.pc = .outer ∧ t.gate.published = false ∧
      t.disk.stop = none ∧ t.gate.task 0 = .attempted := by
  refine ⟨_, _, .cons (.process (i := 0) rfl rfl rfl)
    (.cons (.insert (i := 0) rfl rfl) (.cons (.beginInner rfl) (.nil _))), rfl,
    .cons (.worker (a := .spawn 0) rfl rfl)
      (.cons (.resume (r := true) rfl rfl) (.cons (.refused rfl rfl) (.nil _))),
    rfl, rfl, rfl, rfl⟩

-- Relate independently advancing wrappers and shell control through
-- their common sequence of gate actions. A load can be followed by
-- any number of worker, disk or scheduler steps before the next load.
structure Point where
  shell : State
  tickets : List Ticket

def Point.frame (p : Point) : DispatchRegistration.Frame := ⟨p.shell.gate, p.tickets⟩

def Between (x y : Point) : Prop :=
  ∃ gs es, Path x.shell gs y.shell ∧ Trace x.tickets gs es y.tickets

theorem Between.advance {x y : Point} (segment : Between x y)
    (aligned : x.shell.aligned) (closed : x.shell.closed) :
    y.shell.aligned ∧ y.shell.closed ∧ Gap x.frame y.frame := by
  obtain ⟨_, _, path, trace⟩ := segment
  exact ⟨path.aligned aligned, (path.closed closed).1,
    _, _, trace, path.stopped aligned closed, path.gate⟩

theorem scheduler_poll {a b c d e : Point} {past : List Action}
    (entered : Path {} past a.shell)
    (waiting : a.shell.pc = .draining ∨ a.shell.pc = .outer)
    (ab : Between a b) (bc : Between b c) (cd : Between c d) (de : Between d e) :
    DrainAccounting.sample a.frame.counts b.frame.counts c.frame.counts
      d.frame.counts e.frame.counts = ⟨a.frame.counts.idle, a.frame.counts.report⟩ := by
  have closed : a.shell.closed := by rcases waiting with h | h <;> simp [State.closed, h]
  obtain ⟨b1, b2, first⟩ := ab.advance (entered.aligned rfl) closed
  obtain ⟨c1, c2, second⟩ := bc.advance b1 b2
  obtain ⟨d1, d2, third⟩ := cd.advance c1 c2
  obtain ⟨_, _, fourth⟩ := de.advance d1 d2
  exact DispatchRegistration.shutdown_poll first second third fourth

end HoiminOracle.ShellDrain
