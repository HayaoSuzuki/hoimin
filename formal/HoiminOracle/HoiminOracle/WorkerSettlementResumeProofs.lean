import HoiminOracle.WorkerSettlementResume

namespace HoiminOracle.WorkerSettlement.Resume

variable {s t : State} {e : Command} {v : Verdict}

private theorem ack_path (path : Path true s.worker.phase s.worker.log)
    (ok : acknowledge s = some t) : Path true t.worker.phase t.worker.log := by
  unfold acknowledge at ok
  split at ok
  · simp only [bind, Option.bind_eq_some_iff, pure, Option.some.injEq] at ok
    obtain ⟨c, ran, rfl⟩ := ok
    exact .next path ran
  all_goals cases ok <;> exact path

theorem Reached.path (history : Reached s) : Path true s.worker.phase s.worker.log := by
  induction history with
  | start => exact .start
  | @next s t e v _ ok ih =>
    unfold transition at ok
    split at ok
    all_goals try cases ok <;> exact ih
    · split at ok
      · cases ok
        exact ih
      · cases ok
        exact .seeded _ rfl
    · simp only [Option.map_eq_some_iff, Prod.mk.injEq] at ok
      obtain ⟨_, ran, rfl, _⟩ := ok
      exact ack_path ih ran
    all_goals try cases ok <;> exact .next (e := .stop) (c := stop true s.worker.phase) ih rfl
    split at ok
    · contradiction
    · simp only [Option.map_eq_some_iff, Prod.mk.injEq] at ok
      obtain ⟨_, _, rfl, _⟩ := ok
      exact ih

theorem Reached.lifecycle (history : Reached s) :
    ∃ es, Lifecycle.replay (ResultLifecycle.State.initial (Lifecycle.setup true s.worker.log)) es =
      some (Lifecycle.project true s.worker.phase s.worker.log) :=
  Lifecycle.reachable history.path


-- Delivery failure may only reach the diagnostic, cleanup and terminal
-- states. Its journal still describes the last unacknowledged output.
inductive Recovery (delivery : Bool) : Mode → Prop
  | diagnostic : Recovery delivery .diagnostic
  | cleanup : Recovery delivery .cleanup
  | report : delivery = false → Recovery delivery .report
  | closeSession : delivery = false → Recovery delivery .closeSession
  | done : Recovery delivery .done

inductive Fits : Mode → Source → Phase → Prop
  | lookup : Fits .lookup .unknown .applying
  | miss {row} : reuse row = none → Fits .apply (.miss row) .applying
  | start {h} : Fits .output (.hit h) (.reuseStart h false)
  | finish {h} : Fits .output (.hit h) (.reuseFinish h false)
  | reused {h} : Fits .next (.hit h) (.reused h false)
  | stopStart : Fits .output (.cancelled none) .drainStart
  | stopFinish : Fits .output (.cancelled none) (.drainFinish .notRun)
  | skipped : Fits .next (.cancelled none) (.settled .notRun)
  | cancelStart {h} : Fits .output (.cancelled (some h)) (.reuseStart h true)
  | cancelFinish {h} : Fits .output (.cancelled (some h)) (.reuseFinish h true)
  | cancelled {h} : Fits .next (.cancelled (some h)) (.reused h true)
  | failStart {h} : Fits .output (.effect h) (.reuseStart h true)
  | failFinish {h} : Fits .output (.effect h) (.reuseFinish h true)
  | effect {h m} : Recovery false m → Fits m (.effect h) (.reused h true)
  | abandonStart {h m} : Recovery true m → Fits m (.delivery h) (.reuseStart h false)
  | abandonFinish {h m} : Recovery true m → Fits m (.delivery h) (.reuseFinish h false)

private theorem ack_fits (shape : Fits s.mode s.source s.worker.phase)
    (ok : acknowledge s = some t) : Fits t.mode t.source t.worker.phase := by
  rcases s with ⟨m, src, ⟨p, j⟩, l⟩
  change Fits m src p at shape
  cases shape
  case' effect r => cases r
  case' abandonStart r => cases r
  case' abandonFinish r => cases r
  all_goals try contradiction
  all_goals simp [acknowledge, step, Team.Worker.closed] at ok
  all_goals subst t; constructor
  all_goals constructor <;> rfl


private theorem lookup_phase {src p} (shape : Fits .lookup src p) : p = .applying := by
  cases shape
  · rfl
  all_goals rename_i recovery; cases recovery

private theorem nonAck_fits (shape : Fits s.mode s.source s.worker.phase)
    (other : e ≠ .ack) (ok : transition s e = some (t, v)) :
    Fits t.mode t.source t.worker.phase := by
  rcases s with ⟨m, src, ⟨p, j⟩, l⟩
  change Fits m src p at shape
  unfold transition at ok
  simp only at ok
  split at ok
  · contradiction
  · cases ok; exact shape
  · split at ok
    · rename_i miss
      cases ok
      cases lookup_phase shape
      exact .miss miss
    · cases ok
      exact .start
  · contradiction
  · cases lookup_phase shape; cases ok; exact .stopStart
  · cases shape <;> cases ok <;> constructor
  · cases shape <;> cases ok <;> constructor
  · cases shape <;> cases ok <;> constructor <;> exact .diagnostic
  · split at ok
    · contradiction
    · simp only [Option.map_eq_some_iff, Prod.mk.injEq] at ok
      obtain ⟨_, _, rfl, _⟩ := ok
      exact shape
  · contradiction

theorem Reached.fits (history : Reached s) : Fits s.mode s.source s.worker.phase := by
  induction history with
  | start => exact .lookup
  | @next s t e v _ ok ih =>
    by_cases ack : e = .ack
    · subst e
      simp only [transition, Option.map_eq_some_iff, Prod.mk.injEq] at ok
      obtain ⟨_, ran, rfl, _⟩ := ok
      exact ack_fits ih ran
    · exact nonAck_fits ih ack ok


def Source.hits : Source → List Hit
  | .unknown | .miss _ | .cancelled none => []
  | .hit h | .cancelled (some h) | .effect h | .delivery h => [h]

def committed (m : Mode) (src : Source) : List ResultLifecycle.Status :=
  match src with
  | .hit h | .cancelled (some h) => if m == .next then [h.status] else []
  | .cancelled none => if m == .next then [.notRun] else []
  | .effect h => if m == .output then [] else [h.status]
  | _ => []

theorem Reached.accounting (history : Reached s) :
    s.worker.log.hits = s.source.hits ∧
    s.worker.log.executions = [] ∧ s.worker.log.saves = [] ∧
    s.worker.log.counts = committed s.mode s.source ∧
    s.worker.log.finishes = s.worker.log.counts := by
  rw [history.path.invariant.2]
  have shape := history.fits
  generalize s.mode = m, s.source = src, s.worker.phase = p at shape ⊢
  cases shape
  case' effect r => cases r
  all_goals exact ⟨rfl, rfl, rfl, rfl, rfl⟩

theorem late_reply (ok : transition s .late = some (t, v)) :
    t = { s with lateChecked := true } ∧ s.lateChecked = false ∧
      ((s.source.late = some true ∧ v = .retired) ∨
       (s.source.late = some false ∧ v = .duplicate)) := by
  simp only [transition] at ok
  split at ok
  · contradiction
  · simp only [Option.map_eq_some_iff, Prod.mk.injEq] at ok
    obtain ⟨retired, src, rfl, rfl⟩ := ok
    cases retired <;> simp_all


def advance : Nat → State → Option State
  | 0, s => some s
  | n+1, s => (transition s .ack).bind fun pair => advance n pair.1

-- With successful replies, an ordinary failure replaces the pending
-- outputs before four finalization requests. I/O failure skips both
-- replacement and final report/session requests.
theorem recovery (history : Reached s) (delivery : Bool)
    (failed : transition s (.fail delivery) = some (t, v)) :
    ∃ h last, s.source = .hit h ∧ v = .accepted ∧
      advance (if delivery then 2 else 6 - s.worker.log.starts) t = some last ∧
      last.mode = .done ∧ transition last .ack = none ∧
      last.worker.log.counts = (if delivery then [] else [h.status]) ∧
      last.worker.log.finishes = last.worker.log.counts := by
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
  all_goals cases delivery <;> cases failed
  all_goals exact ⟨_, _, rfl, rfl, rfl, rfl, rfl, rfl, rfl⟩

theorem cancellation (history : Reached s)
    (cancel : transition s .cancel = some (t, v)) :
    ∃ last, v = .accepted ∧
      advance (2 - s.worker.log.starts) t = some last ∧ last.mode = .next ∧
      last.worker.log.hits = s.worker.log.hits ∧
      last.worker.log.counts = [s.worker.log.hits.head?.elim .notRun Hit.status] ∧
      last.worker.log.finishes = last.worker.log.counts := by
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
  all_goals exact ⟨_, rfl, rfl, rfl, rfl, rfl, rfl⟩

private theorem ack_flags (ok : acknowledge s = some t) :
    t.source = s.source ∧ t.lateChecked = s.lateChecked := by
  unfold acknowledge at ok
  split at ok
  · simp only [bind, Option.bind_eq_some_iff, pure, Option.some.injEq] at ok
    obtain ⟨_, _, rfl⟩ := ok
    exact ⟨rfl, rfl⟩
  all_goals cases ok <;> exact ⟨rfl, rfl⟩

-- Only an interruption can supply an obsolete callback. Once observed,
-- it can never be observed again, including after finalization.
theorem Reached.late_origin (history : Reached s) (late : s.lateChecked = true) :
    s.source.late ≠ none ∧ transition s .late = none := by
  refine ⟨?_, by simp [transition, late]⟩
  induction history with
  | start => contradiction
  | @next s t e v before ok ih =>
    have unclaimed : s.mode = .lookup → s.source.late = none := by
      have shape := before.fits
      generalize s.mode = m, s.source = src, s.worker.phase = p at shape ⊢
      intro pending
      subst m
      cases shape
      · rfl
      all_goals rename_i recovery; cases recovery
    unfold transition at ok
    split at ok
    · contradiction
    · cases ok; exact ih late
    · have impossible := ih (by
        split at ok <;> cases ok <;> exact late)
      exact False.elim (impossible (unclaimed (by assumption)))
    · simp only [Option.map_eq_some_iff, Prod.mk.injEq] at ok
      obtain ⟨_, ran, rfl, _⟩ := ok
      obtain ⟨same, flag⟩ := ack_flags ran
      rw [same]
      exact ih (flag.symm.trans late)
    all_goals try cases ok <;> simp [replaceOutput, Source.late]
    split at ok
    · contradiction
    · simp only [Option.map_eq_some_iff, Prod.mk.injEq] at ok
      obtain ⟨_, found, rfl, _⟩ := ok
      simp [found]

theorem late_stays (late : s.lateChecked = true)
    (ok : transition s e = some (t, v)) : t.lateChecked = true := by
  unfold transition at ok
  split at ok
  all_goals try cases ok <;> exact late
  · split at ok <;> cases ok <;> exact late
  · simp only [Option.map_eq_some_iff, Prod.mk.injEq] at ok
    obtain ⟨_, ran, rfl, _⟩ := ok
    exact (ack_flags ran).2.trans late
  · simp [late] at ok

end HoiminOracle.WorkerSettlement.Resume
