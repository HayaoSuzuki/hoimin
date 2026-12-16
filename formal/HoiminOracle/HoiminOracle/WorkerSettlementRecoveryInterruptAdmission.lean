import HoiminOracle.WorkerSettlementRecoveryInterruptSchedulerProofs

namespace HoiminOracle.WorkerSettlement.Recovery.Interrupt.Admission

-- A refused write records a disk primary as part of EffectFailed.
-- It starts the ordinary drain without a pending monitor diagnostic.
def start (n : Nat) : State := { initial .effect n with disk := true }

def clear (s : State) : State := { s with disk := false }

def lower : Event → Event
  | .stop .disk => .stop .deadline
  | e => e

variable {s t : State} {e : Event} {es : List Event}

-- The monitor can still retire a request. However a later disk stop
-- cannot introduce an extra diagnostic or bypass the remaining drain.
theorem disk_step (s : State) (recorded : s.disk = true) :
    step s (.stop .disk) = step s (.stop .deadline) := by
  simp [step, newDisk, recorded]
  rfl

private theorem transfer (ok : step s e = some t)
    (recorded : s.disk = true) (free : s.stage.protected = false) :
    t.disk = true ∧ t.stage.protected = false ∧
    step (clear s) (lower e) = some (clear t) ∧
    (t.stage.broken = false → abandoned s e = 0) := by
  rcases s with ⟨stage, disk, cancelled⟩
  change disk = true at recorded
  subst disk
  cases e with
  | stop c =>
    cases stage <;> simp [Stage.protected] at free
    all_goals simp [step, interrupt, newDisk] at ok
    all_goals subst t; cases c <;> exact ⟨rfl, rfl, rfl, fun _ => rfl⟩
  | reply i =>
    cases stage <;> simp [Stage.protected] at free
    case' drain n _ => cases n
    all_goals cases i <;> simp [step, respond] at ok
    all_goals subst t; simp [Stage.protected, Stage.broken, step, clear, lower, respond,
      outputs, abandoned, discarded]

theorem project (ok : run s es = some t) (recorded : s.disk = true)
    (free : s.stage.protected = false) :
    t.disk = true ∧ t.stage.protected = false ∧
    run (clear s) (es.map lower) = some (clear t) ∧
    tally accepted (clear s) (es.map lower) = tally accepted s es ∧
    tally abandoned (clear s) (es.map lower) = tally abandoned s es ∧
    (t.stage.broken = false → tally abandoned s es = 0) := by
  induction es generalizing s with
  | nil => cases ok; exact ⟨recorded, free, rfl, rfl, rfl, fun _ => rfl⟩
  | cons e es ih =>
    simp only [run, Option.bind_eq_some_iff] at ok
    obtain ⟨u, first, rest⟩ := ok
    obtain ⟨disk, safe, next, intact⟩ := transfer first recorded free
    obtain ⟨last, final, ran, count, skipped, keep⟩ := ih rest disk safe
    have one : accepted (clear s) (lower e) = accepted s e ∧
        abandoned (clear s) (lower e) = abandoned s e := by
      cases e with
      | stop c => cases c <;> cases s <;> simp [accepted, abandoned, clear, lower, consumed, discarded]
      | reply i => exact ⟨rfl, rfl⟩
    refine ⟨last, final, ?_, ?_, ?_, fun good => ?_⟩
    · rw [List.map_cons, run, next]; exact ran
    · simp [tally, first, next, one.1, count]
    · simp [tally, first, next, one.2, skipped]
    · have unbroken : u.stage.broken = false := by
        cases h : u.stage.broken
        · rfl
        · simp [(accounting rest).2 h] at good
      simp [tally, first, intact unbroken, keep good]

-- No restrictions on the scheduler or on the number of output retries.
theorem intact {p : Stream.Plan} {a : Stream.State} (path : Stream.Reached p a)
    (ok : run (start (pending p.session a)) es = some t)
    (clean : t.stage = .cleanup false) :
    let s := start (pending p.session a)
    ∃ u : Team.State, Failure.advance p.session (tally accepted s es)
      (Failure.start p.session a .effect) = some (.effect u) ∧
      u.workers.map Failure.evidence = a.team.workers.map Failure.evidence ∧
      ∀ w ∈ u.workers, w.log.starts = 1 ∧ w.log.finishes = w.log.counts ∧
        w.log.counts.length = 1 := by
  have free : (start (pending p.session a)).stage.protected = false := by
    cases pending p.session a <;> rfl
  obtain ⟨_, _, ran, count, lost, keep⟩ := project ok rfl free
  obtain ⟨u, moved, same, _, done⟩ := journals path ran
  intro s
  refine ⟨u, ?_, same, done ?_ ?_⟩
  · rw [← show tally accepted (clear s) (es.map lower) = tally accepted s es from count]
    exact moved
  · simp [clear, clean, Stage.pending]
  · exact lost.trans (keep (by rw [clean]; rfl))

end HoiminOracle.WorkerSettlement.Recovery.Interrupt.Admission
