import HoiminOracle.WorkerSettlementProofs

namespace HoiminOracle.WorkerSettlement.Lifecycle
open ResultLifecycle (Status Event)

-- Project a worker in isolation onto a fresh, single-candidate lifecycle.
-- A pending write has no durable entry. Replacing an output on stop is
-- distinct from acknowledging it.
def interrupted : Phase → Bool
  | .drainStart | .drainFinish _ | .settled _ => true
  | _ => false

private def accepted (o : Outcome) : ResultLifecycle.Result := ⟨.m0, o.status, true⟩

private def recorded (s : Status) : ResultLifecycle.Result := ⟨.m0, s, s != .notRun⟩

def project (session : Bool) (p : Phase) (j : Journal) : ResultLifecycle.State :=
  { ResultLifecycle.State.initial ⟨session, false, [.m0], []⟩ with
    stopped := interrupted p
    accepted := j.executions.map accepted
    durable := j.saves.map accepted
    summarized := j.counts.map recorded
    summary := j.counts
    reported := j.finishes.map recorded
    metricsExecuted := j.executions.length }

def events (session : Bool) (p : Phase) (e : Input) : List Event :=
  match p, e with
  | .persisting _, .stop => [.stop, .recordResult .m0]
  | _, .stop => if interrupted p then [] else [.stop]
  | .running, .ack o _ =>
    .accept .m0 o.status :: (if session then [] else [.recordResult .m0])
  | .persisting _, .ack .. => [.persistOk .m0, .recordResult .m0]
  | .finishing _, .ack .. | .drainFinish (.executed ..), .drain => [.reportOk .m0]
  | .drainFinish .notRun, .drain => [.markNotRun .m0]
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
  all_goals first | rfl | cases session <;> rfl

private theorem ack_agrees {session : Bool} {p : Phase} {c : Change} (o : Outcome) (next : Bool)
    (valid : p.valid session) (ran : step session p (.ack o next) = some c) :
    replay (view session p) (events session p (.ack o next)) = some (view session c.phase) := by
  cases p <;> simp only [step] at ran <;> try contradiction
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
      rw [if_neg success]
      exact ih ok

theorem reachable {session : Bool} {p : Phase} {j : Journal} (path : Path session p j) :
    ∃ es, replay (ResultLifecycle.State.initial ⟨session, false, [.m0], []⟩) es =
      some (project session p j) := by
  induction path with
  | start => exact ⟨[], rfl⟩
  | @next prev _ e _ before ran ih =>
    obtain ⟨prefixEvents, ok⟩ := ih
    exact ⟨prefixEvents ++ events session prev e, (replay_append ok _).trans (simulate before ran)⟩

end HoiminOracle.WorkerSettlement.Lifecycle
