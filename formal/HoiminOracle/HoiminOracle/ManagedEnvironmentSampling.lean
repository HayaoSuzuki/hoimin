import HoiminOracle.ManagedEnvironmentBound

namespace HoiminOracle.ManagedEnvironment.Contention.Interruption

variable {k n now deadline : Nat} {a : Fin k → Nat} {p q b c d e : Model k}
  {xs ys : List (Input k)} {r : Drain.Reads} {extra : List DispatchRegistration.Ticket}

-- Both projections preserve the job table. The authorization poll
-- observes physical counters. Allocation membership is read only after
-- the five loads and does not require an owner to have published.
theorem later_submission (start : execute a {} xs = some p) (closed : p.raw.sealed)
    (later : execute a p ys = some q)
    (first : r.lifecycle.tickets = (frame p.raw).tickets ++ extra) (ordered : Drain.Ordered r) :
    Drain.submits n (snapshot n (view q)) r now deadline ↔
      now < deadline ∧ active p.raw = 0 ∧
      (∀ t ∈ extra, t.slot.cost.report = (true, true)) ∧
      ∃ w, w < n ∧ p.raw.slots w ≠ .unused := by
  obtain ⟨path, retained⟩ := from_empty start
  have rest := (refinement retained (reachable path) later).1
  rw [Contention.later_submission path closed rest (extra := extra) first ordered]
  simp only [ne_eq, same_handle start]
  rfl

-- A slice contains exactly the events between two adjacent loads when
-- dispatch has stopped. A prior registration may still be polled.
def Slice (a : Fin k → Nat) (p q : Model k) : Prop :=
  ∃ ys, execute a p ys = some q ∧ (ys.flatMap encode).flatMap insert = []

private theorem project (path : execute a {} xs = some p) (s : Slice a p q) :
    (∃ zs, execute a {} zs = some q) ∧ Segment a (view p) (view q) := by
  obtain ⟨ys, later, stop⟩ := s
  obtain ⟨ordinary, retained⟩ := from_empty path
  exact ⟨⟨_, append_execute path later⟩,
    ⟨_, (refinement retained (reachable ordinary) later).1, stop⟩⟩

theorem sampled (path : execute a {} xs = some p) (closed : p.raw.sealed)
    (ab : Slice a p b) (bc : Slice a b c) (cd : Slice a c d) (de : Slice a d e) :
    let reads : Drain.Reads :=
      ⟨frame p.raw, frame b.raw, frame c.raw, frame d.raw, frame e.raw⟩
    Drain.submits n (snapshot n (view e)) reads now deadline ↔
      now < deadline ∧ active p.raw = 0 ∧ ∃ w, w < n ∧ p.raw.slots w ≠ .unused := by
  obtain ⟨⟨_, bPath⟩, s₁⟩ := project path ab
  obtain ⟨⟨_, cPath⟩, s₂⟩ := project bPath bc
  obtain ⟨⟨_, dPath⟩, s₃⟩ := project cPath cd
  have s₄ := (project dPath de).2
  have ordinary := Contention.sampled (n := n) (now := now) (deadline := deadline)
    (from_empty path).1 closed s₁ s₂ s₃ s₄
  simp only [ne_eq, same_handle path] at ordinary
  exact ordinary

-- The last owner disappears immediately after the first load. There
-- is no new writer and the same deadline is funded for both polls.
-- Only a fresh poll can grant cleanup of the retained reservation.
theorem interrupted_between_loads :
    let a : Fin 1 → Nat := fun _ => 0
    let before := [Input.normal (.act 0 .submit), .normal (.act 0 .poll),
      .normal (.act 0 .claim), .normal .close]
    ∃ p q, execute a {} before = some p ∧ execute a p [.interrupt 0] = some q ∧
      p.raw.sealed ∧ q.lost 0 ∧ active p.raw = 1 ∧ active q.raw = 0 ∧
      let first := frame p.raw
      let last := frame q.raw
      let pool := snapshot 1 (view q)
      Drain.submits 1 pool ⟨first, last, last, last, last⟩ 0 1 = false ∧
      Drain.submits 1 pool (Drain.repeatPoll last) 0 1 = true := by
  exact ⟨_, _, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl⟩

theorem stays_quiet (path : execute a {} xs = some p) (quiet : active p.raw = 0)
    (s : Slice a p q) : active q.raw = 0 := by
  obtain ⟨_, _, rest, stop⟩ := project path s
  have progress := (gap (well_formed (from_empty path).1) rest stop).progress
  have no : (frame (view p)).counts.tasks = 0 := (tasks _).trans quiet
  have stable := progress.stable no
  change active (view q) = 0
  rw [← tasks, DispatchRegistration.Frame.counts, stable]
  exact no

-- Deliberately violate the dispatch contract. Seal refuses a later
-- claim, but it does not prevent registering the request in the gap.
-- The observer misses that guard even with a fully funded clock.
theorem late_registration :
    let a : Fin 2 → Nat := fun _ => 0
    let before := [Input.normal (.act 0 .submit), .normal (.act 0 .poll),
      .normal (.act 0 .claim), .normal (.act 0 (.publish true)),
      .normal (.act 0 .release), .normal (.act 0 .leave), .normal .close]
    ∃ p q t, execute a {} before = some p ∧ execute a p [.normal (.act 1 .submit)] = some q ∧
      p.raw.sealed ∧ active p.raw = 0 ∧ active q.raw = 1 ∧ ¬ Slice a p q ∧
      execute a q [.normal (.act 1 .poll), .normal (.act 1 .claim)] = some t ∧
      (t.raw.jobs 1).reply = .unavailable ∧
      let first := frame p.raw
      let last := frame q.raw
      let pool := snapshot 1 (view q)
      Drain.submits 1 pool ⟨first, last, last, last, last⟩ 0 1 = true ∧
      Drain.submits 1 pool (Drain.repeatPoll last) 0 1 = false := by
  intro a before
  refine ⟨_, _, _, rfl, rfl, rfl, rfl, rfl, ?_, rfl, rfl, rfl, rfl⟩
  intro later
  have impossible := stays_quiet (a := a) (xs := before) rfl rfl later
  exact Nat.noConfusion (show 1 = 0 from impossible)

end HoiminOracle.ManagedEnvironment.Contention.Interruption
