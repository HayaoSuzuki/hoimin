import HoiminOracle.WorkerSettlementProofs

namespace HoiminOracle.WorkerSettlement.Lifecycle
open ResultLifecycle (Status Event)

-- Project a worker in isolation onto a single-candidate lifecycle.
-- A pending write has no durable entry. Replacing an output on stop is
-- distinct from acknowledging it.
def interrupted : Phase → Bool
  | .reuseStart _ stopped | .reuseFinish _ stopped | .reused _ stopped => stopped
  | .drainStart | .drainFinish _ | .settled _ => true
  | _ => false

private def accepted (o : Outcome) : ResultLifecycle.Result := ⟨.m0, o.status, true⟩

private def recorded (j : Journal) (s : Status) : ResultLifecycle.Result :=
  ⟨.m0, s, !j.executions.isEmpty⟩

def setup (session : Bool) (j : Journal) : ResultLifecycle.Setup :=
  ⟨session, false, [.m0], j.hits.map fun h => ⟨.m0, h.status, false⟩⟩

def project (session : Bool) (p : Phase) (j : Journal) : ResultLifecycle.State :=
  { ResultLifecycle.State.initial (setup session j) with
    stopped := interrupted p
    accepted := j.executions.map accepted
    durable := (setup session j).seededDurable ++ j.saves.map accepted
    summarized := j.counts.map (recorded j)
    summary := j.counts
    reported := j.finishes.map (recorded j)
    metricsExecuted := j.executions.length }

def events (session : Bool) (p : Phase) (e : Input) : List Event :=
  match p, e with
  | .persisting _, .stop => [.stop, .recordResult .m0]
  | _, .stop => if interrupted p then [] else [.stop]
  | .running, .ack o _ =>
    .accept .m0 o.status :: (if session then [] else [.recordResult .m0])
  | .persisting _, .ack .. => [.persistOk .m0, .recordResult .m0]
  | .finishing _, .ack .. | .drainFinish (.executed ..), .drain => [.reportOk .m0]
  | .reuseFinish .., _ => [.recordResult .m0, .reportOk .m0]
  | .drainFinish .notRun, _ => [.markNotRun .m0]
  | _, _ => []

-- A rejection anywhere in the translated sequence fails the comparison.
def replay (s : ResultLifecycle.State) : List Event → Option ResultLifecycle.State
  | [] => some s
  | e :: es =>
    let v := ResultLifecycle.step s e
    if v.rejection.isSome then none else replay v.state es

private def view (session : Bool) (p : Phase) := project session p (p.expected session)

private theorem stop_agrees (session : Bool) (p : Phase) :
    replay (view session p) (events session p .stop) = some (view session (stop session p).phase) := by
  cases p
  case' persisting o => cases o
  case' reuseStart h stopped => cases stopped
  case' reuseFinish h stopped => cases stopped
  case' reused h stopped => cases stopped
  all_goals first | rfl | cases session <;> rfl

private theorem ack_agrees {session : Bool} {p : Phase} {c : Change} (o : Outcome) (next : Bool)
    (valid : p.valid session) (ran : step session p (.ack o next) = some c) :
    replay (view session p) (events session p (.ack o next)) = some (view session c.phase) := by
  cases p <;> simp only [step] at ran <;> try contradiction
  case' drainFinish r => cases r <;> cases ran <;> rfl
  case' reuseFinish h stopped => cases ran <;> cases session <;> cases stopped <;> cases h <;> rfl
  case' running => cases session <;> cases ran <;> cases o <;> rfl
  case' persisting result =>
    change session = true at valid
    subst session
    cases ran
    cases result <;> rfl
  case' resetting => cases next <;> cases ran <;> rfl
  all_goals cases ran <;> rfl

private theorem drain_agrees {session : Bool} {p : Phase} {c : Change}
    (ran : step session p .drain = some c) :
    replay (view session p) (events session p .drain) = some (view session c.phase) := by
  cases p <;> simp only [step] at ran <;> try contradiction
  case' reuseFinish h stopped => cases ran <;> cases session <;> cases stopped <;> cases h <;> rfl
  case' drainFinish result => cases result <;> cases ran <;> rfl
  all_goals cases ran <;> rfl

theorem simulate {session : Bool} {p : Phase} {j : Journal} {e : Input} {c : Change}
    (path : Path session p j) (ran : step session p e = some c) :
    replay (project session p j) (events session p e) =
      some (project session c.phase (j.append c.delta)) := by
  rw [(path.next ran).invariant.2, path.invariant.2]
  cases e with
  | stop =>
    have eq : stop session p = c := Option.some.inj (by simpa [step] using ran :
      some (stop session p) = some c)
    subst c
    exact stop_agrees session p
  | ack o next => exact ack_agrees o next path.invariant.1 ran
  | drain => exact drain_agrees ran

private theorem replay_append {s t : ResultLifecycle.State} {xs : List Event}
    (ok : replay s xs = some t) (ys : List Event) : replay s (xs ++ ys) = replay t ys := by
  induction xs generalizing s with
  | nil => simp [replay] at ok; subst t; rfl
  | cons e es ih =>
    simp only [List.cons_append, replay] at ok ⊢
    split at ok
    · contradiction
    · rename_i success
      rw [ite_eq_right success]
      exact ih ok

theorem no_new_seed {session : Bool} {p : Phase} {e : Input} {c : Change}
    (ran : step session p e = some c) : c.delta.hits = [] := by
  unfold step at ran
  split at ran
  · cases ran
    cases p <;> rfl
  all_goals
    repeat' split at ran
    all_goals cases ran <;> rfl

theorem reachable {session : Bool} {p : Phase} {j : Journal} (path : Path session p j) :
    ∃ es, replay (ResultLifecycle.State.initial (setup session j)) es =
      some (project session p j) := by
  induction path with
  | start => exact ⟨[], rfl⟩
  | seeded h enabled => exact ⟨[], rfl⟩
  | @next prev log e c before ran ih =>
    have same : setup session (log.append c.delta) = setup session log := by
      simp [setup, Journal.append, no_new_seed ran]
    rw [same]
    obtain ⟨prefixEvents, ok⟩ := ih
    exact ⟨prefixEvents ++ events session prev e, (replay_append ok _).trans (simulate before ran)⟩

end HoiminOracle.WorkerSettlement.Lifecycle
