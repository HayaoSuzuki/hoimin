import HoiminOracle.WorkerSettlementFailure

namespace HoiminOracle.WorkerSettlement.Failure

variable {session : Bool} {ws ys : List Team.Worker} {s t : Team.State} {jobs n : Nat}

-- Everything accepted before failure stays at its original candidate
-- position. No replacement output can create a process result or save.
def evidence (w : Team.Worker) := (w.log.executions, w.log.saves, w.log.hits)

def expected (w : Team.Worker) : ResultLifecycle.Status :=
  match w.log.executions.head?, w.log.hits.head? with
  | some o, _ => o.status
  | _, some h => h.status
  | _, _ => .notRun

private theorem withdraw_evidence (session : Bool) (ws : List Team.Worker) :
    (ws.map (Team.Worker.withdraw session)).map evidence = ws.map evidence := by
  rw [List.map_map]
  apply List.map_congr_left
  intro w _
  cases h : w.phase <;> simp [Function.comp, evidence, Team.Worker.withdraw, h, stop, Journal.append]

private theorem drain_evidence (ran : Team.update session .drain ws n = some ys) :
    ys.map evidence = ws.map evidence := by
  induction ws generalizing n ys with
  | nil => simp [Team.update] at ran
  | cons w ws ih =>
    cases n with
    | zero =>
      cases h : step session w.phase .drain with
      | none => simp [Team.update, h] at ran
      | some c =>
        simp [Team.update, h] at ran
        subst ys
        simp only [List.map_cons, List.cons.injEq, and_true]
        cases phase : w.phase
        case' drainFinish r => cases r
        all_goals simp [step, phase] at h
        all_goals subst c; simp [evidence, Journal.append]
    | succ n =>
      simp only [Team.update, Option.map_eq_some_iff] at ran
      obtain ⟨zs, moved, rfl⟩ := ran
      simp [ih moved]

private theorem response (inv : Team.Invariant session jobs s) (ok : Team.respond session s = some t) :
    Team.Invariant session jobs t ∧ t.workers.map evidence = s.workers.map evidence := by
  unfold Team.respond at ok
  split at ok
  · rename_i draining
    simp at draining
    simp only [bind, Option.bind_eq_some_iff] at ok
    obtain ⟨i, _, ran⟩ := ok
    refine ⟨Team.preserved_step inv ran, ?_⟩
    simp only [Team.transition, draining, bind, Option.bind_eq_some_iff] at ran
    obtain ⟨_, _, _, moved, eq⟩ := ran
    cases eq
    exact drain_evidence moved
  · refine ⟨Team.preserved_step inv ok, ?_⟩
    rcases s with ⟨workers, mode, exhausted, cause⟩
    cases mode <;> simp only [Team.transition] at ok <;> cases ok <;>
      first | rfl | exact withdraw_evidence _ _

private theorem history (inv : Team.Invariant session jobs s)
    (ok : Team.advance session n s = some t) :
    Team.Invariant session jobs t ∧ t.workers.map evidence = s.workers.map evidence := by
  induction n generalizing s with
  | zero => cases ok; exact ⟨inv, rfl⟩
  | succ n ih =>
    simp only [Team.advance, Option.bind_eq_some_iff] at ok
    obtain ⟨a, ran, tail⟩ := ok
    obtain ⟨valid, same⟩ := response inv ran
    obtain ⟨last, rest⟩ := ih valid tail
    exact ⟨last, rest.trans same⟩


private theorem effect_advance (session : Bool) (n : Nat) (s : Team.State) :
    advance session n (.effect s) = (Team.advance session n s).map .effect := by
  induction n generalizing s with
  | zero => rfl
  | succ n ih =>
    cases h : Team.respond session s <;> simp [advance, Team.advance, respond, h, ih]

private theorem completed (inv : Team.Invariant session jobs t) (done : t.mode = .done)
    (w : Team.Worker) (member : w ∈ t.workers) :
    w.log.starts = 1 ∧ w.log.counts = [expected w] ∧ w.log.finishes = w.log.counts := by
  have closed := List.all_eq_true.mp (inv.gate (by rw [done]; rfl)) w member
  rw [(inv.localPaths w member).invariant.2]
  unfold expected
  rw [(inv.localPaths w member).invariant.2]
  cases phase : w.phase
  case' settled r => cases r
  all_goals simp [Team.Worker.closed, phase, Phase.expected, executed] at closed ⊢

theorem recovery {p : Stream.Plan} {a : Stream.State} (path : Stream.Reached p a) :
    let replies := cost p.session a .effect
    replies ≤ 2 * a.team.workers.length + 4 ∧
    ∃ last, advance p.session replies (start p.session a .effect) = some last ∧
      request last = .done ∧ respond p.session last = none ∧
      last.workers.length = a.team.workers.length ∧
      ∀ (i : Nat) (w : Team.Worker), a.team.workers[i]? = some w →
        ∃ v : Team.Worker, last.workers[i]? = some v ∧ evidence v = evidence w ∧
          v.log.starts = 1 ∧ v.log.counts = [expected w] ∧ v.log.finishes = v.log.counts := by
  let frozen := { a.team with exhausted := true }
  have inv := Team.withdraw_valid (session := p.session) frozen
    (jobs := a.team.workers.length) rfl path.accounting.journals.localPaths
  obtain ⟨last, ran, done⟩ := Team.finish_drain p.session frozen
    (Team.withdrawn_ready p.session a.team.workers)
  obtain ⟨valid, stable⟩ := history inv ran
  have equal := stable.trans (withdraw_evidence p.session a.team.workers)
  refine ⟨?_, .effect last, ?_, ?_, ?_, valid.size, ?_⟩
  · have bound := Team.remaining_bound (a.team.workers.map (Team.Worker.withdraw p.session))
    rw [List.length_map] at bound
    simp only [cost, Team.finalCost, if_true]
    split <;> omega
  · rw [start, effect_advance]
    exact congrArg (Option.map State.effect) ran
  · simp [request, done]
  · simp [respond, Team.respond, Team.transition, done]
  · intro i w found
    have same := congrArg (fun xs : List (List Outcome × List Outcome × List Hit) => xs[i]?) equal
    simp only [List.getElem?_map, found, Option.map_some, Option.map_eq_some_iff] at same
    obtain ⟨v, atEnd, eq⟩ := same
    have status : expected v = expected w := by
      simp [evidence] at eq
      simp [expected, eq]
    refine ⟨v, atEnd, eq, ?_⟩
    rw [← status]
    exact completed valid done v (List.mem_of_getElem? atEnd)


-- The list ends exactly at termination. In particular it cannot admit
-- another read, an integrity check, or a second diagnostic.
def accepts (session : Bool) : List Request → State → Bool
  | [], a => request a == .done && (respond session a).isNone
  | r :: rs, a => request a == r && (respond session a).any (accepts session rs)

def finalRequests (session : Bool) : List Request :=
  [.diagnostic, .cleanup, .report] ++ if session then [.closeSession] else []

private theorem order (session : Bool) (s : Team.State) (cut : s.exhausted = true)
    (ready : Team.Ready ws) :
    accepts session (List.replicate (Team.remaining ws) .drain ++ finalRequests session)
      (.effect (Team.afterDrain s ws)) = true := by
  generalize size : Team.remaining ws = n
  induction n generalizing ws with
  | zero =>
    by_cases closed : ws.all Team.Worker.closed = true
    · rw [Team.afterDrain, if_pos closed, if_pos cut]
      cases session <;> rfl
    obtain ⟨_, _, _, _, less⟩ := Team.respond_drain session s ready closed
    omega
  | succ n ih =>
    have openWork : ¬ws.all Team.Worker.closed = true := by
      intro closed
      have := Team.closed_zero closed
      omega
    obtain ⟨ys, moved, valid, _, less⟩ := Team.respond_drain session s ready openWork
    have first : request (.effect (Team.afterDrain s ws)) = .drain := by
      simp [request, Team.afterDrain, openWork]
    rw [List.replicate_succ, List.cons_append, accepts, first, respond, moved]
    exact ih valid (by omega)

theorem recovery_order (session : Bool) (a : Stream.State) :
    accepts session (List.replicate
      (Team.remaining (a.team.workers.map (Team.Worker.withdraw session))) .drain ++
      finalRequests session) (start session a .effect) = true :=
  order session { a.team with exhausted := true } rfl (Team.withdrawn_ready session _)

end HoiminOracle.WorkerSettlement.Failure
