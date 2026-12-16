import HoiminOracle.WorkerSettlementRecoveryLimit

namespace HoiminOracle.WorkerSettlement.Recovery

-- Only successful candidate-output acknowledgements may consume
-- journal transitions. Delivery failure discards the remaining suffix.
def consumed : Mode → Input → Nat
  | .drain .., .ack => 1
  | _, _ => 0

def discarded : Mode → Input → Nat
  | .drain n _, .delivery => n+1
  | _, _ => 0

def tally (f : Mode → Input → Nat) (session : Bool) : Mode → List Input → Nat
  | _, [] => 0
  | m, e :: es => f m e + (step session m e).elim 0 (fun u => tally f session u es)

variable {session : Bool} {m t : Mode} {es : List Input} {a b : Failure.State}

private theorem pending_step {e : Input} (ok : step session m e = some t) :
    m.pending = consumed m e + discarded m e + t.pending := by
  cases m
  case' drain n _ => cases n
  case' cleanup broken => cases broken
  case' cleanupDiagnostic broken _ => cases broken
  all_goals cases e <;> simp [step] at ok
  all_goals subst t; cases session <;>
    simp [consumed, discarded, Mode.pending, outputs, afterCleanup] <;> omega

theorem accounting (ok : run session m es = some t) :
    m.pending = tally consumed session m es + tally discarded session m es + t.pending := by
  induction es generalizing m with
  | nil => cases ok; simp [tally]
  | cons e es ih =>
    simp only [run, Option.bind_eq_some_iff] at ok
    obtain ⟨u, first, rest⟩ := ok
    have := pending_step first
    have tail := ih rest
    simp [tally, first]
    omega

-- This cursor runs the actual worker changes for each candidate reply.
-- Cleanup and report transitions leave it fixed, including their failures.
def drive (session : Bool) : Mode → Failure.State → List Input → Option (Mode × Failure.State)
  | m, a, [] => some (m, a)
  | m, a, e :: es => do
    let next ← step session m e
    let cursor ← Failure.advance session (consumed m e) a
    drive session next cursor es

private theorem add (session : Bool) (n k : Nat) (a : Failure.State) :
    Failure.advance session (n+k) a =
      (Failure.advance session n a).bind (Failure.advance session k) := by
  induction n generalizing a with
  | zero => rw [Nat.zero_add]; rfl
  | succ n ih =>
    simp only [Nat.succ_add, Failure.advance, Option.bind_assoc]
    exact congrArg _ (funext ih)

theorem simulation (ok : run session m es = some t) :
    drive session m a es =
      (Failure.advance session (tally consumed session m es) a).map (t, ·) := by
  induction es generalizing m a with
  | nil => cases ok; rfl
  | cons e es ih =>
    simp only [run, Option.bind_eq_some_iff] at ok
    obtain ⟨u, first, rest⟩ := ok
    simp only [drive, tally, first, bind, Option.bind_some, Option.elim_some, add]
    cases ran : Failure.advance session (consumed m e) a with
    | none => rfl
    | some v => exact ih rest


private theorem drain_prefix (session : Bool) (s : Team.State) (cut : s.exhausted = true)
    {ws : List Team.Worker} (ready : Team.Ready ws) {n : Nat} (le : n ≤ Team.remaining ws) :
    ∃ u, Team.advance session n (Team.afterDrain s ws) = some u ∧
      (n = Team.remaining ws → u.mode = .verify) := by
  induction n generalizing ws with
  | zero =>
    refine ⟨_, rfl, fun eq => ?_⟩
    by_cases closed : ws.all Team.Worker.closed = true
    · simp [Team.afterDrain, closed, cut]
    obtain ⟨_, _, _, _, less⟩ := Team.respond_drain session s ready closed
    omega
  | succ n ih =>
    have openWork : ¬ ws.all Team.Worker.closed = true := by
      intro closed
      have := Team.closed_zero closed
      omega
    obtain ⟨ys, moved, valid, _, less⟩ := Team.respond_drain session s ready openWork
    obtain ⟨u, ran, done⟩ := ih valid (by omega)
    rw [Team.advance, moved]
    exact ⟨u, ran, fun _ => done (by omega)⟩

-- The same cursor works for every prefix, including a delivery failure
-- halfway through draining. Only the undiscarded full drain settles all workers.
theorem journals {p : Stream.Plan} {s : Stream.State} (path : Stream.Reached p s)
    (ok : run p.session (outputs false (pending p.session s)) es = some t) :
    let m := outputs false (pending p.session s)
    ∃ u : Team.State, drive p.session m (Failure.start p.session s .effect) es = some (t, .effect u) ∧
      u.workers.map Failure.evidence = s.team.workers.map Failure.evidence ∧
      Team.Invariant p.session s.team.workers.length u ∧
      (t.pending = 0 → tally discarded p.session m es = 0 →
        ∀ w ∈ u.workers, w.log.starts = 1 ∧ w.log.finishes = w.log.counts ∧
          w.log.counts.length = 1) := by
  intro m
  have eq : (outputs false (pending p.session s)).pending = pending p.session s := by
    cases pending p.session s <;> rfl
  have counts := accounting ok
  rw [eq] at counts
  let frozen := { s.team with exhausted := true }
  obtain ⟨u, ran, done⟩ := drain_prefix p.session frozen rfl
    (Team.withdrawn_ready p.session s.team.workers) (show tally consumed p.session m es ≤ pending p.session s by unfold m; omega)
  have inv := Team.withdraw_valid (session := p.session) frozen
    (jobs := s.team.workers.length) rfl path.accounting.journals.localPaths
  obtain ⟨valid, stable⟩ := Failure.history inv ran
  refine ⟨u, ?_, stable.trans (Failure.withdraw_evidence _ _), valid, ?_⟩
  · rw [simulation ok, Failure.start, Failure.effect_advance]
    change Team.advance p.session _ (Team.withdraw p.session frozen) = some u at ran
    rw [ran]
    rfl
  · intro empty intact
    unfold m at intact
    have h := done (show tally consumed p.session m es = pending p.session s by unfold m; omega)
    exact valid.final_counts (by rw [h]; rfl)

theorem frozen (ok : run session (.diagnostic .delivery) es = some t) :
    drive session (.diagnostic .delivery) a es = some (t, a) := by
  have counts := accounting ok
  simp only [Mode.pending] at counts
  rw [simulation ok, show tally consumed session (.diagnostic .delivery) es = 0 by omega]
  rfl

end HoiminOracle.WorkerSettlement.Recovery
