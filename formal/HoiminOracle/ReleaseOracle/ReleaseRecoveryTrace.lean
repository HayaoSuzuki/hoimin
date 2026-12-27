import ReleaseOracle.ReleaseArtifactHandoffModel

namespace ReleaseOracle.ReleaseArtifactHandoff.RecoveryTrace
open AssemblyRecovery

inductive Writer | a | b
  deriving DecidableEq, Repr

inductive Phase
  | idle | reclaiming (writer : Writer) | preparing (writer : Writer) | cleaning (writer : Writer)
  | cleanupFailed | recoveryFailed | draftLocked | foreignStage | destinationExists | published
  deriving DecidableEq, Repr

def Phase.owner : Phase → Option Writer
  | .reclaiming w | .preparing w | .cleaning w => some w
  | _ => none

structure Frame where
  phase : Phase := .idle
  stage : Stage := .absent
  output : Output := .absent
  busy : Bool := false
  deriving DecidableEq, Repr

-- The writer is chosen on acquisition. Subsequent operations belong to
-- that lease holder. Disabled events stutter, as allowed by Quint's step.
inductive Event
  | acquire (writer : Writer) | toggleBusy | foreignStage | reclaim | reserve
  | prepare | occupy | install | interrupt | fail | finish | reject | refuse | stutter
  deriving DecidableEq, Repr

def reclaimOne : Stage → Stage
  | .ready | .checksumDraft => .partialCopy
  | .partialCopy => .marked
  | .marked => .empty
  | .empty => .absent
  | other => other

def prepareOne : Stage → Stage
  | .empty => .marked
  | .marked => .partialCopy
  | .partialCopy => .checksumDraft
  | .checksumDraft => .ready
  | other => other

def step (s : Frame) : Event → Frame
  | .acquire w =>
    if s.phase.owner.isNone then { s with phase := .reclaiming w } else s
  | .toggleBusy =>
    if s.busy || (s.phase.owner.isNone && [.partialCopy, .checksumDraft, .ready].contains s.stage)
    then { s with busy := !s.busy } else s
  | .foreignStage =>
    if s.phase == .idle && s.stage == .absent then { s with stage := .foreign } else s
  | .occupy =>
    if s.output == .absent then { s with output := .contender } else s
  | .interrupt =>
    if s.phase.owner.isSome then { s with phase := .idle } else s
  | .reserve =>
    match s.phase with
    | .reclaiming w =>
      if s.stage == .absent && s.output == .absent then
        { s with phase := .preparing w, stage := .empty } else s
    | _ => s
  | .prepare =>
    match s.phase with
    | .preparing _ => { s with stage := prepareOne s.stage }
    | _ => s
  | .install =>
    match s.phase with
    | .preparing w =>
      if s.stage == .ready then
        { s with
          phase := .cleaning w
          output := offerPublication s.output
          stage := if s.output == .absent then .marked else .ready }
      else s
    | _ => s
  | .reclaim =>
    match s.phase with
    | .cleaning _ | .reclaiming _ =>
      if s.busy then s else { s with stage := reclaimOne s.stage }
    | _ => s
  | .fail =>
    if s.busy || s.stage == .absent || s.stage == .foreign then s
    else match s.phase with
      | .cleaning _ => { s with phase := .cleanupFailed }
      | .reclaiming _ => { s with phase := .recoveryFailed }
      | _ => s
  | .finish =>
    match s.phase with
    | .cleaning _ =>
      if s.stage == .absent then
        { s with phase := if s.output == .installed then .published else .destinationExists }
      else s
    | _ => s
  | .reject =>
    match s.phase with
    | .reclaiming _ =>
      if s.stage == .absent && s.output != .absent then { s with phase := .destinationExists }
      else s
    | _ => s
  | .refuse =>
    match s.phase with
    | .reclaiming _ =>
      if s.stage == .foreign then { s with phase := .foreignStage }
      else if s.busy then { s with phase := .draftLocked }
      else s
    | _ => s
  | .stutter => s

def events : List Event :=
  [.acquire .a, .acquire .b, .toggleBusy, .foreignStage, .reclaim, .reserve, .prepare,
   .occupy, .install, .interrupt, .fail, .finish, .reject, .refuse, .stutter]

theorem events_complete (event : Event) : event ∈ events := by
  cases event <;> simp [events]
  next w => cases w <;> simp

-- The preparation and cleanup clauses make the terminal conditions inductive.
-- Installation can leave a Ready draft only when another writer won.
def Safe (s : Frame) : Prop :=
  (s.busy = true → s.stage ∈ [Stage.partialCopy, .checksumDraft, .ready]) ∧
  match s.phase with
  | .idle | .reclaiming _ => True
  | .preparing _ => s.busy = false ∧ s.output ≠ .installed
  | .cleaning _ => s.output ≠ .absent ∧
      (s.output = .installed → s.stage ∈ [Stage.marked, .empty, .absent])
  | .cleanupFailed => s.output ≠ .absent ∧ s.stage ≠ .absent ∧ s.stage ≠ .foreign ∧
      (s.output = .installed → s.stage ∈ [Stage.marked, .empty])
  | .recoveryFailed => s.stage ≠ .absent ∧ s.stage ≠ .foreign
  | .draftLocked => s.stage ∈ [Stage.partialCopy, .checksumDraft, .ready]
  | .foreignStage => s.stage = .foreign
  | .destinationExists => s.output ≠ .absent ∧ s.stage = .absent
  | .published => s.output = .installed ∧ s.stage = .absent

theorem step_safe (s : Frame) (event : Event) (h : Safe s) : Safe (step s event) := by
  cases event <;> simp only [step]
  case stutter => exact h
  case acquire | interrupt =>
    split
    · exact ⟨h.1, trivial⟩
    · exact h
  case toggleBusy =>
    split
    · cases hp : s.phase <;> cases hb : s.busy <;> simp_all [Phase.owner, Safe]
    · exact h
  case occupy =>
    split
    · refine ⟨h.1, ?_⟩
      cases hp : s.phase <;> simp_all [Safe]
    · exact h
  case install =>
    split <;> try exact h
    split
    · cases ho : s.output <;> simp_all [Safe, offerPublication]
    · exact h
  case reclaim =>
    split <;> try exact h
    all_goals
      split
      · exact h
      · cases hs : s.stage <;> simp_all [Safe, reclaimOne]
  case foreignStage | prepare | reserve | fail | finish | reject | refuse =>
    repeat' first | exact h | split
    all_goals simp_all [Safe]

theorem history_safe (history : List Event) : Safe (history.foldl step {}) := by
  suffices ∀ s : Frame, Safe s → Safe (history.foldl step s) from this {} (by simp [Safe])
  induction history with
  | nil => exact fun _ h => h
  | cons event rest ih => exact fun s h => ih _ (step_safe s event h)

theorem cannot_reject_before_recovery (s : Frame) (present : s.stage ≠ .absent) :
    step s .reject = s := by
  cases h : s.phase <;> simp [step, h, present]

theorem occupied_output_is_stable (s : Frame) (history : List Event)
    (occupied : s.output ≠ .absent) : (history.foldl step s).output = s.output := by
  induction history generalizing s with
  | nil => rfl
  | cons event rest ih =>
    have same : (step s event).output = s.output := by
      cases event <;> simp only [step] <;>
        repeat' first | rfl | split
      all_goals simp_all [offerPublication]
    rw [List.foldl_cons, ih _ (by rw [same]; exact occupied), same]

theorem foreign_stage_is_preserved (s : Frame) (history : List Event)
    (foreign : s.stage = .foreign) : (history.foldl step s).stage = .foreign := by
  induction history generalizing s with
  | nil => exact foreign
  | cons event rest ih =>
    rw [List.foldl_cons]
    apply ih
    cases event <;> simp [step, foreign] <;>
      repeat' first | rfl | split
    all_goals simp [foreign]

theorem busy_draft_blocks_reclamation (s : Frame) (busy : s.busy = true) :
    step s .reclaim = s ∧ step s .fail = s := by
  cases h : s.phase <;> simp [step, h, busy]

-- From the rename onward the publication model observes the presence
-- of the private draft, not the number of files still inside it.
open PrivateDraftHandoff (Remainder vacant attempt)

def remaining : Stage → Remainder
  | .absent => .gone
  | .empty => .unmarked vacant
  | .marked => .marked vacant
  | .foreign => .unmarked ⟨.contender, .absent⟩
  | .ready | .partialCopy | .checksumDraft => .marked ⟨.absent, .approved⟩

def project (s : Frame) : PublicationCleanup.State :=
  ⟨s.output, remaining s.stage⟩

theorem installation_matches_publication (writer : Writer) (contender : Bool) :
    let s : Frame := {
      phase := .preparing writer
      stage := .ready
      output := if contender then .contender else .absent }
    project (step s .install) = PublicationCleanup.afterRename contender := by
  cases contender <;> rfl

def cleanupCut : Stage → PrivateDraftHandoff.Cut
  | .ready | .partialCopy | .checksumDraft => .beforeDraft
  | .marked => .afterDraft
  | .empty => .afterMarker
  | .absent | .foreign => .complete

theorem reclaim_matches_publication_cleanup (s : Frame) :
    let next := step s .reclaim
    project next = PublicationCleanup.cleanup (project s) (cleanupCut next.stage) := by
  have unchanged (stage : Stage) :
      remaining stage = attempt (remaining stage) (cleanupCut stage) := by
    cases stage <;> decide
  have advanced (stage : Stage) :
      remaining (reclaimOne stage) = attempt (remaining stage) (cleanupCut (reclaimOne stage)) := by
    cases stage <;> decide
  cases h : s.phase <;> cases b : s.busy <;>
    simp [project, step, h, b, PublicationCleanup.cleanup] <;>
    first | exact unchanged _ | exact advanced _

end ReleaseOracle.ReleaseArtifactHandoff.RecoveryTrace
