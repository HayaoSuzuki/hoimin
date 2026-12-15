import HoiminOracle.WorkerSettlementTeamSteps
import HoiminOracle.WorkerSettlementLifecycle

namespace HoiminOracle.WorkerSettlement.Team

def Mode.finalizing : Mode → Bool
  | .active | .draining | .diagnostic => false
  | _ => true

def Local (session : Bool) (ws : List Worker) : Prop :=
  ∀ w ∈ ws, Path session w.phase w.log

structure Invariant (session : Bool) (jobs : Nat) (s : State) : Prop where
  size : s.workers.length = jobs
  localPaths : Local session s.workers
  gate : s.mode.finalizing = true → s.workers.all Worker.closed = true

variable {session : Bool} {jobs : Nat} {s t : State} {ws next : List Worker}

theorem update_valid {e : Input} {n : Nat} (h : Local session ws)
    (ok : update session e ws n = some next) :
    next.length = ws.length ∧ Local session next := by
  induction ws generalizing n next with
  | nil => simp [update] at ok
  | cons w rest ih =>
    have head := h w (by simp)
    have tail : Local session rest := fun x hx => h x (List.mem_cons_of_mem _ hx)
    cases n with
    | zero =>
      obtain ⟨c, ran⟩ : ∃ c, step session w.phase e = some c := by
        cases eq : step session w.phase e <;> simp [update, eq] at ok ⊢
      simp [update, ran] at ok
      subst next
      refine ⟨rfl, ?_⟩
      intro x hx
      rcases List.mem_cons.mp hx with rfl | mem
      · exact head.next ran
      · exact tail x mem
    | succ n =>
      simp only [update, Option.map_eq_some_iff] at ok
      obtain ⟨ys, ran, rfl⟩ := ok
      obtain ⟨length, paths⟩ := ih tail ran
      refine ⟨by simp [length], ?_⟩
      intro x hx
      rcases List.mem_cons.mp hx with rfl | mem
      · exact head
      · exact paths x mem

private theorem after_valid (s : State) (size : ws.length = jobs) (paths : Local session ws) :
    Invariant session jobs (afterDrain s ws) := by
  refine ⟨size, paths, ?_⟩
  by_cases closed : ws.all Worker.closed = true
  · exact fun _ => closed
  · simp [afterDrain, closed, Mode.finalizing]

private theorem withdraw_valid (s : State) (size : s.workers.length = jobs)
    (paths : Local session s.workers) : Invariant session jobs (withdraw session s) := by
  apply after_valid s (by simpa using size)
  intro w hw
  obtain ⟨x, member, rfl⟩ := List.mem_map.mp hw
  exact (paths x member).next (e := .stop) (c := stop session x.phase) rfl

private theorem normal_valid {n : Nat} {o : Outcome} (h : Invariant session jobs s)
    (ok : normal session s n o = some t) : Invariant session jobs t := by
  cases current : s.workers[n]? with
  | none => simp [normal, current] at ok
  | some w =>
    cases ran : update session (.ack o (!s.exhausted && !(s.workers.any (fun x => x.stage == 6)))) s.workers n with
    | none => simp [normal, current, ran] at ok
    | some workers =>
      simp [normal, current, ran] at ok
      subst t
      obtain ⟨size, paths⟩ := update_valid h.localPaths ran
      refine ⟨size.trans h.size, paths, ?_⟩
      by_cases closed : workers.all Worker.closed = true
      · exact fun _ => closed
      · intro final
        split at final
        · exact List.all_eq_true.mpr (by assumption)
        · contradiction

theorem preserved_step {cmd : Command} (h : Invariant session jobs s)
    (ok : transition session s cmd = some t) : Invariant session jobs t := by
  rcases s with ⟨workers, mode, exhausted, cause⟩
  cases mode <;> cases cmd <;> simp only [transition] at ok <;> try contradiction
  · exact normal_valid h ok
  · split at ok
    · cases ok
      exact ⟨h.size, h.localPaths, fun impossible => by contradiction⟩
    · cases ok
      exact withdraw_valid _ h.size h.localPaths
  · rename_i k n
    cases lookup : workers[n]? with
    | none => simp [lookup] at ok
    | some w =>
      by_cases allow : allowed w k = true
      · simp [lookup, guard, allow] at ok
        subst t
        exact h
      · simp [lookup, guard, allow] at ok
        contradiction
  · rename_i n
    by_cases head : (queue workers).head? = some n
    · cases ran : update session .drain workers n with
      | none => simp [guard, head, ran] at ok
      | some rest =>
        simp [guard, head, ran] at ok
        subst t
        obtain ⟨size, paths⟩ := update_valid h.localPaths ran
        exact after_valid _ (size.trans h.size) paths
    · simp [guard, head] at ok
      contradiction
  all_goals
    repeat' split at ok
    all_goals cases ok <;> first
      | exact ⟨h.size, h.localPaths, fun _ => h.gate rfl⟩
      | exact withdraw_valid _ h.size h.localPaths

theorem Reached.invariant (path : Reached session jobs s) : Invariant session jobs s := by
  induction path with
  | start =>
    refine ⟨List.length_replicate, ?_, fun impossible => by contradiction⟩
    intro w member
    have eq := (List.mem_replicate.mp member).2
    subst w
    exact Path.start
  | next _ ran ih => exact preserved_step ih ran

theorem Invariant.final_counts (h : Invariant session jobs s) (final : s.mode.finalizing = true)
    (w : Worker) (member : w ∈ s.workers) :
    w.log.starts = 1 ∧ w.log.finishes = w.log.counts ∧ w.log.counts.length = 1 := by
  have done := List.all_eq_true.mp (h.gate final) w member
  rw [(h.localPaths w member).invariant.2]
  cases phase : w.phase
  case' settled r => cases r
  all_goals simp [Worker.closed, phase, Phase.expected, executed] at done ⊢

theorem final_counts (path : Reached session jobs s) (final : s.mode.finalizing = true)
    (w : Worker) (member : w ∈ s.workers) :
    w.log.starts = 1 ∧ w.log.finishes = w.log.counts ∧ w.log.counts.length = 1 :=
  path.invariant.final_counts final w member

-- Team.initial starts without session lookups. No ordinary command
-- can introduce a stored result into one of those journals.
theorem Reached.fresh (path : Reached session jobs s) :
    ∀ w ∈ s.workers, w.log.hits = [] := by
  induction path with
  | start =>
    intro w mem
    have eq := (List.mem_replicate.mp mem).2
    subst w
    rfl
  | @next prev next cmd before ran ih =>
    intro v mem
    obtain ⟨i, bound, rfl⟩ := List.mem_iff_getElem.mp mem
    have size := (preserved_step before.invariant ran).size.trans before.invariant.size.symm
    have valid : i < prev.workers.length := size ▸ bound
    obtain ⟨x, hit, change⟩ := Advances.team ran i prev.workers[i] (List.getElem?_eq_getElem valid)
    have current := ih _ (List.getElem_mem valid)
    rw [List.getElem?_eq_getElem bound] at hit
    rw [Option.some.inj hit]
    rcases change with rfl | ⟨_, c, localStep, rfl⟩
    · exact current
    · simp [Journal.append, current, Lifecycle.no_new_seed localStep]

theorem local_lifecycle (path : Reached session jobs s) (w : Worker) (member : w ∈ s.workers) :
    ∃ es, Lifecycle.replay (ResultLifecycle.State.initial ⟨session, false, [.m0], []⟩) es =
      some (Lifecycle.project session w.phase w.log) :=
  by simpa [Lifecycle.setup, path.fresh w member] using
    Lifecycle.reachable (path.invariant.localPaths w member)

end HoiminOracle.WorkerSettlement.Team
