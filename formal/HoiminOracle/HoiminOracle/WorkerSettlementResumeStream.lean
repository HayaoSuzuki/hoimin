import HoiminOracle.WorkerSettlementResumeProofs
import HoiminOracle.WorkerSettlementStreamProgress

namespace HoiminOracle.WorkerSettlement.Resume.Single
open ResultLifecycle (Status)

-- One physical worker, one loaded candidate and an arbitrary unread suffix.
-- The stream knows the lookup answer in advance. A cancelled lookup may
-- therefore agree with any planned row, including a conclusive result.
def plan (row : Option Status) (tail : List (Option Status)) : Stream.Plan :=
  { session := true, jobs := 1, total := tail.length + 1, stored := row :: tail }

def agrees (row : Option Status) : Source → Prop
  | .unknown | .cancelled none => True
  | .hit h | .cancelled (some h) => row = some h.status
  | .miss accepted => row = accepted
  | .effect _ | .delivery _ => False

def view (s : State) : Stream.State :=
  let ws := [s.worker]
  match s.source with
  | .cancelled _ =>
    let mode := if s.mode == .next then Team.Mode.eof else .draining
    { slots := [.idle], team := { workers := ws, mode, cause := some .cancel } }
  | _ =>
    let slot := match s.mode with
      | .lookup => Stream.Slot.lookup 0
      | .next => .reading
      | _ => .busy 0
    { slots := [slot], team := { workers := ws } }

-- The process outcome argument is ignored by lookup and synthetic output.
-- Identity errors and late probes leave the stream unchanged.
def input (s : State) : Command → Option Stream.Input
  | .reply _ true => some (.reply 0 .killed)
  | .ack => match s.source with
    | .cancelled _ => some .global
    | _ => some (.reply 0 .killed)
  | .cancel => some (.stop .cancel)
  | _ => none

def follow (p : Stream.Plan) (s : State) (e : Command) : Option Stream.State :=
  match input s e with
  | none => some (view s)
  | some i => Stream.transition p (view s) i

variable {s t : State} {e : Command} {v : Verdict}
  {row : Option Status} (tail : List (Option Status))

theorem initial (row : Option Status) :
    Stream.transition (plan row tail) (Stream.initial (plan row tail)) (.reply 0 .killed) =
      some (view {}) := by
  simp [plan, Stream.initial, Stream.transition, Stream.reply, Stream.load, Stream.schedule,
    Stream.resume, Stream.Plan.lookup, Stream.Plan.admitted, Stream.Plan.fresh, view]
  rfl

private theorem ack (shape : Fits s.mode s.source s.worker.phase)
    (ok : acknowledge s = some t) (after : agrees row t.source) :
    agrees row s.source ∧ follow (plan row tail) s .ack = some (view t) := by
  rcases s with ⟨m, src, ⟨p, j⟩, l⟩
  change Fits m src p at shape
  cases shape
  case' effect r => cases r
  case' abandonStart r => cases r
  case' abandonFinish r => cases r
  all_goals try contradiction
  all_goals simp [acknowledge, step, Team.Worker.closed] at ok
  all_goals subst t
  all_goals first | exact ⟨after, rfl⟩ | exact False.elim after

private theorem waiting (history : Reached s) (pending : s.mode = .lookup) :
    s.source = .unknown ∧ s.worker = {} := by
  have shape := history.fits
  have journal := history.path.invariant.2
  rcases s with ⟨m, src, ⟨p, j⟩, l⟩
  change Fits m src p at shape
  change j = p.expected true at journal
  change m = .lookup at pending
  subst m j
  cases shape
  · exact ⟨rfl, rfl⟩
  all_goals rename_i recov; cases recov

private theorem lookup (history : Reached s) (delivered : Option Status)
    (ok : transition s (.reply delivered true) = some (t, v)) (after : agrees row t.source) :
    agrees row s.source ∧ follow (plan row tail) s (.reply delivered true) = some (view t) := by
  have pending : s.mode = .lookup := by
    cases h : s.mode <;> simp [transition, h] at ok ⊢
  obtain ⟨src, worker⟩ := waiting history pending
  rw [src]
  refine ⟨trivial, ?_⟩
  simp only [transition, pending] at ok
  split at ok
  · rename_i miss
    cases ok
    change row = delivered at after
    subst row
    simp only [follow, input, view, src, worker, pending, Stream.transition, Stream.reply,
      Stream.resolve, Stream.Plan.cached, plan, Stream.Plan.lookup, Stream.Plan.admitted,
      List.getElem?_cons_zero, Option.join_some, miss]
    rfl
  · rename_i h found
    cases ok
    change row = some h.status at after
    subst row
    cases h <;> simp only [follow, input, view, src, worker, pending] <;> rfl

theorem simulate (history : Reached s) (ok : transition s e = some (t, v))
    (after : agrees row t.source) :
    agrees row s.source ∧ follow (plan row tail) s e = some (view t) := by
  have ran := ok
  unfold transition at ok
  split at ok
  · contradiction
  · cases ok
    exact ⟨after, rfl⟩
  · exact lookup tail history _ ran after
  · simp only [Option.map_eq_some_iff, Prod.mk.injEq] at ok
    obtain ⟨_, accepted, rfl, _⟩ := ok
    exact ack tail history.fits accepted after
  · rename_i pending
    obtain ⟨src, worker⟩ := waiting history pending
    cases ok
    simp only [follow, input, view, replaceOutput, src, pending, worker, agrees]
    exact ⟨trivial, rfl⟩
  · rename_i h active cached
    cases ok
    have shape := history.fits
    rw [active, cached] at shape
    rw [cached]
    refine ⟨after, ?_⟩
    simp only [follow, input, view, replaceOutput, active, cached]
    generalize s.worker = w at shape ⊢
    rcases w with ⟨p, j⟩
    change Fits .output (.hit h) p at shape
    cases shape <;> rfl
  · cases ok; exact False.elim after
  · cases ok; exact False.elim after
  · cases (late_reply ran).1
    exact ⟨after, rfl⟩
  · contradiction

theorem reachable (history : Reached s) (compatible : agrees row s.source) :
    Stream.Reached (plan row tail) (view s) := by
  induction history with
  | start => exact .next .start (initial tail row)
  | @next s t e v before ran ih =>
    obtain ⟨prior, moved⟩ := simulate tail before ran compatible
    unfold follow at moved
    split at moved
    · rw [← Option.some.inj moved]
      exact ih prior
    · exact .next (ih prior) moved

-- Cancellation leaves one or two synthetic acknowledgements before
-- the first unread candidate. No extra lookup is charged at that point.
private theorem cancel_prefix (history : Reached s)
    (cancel : transition s .cancel = some (t, v)) (compatible : agrees row t.source) :
    (view s).team.mode = .active ∧
    Stream.stopCost (plan row tail) (view s) .cancel =
      (2 - s.worker.log.starts) + (3 * tail.length + 5) ∧
    ∃ next, advance (2 - s.worker.log.starts) t = some next ∧
      Stream.advance (plan row tail) (2 - s.worker.log.starts) (view t) = some (view next) ∧
      (view next).team.workers = [next.worker] := by
  have shape := history.fits
  have journal := history.path.invariant.2
  rcases s with ⟨m, src, ⟨p, j⟩, l⟩
  change Fits m src p at shape
  change j = p.expected true at journal
  subst j
  cases shape
  case' effect r => cases r
  case' abandonStart r => cases r
  case' abandonFinish r => cases r
  all_goals cases cancel
  all_goals refine ⟨rfl, ?_, _, rfl, rfl, rfl⟩
  all_goals
    simp [Stream.stopCost, plan, view, Team.stopCost, Team.finalCost, Team.remaining,
      Team.outputCost, Team.Worker.withdraw, stop, Phase.expected]
    <;> omega

private theorem split_replies (p : Stream.Plan) (n k : Nat) (a : Stream.State) :
    Stream.advance p (n + k) a =
      (Stream.advance p n a).bind (Stream.advance p k) := by
  induction n generalizing a with
  | zero => simp [Stream.advance]
  | succ n ih =>
    simp only [Nat.succ_add, Stream.advance, Option.bind_assoc]
    exact congrArg _ (funext ih)

theorem shutdown (history : Reached s) (cancel : transition s .cancel = some (t, v))
    (compatible : agrees row t.source) :
    ∃ next last first,
      advance (2 - s.worker.log.starts) t = some next ∧ next.mode = .next ∧
      Stream.advance (plan row tail) (3 * tail.length + 5) (view next) = some last ∧
      last.team.mode = .done ∧ last.team.workers.length = tail.length + 1 ∧
      last.team.workers[0]? = some first ∧
      first.log.counts = [s.worker.log.hits.head?.elim .notRun Hit.status] ∧
      first.log.finishes = first.log.counts := by
  obtain ⟨prior, stop⟩ := simulate tail history cancel compatible
  change Stream.transition (plan row tail) (view s) (.stop .cancel) = some (view t) at stop
  have before := reachable tail history prior
  obtain ⟨active, cost, next, localRun, prefixRun, workers⟩ :=
    cancel_prefix tail history cancel compatible
  obtain ⟨other, _, run, mode, _, counts, _⟩ := cancellation history cancel
  rw [localRun] at run
  cases run
  obtain ⟨start, last, stopped, finish, done⟩ := Stream.finish_stop before active .cancel
  rw [stop] at stopped
  cases stopped
  rw [cost, split_replies, prefixRun, Option.bind_some] at finish
  have headDone := Stream.advance_reached (before.next stop) prefixRun
  have rest := Stream.advance_continuation .here finish
  obtain ⟨ended, extendsLog⟩ := rest.history headDone
  obtain ⟨first, delta, found, log⟩ := extendsLog 0 next.worker (by rw [workers]; rfl)
  obtain ⟨size, all⟩ := Stream.complete ended done
  obtain ⟨_, matching, one⟩ := all first (List.mem_of_getElem? found)
  refine ⟨next, last, first, localRun, mode, finish, done, size, found, ?_, matching⟩
  simp [log, Journal.append, counts] at one ⊢
  exact one

end HoiminOracle.WorkerSettlement.Resume.Single
