import HoiminOracle.WorkerSettlementStream
import HoiminOracle.WorkerSettlementTeamProofs

namespace HoiminOracle.WorkerSettlement.Stream

def OpenCursor (s : Team.State) : Prop :=
  s.exhausted = false ∧ s.mode ∈ [.active, .draining, .diagnostic, .eof]

structure Accounting (p : Plan) (s : State) : Prop where
  journals : Team.Invariant p.session s.team.workers.length s.team
  bound : s.team.workers.length ≤ p.total
  unread : s.team.workers.length < p.total → OpenCursor s.team

variable {p : Plan} {s t : State} {i id : Nat} {o : Outcome}

private theorem extend {ws : List Team.Worker} {w : Team.Worker}
    (localPaths : Team.Local p.session ws) (fresh : Path p.session w.phase w.log) :
    Team.Local p.session (ws ++ [w]) := by
  intro x member
  rcases List.mem_append.mp member with old | new
  · exact localPaths x old
  · simp at new
    subst x
    exact fresh

private theorem resumed (s : State) (slots : List Slot) (ws : List Team.Worker) (eof : Bool)
    (paths : Team.Local p.session ws) (bound : ws.length ≤ p.total)
    (unread : ws.length < p.total → eof = false) : Accounting p (resume s slots ws eof) := by
  refine ⟨⟨rfl, paths, ?_⟩, bound, ?_⟩
  · simp only [resume]
    split
    · rename_i complete
      exact fun _ => (Bool.and_eq_true_iff.mp complete).2
    · intro h
      contradiction
  · intro more
    simp [resume, OpenCursor, unread more]

theorem cached_iff (p : Plan) (id : Nat) (hit : Hit) :
    p.cached id = some hit ↔
      p.session = true ∧ p.admitted id = true ∧ p.stored[id]?.join = some hit.status := by
  unfold Plan.cached
  split <;> simp_all [Plan.lookup, reuse_iff] <;> grind

theorem fresh_path (p : Plan) (id : Nat) :
    Path p.session (p.fresh id).phase (p.fresh id).log := by
  unfold Plan.fresh
  split
  · exact Path.start
  · exact Path.start.next (e := .stop) (c := { phase := .drainStart }) rfl

private theorem load_valid (h : Accounting p s) (i : Nat) : Accounting p (load p s i) := by
  unfold load
  dsimp only
  split
  · apply resumed
    · exact extend (p := p) h.journals.localPaths (fresh_path p _)
    · simp only [List.length_append, List.length_cons, List.length_nil]
      omega
    · exact fun _ => rfl
  · exact resumed s _ _ _ h.journals.localPaths h.bound (by intro; contradiction)

private theorem work_valid (h : Accounting p s) (ok : work p s i id o = some t) :
    Accounting p t := by
  cases ran : Team.update p.session (.ack o false) s.team.workers id with
  | none => simp [work, ran] at ok
  | some ws =>
    cases found : ws[id]? with
    | none => simp [work, ran, found] at ok
    | some w =>
      obtain ⟨size, paths⟩ := Team.update_valid h.journals.localPaths ran
      simp [work, ran, found] at ok
      subst t
      apply resumed _ _ _ _ paths
      · exact size ▸ h.bound
      · exact fun more => (h.unread (size ▸ more)).1

private theorem resolve_valid (h : Accounting p s) (ok : resolve p s i id = some t) :
    Accounting p t := by
  unfold resolve at ok
  dsimp only at ok
  split at ok
  · cases ok
    exact ⟨h.journals, h.bound, h.unread⟩
  · rename_i hit cached
    split at ok
    · cases ok
      apply resumed
      · intro w member
        obtain ⟨k, found⟩ := List.mem_iff_getElem?.mp member
        rw [List.getElem?_set] at found
        split at found
        · split at found <;> cases found
          exact Path.seeded hit ((cached_iff p id hit).mp cached).1
        · exact h.journals.localPaths w (List.mem_of_getElem? found)
      · simpa using h.bound
      · exact fun more => (h.unread (by simpa using more)).1
    · contradiction

private theorem reply_valid (h : Accounting p s) (ok : reply p s i o = some t) :
    Accounting p t := by
  unfold reply at ok
  split at ok
  · cases ok
    exact load_valid h i
  · exact resolve_valid h ok
  · exact work_valid h ok
  · contradiction

private theorem after_open (s : Team.State) (eof : s.exhausted = false) (ws : List Team.Worker) :
    OpenCursor (Team.afterDrain s ws) := by
  unfold OpenCursor Team.afterDrain
  simp only [eof]
  split <;> simp

private theorem cursor_step {a b : Team.State} {cmd : Team.Command}
    (openRead : OpenCursor a) (enabled : a.mode ≠ .eof)
    (noAck : ∀ n r, cmd ≠ .ack n r)
    (ok : Team.transition p.session a cmd = some b) : OpenCursor b := by
  obtain ⟨eof, mode⟩ := openRead
  simp only [List.mem_cons, List.not_mem_nil, or_false] at mode
  rcases mode with active | draining | diagnostic | endRead
  · cases cmd <;> simp only [Team.transition, active] at ok <;> try contradiction
    · exact False.elim (noAck _ _ rfl)
    · split at ok
      · cases ok
        exact ⟨eof, by simp⟩
      · cases ok
        exact after_open _ eof _
    · simp only [bind, Option.bind_eq_some_iff] at ok
      obtain ⟨_, _, _, _, eq⟩ := ok
      cases eq
      exact ⟨eof, by simp [active]⟩
  · cases cmd <;> simp only [Team.transition, draining] at ok <;> try contradiction
    simp only [bind, Option.bind_eq_some_iff] at ok
    obtain ⟨_, _, _, _, eq⟩ := ok
    cases eq
    exact after_open _ eof _
  · cases cmd <;> simp only [Team.transition, diagnostic] at ok <;> try contradiction
    cases ok
    exact after_open _ eof _
  · contradiction

private theorem delegated_valid {cmd : Team.Command} (h : Accounting p s)
    (enabled : s.team.mode = .eof → p.total ≤ s.team.workers.length)
    (noAck : ∀ n r, cmd ≠ .ack n r)
    (ok : delegated p s cmd = some t) : Accounting p t := by
  cases ran : Team.transition p.session s.team cmd with
  | none => simp [delegated, ran] at ok
  | some next =>
    simp [delegated, ran] at ok
    subst t
    have inv := Team.preserved_step h.journals ran
    refine ⟨?_, inv.size ▸ h.bound, ?_⟩
    · change Team.Invariant p.session next.workers.length next
      rw [inv.size]
      exact inv
    · intro more
      have lt : s.team.workers.length < p.total := inv.size ▸ more
      exact cursor_step (p := p) (h.unread lt)
        (fun eof => Nat.not_le.mpr lt (enabled eof)) noAck ran

private theorem follow_valid (h : Accounting p s) (ok : follow p s = some t) : Accounting p t := by
  unfold follow at ok
  dsimp only at ok
  split at ok
  · rename_i more
    simp at more
    cases ok
    refine ⟨⟨rfl, extend (p := p) h.journals.localPaths ?_, fun impossible => by contradiction⟩,
      ?_, ?_⟩
    · exact Path.start.next (e := .stop) (c := { phase := .drainStart }) rfl
    · simpa using Nat.succ_le_of_lt more.2
    · intro _
      exact ⟨(h.unread more.2).1, by simp⟩
  · rename_i noRead
    have enabled : s.team.mode = .eof → p.total ≤ s.team.workers.length := by
      simpa using noRead
    split at ok
    · cases head : (Team.queue s.team.workers).head? with
      | none => simp [head] at ok
      | some n =>
        exact delegated_valid (cmd := .drain n) h enabled (by simp) (by simpa [head] using ok)
    · exact delegated_valid h enabled (by simp) ok

theorem Reached.accounting (path : Reached p s) : Accounting p s := by
  induction path with
  | start =>
    refine ⟨⟨rfl, by simp [initial, Team.Local], by simp [initial]⟩, Nat.zero_le _, ?_⟩
    change 0 < p.total → _
    intro nonempty
    simp [initial, OpenCursor, Nat.ne_of_gt nonempty]
  | @next prev next cmd _ ok ih =>
    cases cmd <;> simp only [transition] at ok
    · split at ok
      · exact reply_valid ih ok
      · contradiction
    · split at ok
      · rename_i active
        exact delegated_valid ih (by simp_all) (by simp) ok
      · contradiction
    · exact follow_valid ih ok

theorem complete (path : Reached p s) (done : s.team.mode = .done) :
    s.team.workers.length = p.total ∧
    ∀ w ∈ s.team.workers, w.log.starts = 1 ∧ w.log.finishes = w.log.counts ∧
      w.log.counts.length = 1 := by
  have h := path.accounting
  refine ⟨Nat.le_antisymm h.bound (Nat.le_of_not_lt ?_), h.journals.final_counts (by rw [done]; rfl)⟩
  intro lt
  have openRead := h.unread lt
  simp [OpenCursor, done] at openRead

end HoiminOracle.WorkerSettlement.Stream
