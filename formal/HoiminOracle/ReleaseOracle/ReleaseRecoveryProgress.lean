import ReleaseOracle.ReleaseRecoveryRetry

namespace ReleaseOracle.ReleaseArtifactHandoff.RecoveryTrace
open AssemblyRecovery

-- Count state changes, not clock ticks. A collision leaves up to four
-- removals and a final report. Installation costs one additional change.
private def work (phase : Phase) (stage : Stage) : Nat :=
  match phase with
  | .cleaning _ => 1 + removalSteps stage
  | .preparing _ => 6 + match stage with
    | .empty => 4 | .marked => 3 | .partialCopy => 2 | .checksumDraft => 1 | _ => 0
  -- Reservation, four preparation steps, installation, four removals, report.
  | .reclaiming _ => 11 + removalSteps stage
  | _ => 0

-- Once the parent is held a busy draft can become free only once, and
-- the missing destination can become occupied only once.
def leaseRank (s : Frame) : Nat :=
  work s.phase s.stage + (if s.busy then 1 else 0) + (if s.output == .absent then 1 else 0)

theorem leaseRank_bound (s : Frame) : leaseRank s ≤ 17 := by
  have h : work s.phase s.stage ≤ 15 := by
    cases s.phase <;> simp [work] <;> cases s.stage <;> simp [removalSteps]
  unfold leaseRank
  split <;> split <;> omega

private theorem preparation_decreases (stage : Stage) (w : Writer)
    (changed : prepareOne stage ≠ stage) :
    work (.preparing w) (prepareOne stage) < work (.preparing w) stage := by
  cases stage <;> simp_all [prepareOne, work]

private theorem removal_decreases (stage : Stage) (changed : reclaimOne stage ≠ stage) :
    removalSteps (reclaimOne stage) < removalSteps stage := by
  cases stage <;> first | exact (changed rfl).elim | decide

theorem leaseRank_decreases (s : Frame) (e : Event)
    (held : s.phase.owner ≠ none) (retained : (step s e).phase.owner ≠ none)
    (changed : step s e ≠ s) : leaseRank (step s e) < leaseRank s := by
  cases e <;> simp only [step] at *
  case acquire => simp [held] at changed
  case foreignStage =>
    split at changed
    · simp_all [Phase.owner]
    · contradiction
  case toggleBusy =>
    cases h : s.busy <;> simp [held, h, leaseRank] at *
  case occupy =>
    split at changed
    · simp_all [leaseRank]
    · contradiction
  case reserve =>
    split at changed <;> try contradiction
    split at changed <;> try contradiction
    simp_all [leaseRank, work, removalSteps]
  case prepare =>
    split at changed <;> try contradiction
    rename_i w hp
    have diff : prepareOne s.stage ≠ s.stage := by
      intro same
      exact changed (by rw [same])
    simp only [leaseRank, hp, Nat.add_lt_add_iff_right]
    exact preparation_decreases _ _ diff
  case install =>
    split at changed <;> try contradiction
    split at changed <;> try contradiction
    cases out : s.output <;> simp_all [leaseRank, work, removalSteps, offerPublication] <;> omega
  case reclaim =>
    split at changed <;> try contradiction
    all_goals
      split at changed <;> try contradiction
      have diff : reclaimOne s.stage ≠ s.stage := by
        intro same
        exact changed (by rw [same])
      simp_all [leaseRank, work, removal_decreases _ diff]
  case fail | finish | reject | refuse | interrupt | stutter =>
    repeat' first | contradiction | split at changed
    all_goals simp_all [Phase.owner]

-- A run may contain arbitrarily long finite stretches of stuttering.
def Transition (s t : Frame) : Prop := ∃ e, t = step s e

def KeepsChanging (path : Nat → Frame) : Prop :=
  ∀ i, ∃ j ≥ i, path (j + 1) ≠ path j

def changes (path : Nat → Frame) : Nat → Nat
  | 0 => 0
  | i + 1 => changes path i + if path (i + 1) == path i then 0 else 1

private theorem changes_mono (path : Nat → Frame) {i j : Nat} (le : i ≤ j) :
    changes path i ≤ changes path j := by
  induction le with
  | refl => exact Nat.le_refl _
  | step _ ih => rw [changes]; omega

private theorem enough_changes (path : Nat → Frame) (live : KeepsChanging path)
    (start count : Nat) : ∃ j ≥ start, changes path start + count ≤ changes path j := by
  induction count with
  | zero => exact ⟨start, Nat.le_refl _, Nat.le_refl _⟩
  | succ count ih =>
    obtain ⟨i, hi, hcount⟩ := ih
    obtain ⟨j, hj, changed⟩ := live i
    have mono := changes_mono path hj
    refine ⟨j + 1, by omega, ?_⟩
    rw [changes, ite_eq_right (by simpa using changed : ¬ (path (j + 1) == path j) = true)]
    omega

-- The endpoint may be reached sooner. Until then each real change
-- consumes one or more units, even if other steps do nothing.
private theorem progress (path : Nat → Frame) (start stop : Nat) (le : start ≤ stop)
    (goal : Frame → Prop) (rank : Frame → Nat)
    (positive : ∀ s, ¬ goal s → 0 < rank s)
    (drops : ∀ i ≥ start, i < stop → ¬ goal (path i) → ¬ goal (path (i + 1)) →
      path (i + 1) ≠ path i → rank (path (i + 1)) < rank (path i)) :
    (∃ j, start ≤ j ∧ j ≤ stop ∧ goal (path j) ∧
      changes path j ≤ changes path start + rank (path start)) ∨
    (¬ goal (path stop) ∧ changes path stop + rank (path stop) ≤
      changes path start + rank (path start)) := by
  induction le with
  | refl =>
    by_cases done : goal (path start)
    · exact .inl ⟨start, by omega, by omega, done, by omega⟩
    · exact .inr ⟨done, by omega⟩
  | @step i le ih =>
    rcases ih (fun k hk lt => drops k hk (Nat.lt_succ_of_lt lt)) with
      ⟨j, first, last, done, cost⟩ | ⟨pending, cost⟩
    · exact .inl ⟨j, first, by omega, done, cost⟩
    by_cases done : goal (path (i + 1))
    · have pos := positive _ pending
      refine .inl ⟨i + 1, Nat.le.step le, Nat.le_refl _, done, ?_⟩
      rw [changes]
      split <;> omega
    refine .inr ⟨done, ?_⟩
    rw [changes]
    by_cases same : path (i + 1) = path i
    · simpa [same] using cost
    have less : rank (path i.succ) < rank (path i) :=
      drops i le (Nat.lt_succ_self _) pending done same
    split <;> omega

-- The finite guarantee makes no assumption about the run outside [start, stop].
def ReachesWithin17 (path : Nat → Frame) (start stop : Nat) (goal : Frame → Prop) : Prop :=
  ∃ j, start ≤ j ∧ j ≤ stop ∧ goal (path j) ∧ changes path j ≤ changes path start + 17

private theorem reaches_by_bound (path : Nat → Frame) (start stop : Nat) (le : start ≤ stop)
    (enough : changes path start + 17 ≤ changes path stop)
    (goal : Frame → Prop) (rank : Frame → Nat) (bound : rank (path start) ≤ 17)
    (positive : ∀ s, ¬ goal s → 0 < rank s)
    (drops : ∀ i ≥ start, i < stop → ¬ goal (path i) → ¬ goal (path (i + 1)) →
      path (i + 1) ≠ path i → rank (path (i + 1)) < rank (path i)) :
    ReachesWithin17 path start stop goal := by
  rcases progress path start stop le goal rank positive drops with
    ⟨j, first, last, done, cost⟩ | ⟨pending, cost⟩
  · exact ⟨j, first, last, done, by omega⟩
  · have pos := positive _ pending
    omega

theorem releases_parent (path : Nat → Frame) (start stop : Nat) (le : start ≤ stop)
    (run : ∀ i ≥ start, i < stop → Transition (path i) (path (i + 1)))
    (enough : changes path start + 17 ≤ changes path stop) :
    ReachesWithin17 path start stop (fun s => s.phase.owner = none) := by
  apply reaches_by_bound path start stop le enough _ leaseRank (leaseRank_bound _)
  · intro s held
    cases h : s.phase <;> simp [h, Phase.owner, leaseRank, work] at * <;> omega
  · intro i first last held retained changed
    obtain ⟨e, edge⟩ := run i first last
    rw [edge] at retained changed ⊢
    exact leaseRank_decreases _ e held retained changed

theorem eventually_releases_parent (path : Nat → Frame) (start : Nat)
    (run : ∀ i ≥ start, Transition (path i) (path (i + 1))) (live : KeepsChanging path) :
    ∃ j ≥ start, (path j).phase.owner = none := by
  obtain ⟨stop, le, enough⟩ := enough_changes path live start 17
  obtain ⟨j, first, _, done, _⟩ :=
    releases_parent path start stop le (fun i h _ => run i h) enough
  exact ⟨j, first, done⟩

def Reported (s : Frame) : Prop :=
  s.phase = .published ∨ s.phase = .destinationExists

-- The destination can still be occupied by a competitor. Only interruption,
-- cleanup failure, a busy draft and an unknown stage are excluded here.
def Uninterrupted (s t : Frame) : Prop :=
  s.busy = false ∧ t.busy = false ∧ s.stage ≠ .foreign ∧ t.stage ≠ .foreign ∧
    ∃ e, e ≠ .interrupt ∧ e ≠ .fail ∧ t = step s e

-- A free parent adds one acquisition to the maximum remaining work.
def reportRank (s : Frame) : Nat :=
  if s.phase.owner = none then 16 + (if s.output == .absent then 1 else 0)
  else leaseRank s

private theorem retains_until_report (s : Frame) (e : Event) (held : s.phase.owner ≠ none)
    (available : s.busy = false) (known : s.stage ≠ .foreign)
    (continues : e ≠ .interrupt) (noFailure : e ≠ .fail) (pending : ¬ Reported (step s e)) :
    (step s e).phase.owner ≠ none := by
  cases e <;> try contradiction
  all_goals
    simp only [step]
    repeat' first | exact held | split
    all_goals simp_all [step, Phase.owner, Reported]

private theorem before_acquisition (s : Frame) (e : Event) (free : s.phase.owner = none)
    (available : s.busy = false) (stillAvailable : (step s e).busy = false)
    (known : (step s e).stage ≠ .foreign) (changed : step s e ≠ s) :
    reportRank (step s e) < reportRank s := by
  cases e <;> simp only [step] at *
  case acquire =>
    have cost : removalSteps s.stage ≤ 4 := by cases s.stage <;> decide
    simp [reportRank, free]
    simp [Phase.owner, work, leaseRank, available]
    omega
  case occupy =>
    split at changed
    · simp_all [reportRank]
    · contradiction
  all_goals
    repeat' first | contradiction | split at changed
    all_goals simp_all [Phase.owner]

theorem reports_output (path : Nat → Frame) (start stop : Nat) (le : start ≤ stop)
    (stable : ∀ i ≥ start, i < stop → Uninterrupted (path i) (path (i + 1)))
    (enough : changes path start + 17 ≤ changes path stop) :
    ReachesWithin17 path start stop Reported := by
  apply reaches_by_bound path start stop le enough Reported reportRank
  · unfold reportRank
    split
    · split <;> decide
    · exact leaseRank_bound _
  · intro s _
    cases hp : s.phase <;> simp [reportRank, hp, Phase.owner, leaseRank, work] <;> omega
  intro i first last _ pending changed
  obtain ⟨available, stillAvailable, known, stillKnown, e, continues, noFailure, edge⟩ :=
    stable i first last
  rw [edge] at stillAvailable stillKnown pending changed ⊢
  by_cases free : (path i).phase.owner = none
  · exact before_acquisition _ _ free available stillAvailable stillKnown changed
  have held := retains_until_report _ e free available known continues noFailure pending
  simpa [reportRank, held, free] using leaseRank_decreases _ e free held changed

theorem eventually_reports_output (path : Nat → Frame) (start : Nat)
    (stable : ∀ i ≥ start, Uninterrupted (path i) (path (i + 1))) (live : KeepsChanging path) :
    ∃ j ≥ start, Reported (path j) := by
  obtain ⟨stop, le, enough⟩ := enough_changes path live start 17
  obtain ⟨j, first, _, done, _⟩ :=
    reports_output path start stop le (fun i h _ => stable i h) enough
  exact ⟨j, first, done⟩

-- Stuttering is legal even when work remains. This run acquires the
-- parent once and never releases it.
def stalled : Nat → Frame
  | 0 => {}
  | _ + 1 => { phase := .reclaiming .a }

theorem stalled_holds_forever :
    stalled 0 = {} ∧ (∀ i, Uninterrupted (stalled i) (stalled (i + 1))) ∧
      (∀ i ≥ 1, (stalled i).phase.owner = some .a) ∧ ¬ KeepsChanging stalled := by
  refine ⟨rfl, ?_, ?_, ?_⟩
  · intro i
    cases i with
    | zero => exact ⟨rfl, rfl, by decide, by decide, .acquire .a, by decide, by decide, rfl⟩
    | succ =>
      exact ⟨rfl, rfl, by simp [stalled], by simp [stalled], .stutter, by decide, by decide, rfl⟩
  · intro i h
    cases i <;> first | rfl | omega
  · intro live
    obtain ⟨i, h, changed⟩ := live 1
    cases i <;> first | exact changed rfl | omega

-- Infinitely many changes and repeated releases alone do not guarantee
-- publication. The writer can exit immediately after each acquisition.
def restarting (i : Nat) : Frame :=
  if i % 2 = 0 then {} else { phase := .reclaiming .a }

theorem interruptions_can_prevent_reporting :
    restarting 0 = {} ∧ (∀ i, Transition (restarting i) (restarting (i + 1))) ∧
      KeepsChanging restarting ∧ (∀ i, ¬ Reported (restarting i)) := by
  have edge (i : Nat) : Transition (restarting i) (restarting (i + 1)) ∧
      restarting (i + 1) ≠ restarting i := by
    unfold restarting
    split <;> split <;> try omega
    · exact ⟨⟨.acquire .a, rfl⟩, by decide⟩
    · exact ⟨⟨.interrupt, rfl⟩, by decide⟩
  refine ⟨rfl, fun i => (edge i).1, fun i => ⟨i, Nat.le_refl _, (edge i).2⟩, ?_⟩
  intro i
  unfold restarting
  split <;> simp [Reported]

-- Both paths start with the checksum abandoned by A. B reclaims it,
-- prepares a new draft, loses the rename and removes its private copy.
private def abandoned : Frame :=
  [.acquire .a, .reserve, .prepare, .prepare, .prepare, .interrupt].foldl step ({} : Frame)

private def collision : List Event :=
  [.reclaim, .reclaim, .reclaim, .reclaim, .reserve,
   .prepare, .prepare, .prepare, .prepare, .occupy, .install,
   .reclaim, .reclaim, .reclaim, .reclaim, .finish]

-- Every proper prefix still has work to do. execute also checks that
-- no operation in the witness is disabled or a stutter.
theorem release_bound_attained :
    let held := step (step abandoned .toggleBusy) (.acquire .b)
    let actions := Event.toggleBusy :: collision
    actions.length = 17 ∧
    (∀ i : Fin 17, ((actions.take i.val).foldl step held).phase.owner = some .b) ∧
    execute held actions = some { phase := .destinationExists, output := .contender } := by
  decide

theorem report_bound_attained :
    let actions := Event.acquire .b :: collision
    let path := fun n => (actions.take n).foldl step abandoned
    actions.length = 17 ∧
    (∀ i : Fin 17, Uninterrupted (path i.val) (path (i.val + 1)) ∧
      ¬ Reported (path i.val)) ∧
    execute abandoned actions = some { phase := .destinationExists, output := .contender } := by
  intro actions path
  refine ⟨rfl, ?_, by unfold actions; decide⟩
  intro i
  unfold Reported
  refine ⟨⟨?_, ?_, ?_, ?_, actions[i.val]?.getD .stutter, ?_, ?_, ?_⟩, ?_⟩
  all_goals
    revert i
    dsimp only [path, actions]
    decide

end ReleaseOracle.ReleaseArtifactHandoff.RecoveryTrace
