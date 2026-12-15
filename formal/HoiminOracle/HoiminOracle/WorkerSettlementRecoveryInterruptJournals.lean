import HoiminOracle.WorkerSettlementRecoveryInterrupt

namespace HoiminOracle.WorkerSettlement.Recovery.Interrupt

variable {s t : State} {e : Event} {es : List Event}

def accepted (s : State) := consumed s.stage
def abandoned (s : State) := discarded s.stage

private theorem balance (ok : step s e = some t) :
    s.stage.pending = accepted s e + abandoned s e + t.stage.pending ∧
      (s.stage.broken → t.stage.broken) := by
  rcases s with ⟨stage, disk, cancelled⟩
  cases e with
  | stop c =>
    cases stage <;> simp [step, interrupt] at ok
    all_goals subst t; cases disk <;> cases c <;>
      simp [accepted, abandoned, consumed, discarded, newDisk, Stage.pending, Stage.broken]
  | reply i =>
    cases stage
    case' drain n _ => cases n
    case' diskFinal _ saved => cases saved
    all_goals cases i <;> simp [step, respond] at ok
    all_goals subst t; simp [accepted, abandoned, consumed, discarded, outputs,
      Stage.pending, Stage.broken] <;> omega

theorem accounting (ok : run s es = some t) :
    s.stage.pending = tally accepted s es + tally abandoned s es + t.stage.pending ∧
      (s.stage.broken → t.stage.broken) := by
  induction es generalizing s with
  | nil => cases ok; simp [tally]
  | cons e es ih =>
    simp only [run, Option.bind_eq_some_iff] at ok
    obtain ⟨u, first, rest⟩ := ok
    obtain ⟨eq, broken⟩ := balance first
    obtain ⟨tail, keep⟩ := ih rest
    refine ⟨?_, fun h => keep (broken h)⟩
    simp [tally, first]
    omega

-- Project to just the acknowledged candidate outputs. A failed disk
-- diagnostic can abandon an undelivered suffix even with delivery intact.
private theorem project (session : Bool) {n k : Nat} (le : k ≤ n) :
    Recovery.run session (Recovery.outputs false n) (List.replicate k .ack) =
      some (Recovery.outputs false (n-k)) ∧
    Recovery.tally Recovery.consumed session (Recovery.outputs false n)
      (List.replicate k .ack) = k ∧
    Recovery.tally Recovery.discarded session (Recovery.outputs false n)
      (List.replicate k .ack) = 0 := by
  induction k generalizing n with
  | zero => exact ⟨rfl, rfl, rfl⟩
  | succ k ih =>
    cases n with
    | zero => omega
    | succ n =>
      obtain ⟨ran, count, dropped⟩ := ih (Nat.le_of_succ_le_succ le)
      rw [List.replicate_succ, Nat.succ_sub_succ]
      refine ⟨ran, ?_, (Nat.zero_add _).trans dropped⟩
      exact (congrArg (1 + ·) count).trans (Nat.add_comm _ _)

theorem journals {p : Stream.Plan} {a : Stream.State} (path : Stream.Reached p a)
    (ok : run (initial .effect (pending p.session a)) es = some t) :
    let s := initial .effect (pending p.session a)
    ∃ u : Team.State, Failure.advance p.session (tally accepted s es)
      (Failure.start p.session a .effect) = some (.effect u) ∧
      u.workers.map Failure.evidence = a.team.workers.map Failure.evidence ∧
      Team.Invariant p.session a.team.workers.length u ∧
      (t.stage.pending = 0 → tally abandoned s es = 0 →
        ∀ w ∈ u.workers, w.log.starts = 1 ∧ w.log.finishes = w.log.counts ∧
          w.log.counts.length = 1) := by
  intro s
  have eq : s.stage.pending = pending p.session a := by
    unfold s
    cases pending p.session a <;> rfl
  have counts := (accounting ok).1
  change s.stage.pending = tally accepted s es + tally abandoned s es + t.stage.pending at counts
  rw [eq] at counts
  obtain ⟨ran, count, dropped⟩ := project p.session
    (show tally accepted s es ≤ pending p.session a by omega)
  obtain ⟨u, moved, same, valid, done⟩ := Recovery.journals path ran
  rw [Recovery.simulation ran, count] at moved
  refine ⟨u, ?_, same, valid, ?_⟩
  · simpa using congrArg (Option.map Prod.snd) moved
  · intro zero intact
    apply done _ dropped
    rw [show pending p.session a - tally accepted s es = 0 by omega]
    rfl

def retains (s : State) : Event → Bool
  | .stop _ => s.stage.protected
  | _ => false

theorem protected_stop {c : Team.Cause} (keep : retains s (.stop c) = true) :
    step s (.stop c) = some { s with
      disk := s.disk || c == .disk
      cancelled := s.cancelled || c == .cancel } := by
  rcases s with ⟨stage, disk, cancelled⟩
  cases stage <;> simp [retains, Stage.protected] at keep <;> rfl

def requested (cause : Team.Cause) : List Event → Bool
  | [] => false
  | .stop c :: rest => (c == cause) || requested cause rest
  | .reply _ :: rest => requested cause rest

theorem flags (ok : run s es = some t) :
    t.disk = (s.disk || requested .disk es) ∧
    t.cancelled = (s.cancelled || requested .cancel es) := by
  induction es generalizing s with
  | nil => cases ok; simp [requested]
  | cons e es ih =>
    simp only [run, Option.bind_eq_some_iff] at ok
    obtain ⟨u, first, rest⟩ := ok
    have h := ih rest
    cases e <;> simp only [step, Option.map_eq_some_iff] at first
    all_goals obtain ⟨_, _, rfl⟩ := first
    all_goals simp [requested, h.1, h.2, Bool.or_assoc]

end HoiminOracle.WorkerSettlement.Recovery.Interrupt
