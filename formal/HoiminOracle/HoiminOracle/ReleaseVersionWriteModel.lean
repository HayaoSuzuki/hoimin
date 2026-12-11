/- The inputs are the records recognized by the release tool's text edits and
   the reads and write results of one invocation. This model does not parse
   TOML. A read of an already edited file can still fail before the cached
   document is selected. Path names label the edit plans. File identities
   determine which views change on a write, and stay fixed during an attempt. -/
namespace HoiminOracle.ReleaseVersionWrite

inductive File | cargoManifest | pythonManifest | cargoLock | pythonLock
  deriving DecidableEq, Repr

inductive Edit | workspace | project | cli | budgetMath | core | python | lockProject
  deriving DecidableEq, Repr

def Edit.file : Edit → File
  | .workspace => .cargoManifest
  | .project => .pythonManifest
  | .cli | .budgetMath | .core | .python => .cargoLock
  | .lockProject => .pythonLock

def edits := [Edit.workspace, .project, .cli, .budgetMath, .core, .python, .lockProject]
def files := [File.cargoManifest, .pythonManifest, .cargoLock, .pythonLock]

inductive Request | stable | dev | invalid
  deriving DecidableEq, Repr

def Request.render (request : Request) (edit : Edit) : String :=
  match request with
  | .stable => "1.2.3"
  | .dev => if edit.file == .pythonManifest || edit.file == .pythonLock then "1.2.3.dev7" else "1.2.3-dev.7"
  | .invalid => "invalid"

structure Row where
  target : Edit
  version : String := "0.16.0"
  adjacent : Bool := true
  inLiteral : Bool := false
  deriving DecidableEq, Repr

inductive LineEnd | lf | crlf
  deriving DecidableEq, Repr

structure Document where
  rows : List Row
  ending : LineEnd := .lf
  trailingData : Bool := true
  deriving DecidableEq, Repr

inductive Contents | document (parsed : Document) | absent | invalidUtf8 | fragment
  deriving DecidableEq, Repr

inductive Transfer | saved | refused | truncated | wrotePrefix | lostTrailingData | savedThenFailed
  deriving DecidableEq, Repr

inductive Error | invalidVersion | missingFile (file : File) | invalidEncoding (file : File)
  | wrongCount (edit : Edit) | writeFailed (file : File)
  deriving DecidableEq, Repr

abbrev Disk := File → Contents
abbrev Pending := File → Option Document
abbrev Layout := File → File

def setFile (store : File → α) (file : File) (value : α) : File → α :=
  fun key => if key = file then value else store key

def writeThrough (layout : Layout) (disk : Disk) (file : File) (change : Contents → Contents) : Disk :=
  fun key => if layout key = layout file then change (disk key) else disk key

def recognizes (edit : Edit) (row : Row) : Bool := row.target == edit && row.adjacent && !row.version.isEmpty

def replaces (edit : Edit) (version : String) (row : Row) : Row :=
  if recognizes edit row then { row with version := version } else row

theorem replacing_twice_has_same_rows (edit : Edit) (version : String) (rows : List Row) :
    (rows.map (replaces edit version)).map (replaces edit version) = rows.map (replaces edit version) := by
  induction rows with
  | nil => rfl
  | cons row rest ih =>
    simp only [List.map_cons, ih, List.cons.injEq, and_true]
    by_cases matched : recognizes edit row
    · by_cases still : recognizes edit { row with version := version } <;> simp [replaces, matched, still]
    · simp [replaces, matched]

def decode (file : File) : Contents → Except Error Document
  | .document doc => .ok { doc with ending := .lf }
  | .absent => .error (.missingFile file)
  | .invalidUtf8 => .error (.invalidEncoding file)
  | .fragment => .ok ⟨[], .lf, false⟩

structure Preparation where
  reads : List Edit
  pending : Except Error Pending

def stage (request : Request) (read : Edit → Contents) (staged : Pending) : List Edit → Preparation
  | [] => ⟨[], .ok staged⟩
  | edit :: rest =>
    match decode edit.file (read edit) with
    | .error error => ⟨[edit], .error error⟩
    | .ok fresh =>
      let current := (staged edit.file).getD fresh
      if (current.rows.filter (recognizes edit)).length = 1 then
        let edited := { current with rows := current.rows.map (replaces edit (request.render edit)) }
        let next := stage request read (setFile staged edit.file (some edited)) rest
        ⟨edit :: next.reads, next.pending⟩
      else ⟨[edit], .error (.wrongCount edit)⟩

theorem no_cached_plan_can_suppress_a_read_error (request : Request) (read : Edit → Contents)
    (staged : Pending) (edit : Edit) (rest : List Edit) (error : Error)
    (failed : decode edit.file (read edit) = .error error) :
    (stage request read staged (edit :: rest)).pending = .error error := by simp [stage, failed]

theorem stage_preserves_or_prepares_files (request : Request) (read : Edit → Contents)
    (input output : Pending) (plan : List Edit)
    (completed : (stage request read input plan).pending = .ok output) (file : File)
    (included : (input file).isSome ∨ file ∈ plan.map Edit.file) : (output file).isSome := by
  induction plan generalizing input with
  | nil =>
    have same : input = output := by simpa [stage] using completed
    simpa [← same] using included
  | cons first rest ih =>
    cases readFirst : decode first.file (read first) with
    | error error => simp [stage, readFirst] at completed
    | ok fresh =>
      let current := (input first.file).getD fresh
      by_cases matched : (current.rows.filter (recognizes first)).length = 1
      · let edited := { current with rows := current.rows.map (replaces first (request.render first)) }
        let staged := setFile input first.file (some edited)
        have thenCompleted : (stage request read staged rest).pending = .ok output := by
          simpa [stage, readFirst, current, matched, edited, staged] using completed
        apply ih staged thenCompleted
        by_cases same : file = first.file
        · exact Or.inl (by simp [staged, setFile, same])
        · rcases included with already | new
          · exact Or.inl (by simpa [staged, setFile, same] using already)
          · exact Or.inr (by simpa [same] using new)
      · simp [stage, readFirst, current, matched] at completed

structure Persisted where
  disk : Disk
  writes : List File
  issue : Option Error

def writeContents (transfer : Transfer) (before : Contents) (planned : Document) : Contents :=
  match transfer with
  | .saved | .savedThenFailed => .document planned
  | .refused => before
  | .truncated => .document ⟨[], .lf, false⟩
  | .wrotePrefix => .fragment
  | .lostTrailingData => .document { planned with trailingData := false }

def persist (layout : Layout) (transfer : File → Transfer) (staged : Pending) (disk : Disk) : List File → Persisted
  | [] => ⟨disk, [], none⟩
  | file :: rest =>
    match staged file with
    | none => persist layout transfer staged disk rest
    | some planned =>
      let written := writeThrough layout disk file (fun current => writeContents (transfer file) current planned)
      if transfer file = .saved then
        let next := persist layout transfer staged written rest
        ⟨next.disk, file :: next.writes, next.issue⟩
      else ⟨written, [file], some (.writeFailed file)⟩

theorem never_attempted_identity_is_unchanged (layout : Layout) (transfer : File → Transfer) (staged : Pending)
    (disk : Disk) (order : List File) (file : File)
    (untouched : layout file ∉ (persist layout transfer staged disk order).writes.map layout) :
    (persist layout transfer staged disk order).disk file = disk file := by
  induction order generalizing disk with
  | nil => rfl
  | cons first rest ih =>
    cases planned : staged first with
    | none => simpa [persist, planned] using ih disk (by simpa [persist, planned] using untouched)
    | some doc =>
      by_cases saved : transfer first = .saved
      · let changed := writeThrough layout disk first (fun current => writeContents (transfer first) current doc)
        have outside : layout file ≠ layout first ∧
            layout file ∉ (persist layout transfer staged changed rest).writes.map layout := by
          simpa [persist, planned, saved, changed] using untouched
        simpa [persist, planned, saved, changed, writeThrough, outside.1] using ih changed outside.2
      · have distinct : layout file ≠ layout first := by simpa [persist, planned, saved] using untouched
        simp [persist, planned, saved, writeThrough, distinct]

theorem aliases_remain_equal (layout : Layout) (transfer : File → Transfer) (staged : Pending)
    (disk : Disk) (order : List File) (a b : File) (alias : layout a = layout b)
    (before : disk a = disk b) :
    (persist layout transfer staged disk order).disk a = (persist layout transfer staged disk order).disk b := by
  induction order generalizing disk with
  | nil => exact before
  | cons first rest ih =>
    cases planned : staged first with
    | none => simpa [persist, planned] using ih disk before
    | some doc =>
      let changed := writeThrough layout disk first (fun current => writeContents (transfer first) current doc)
      have same : changed a = changed b := by simp [changed, writeThrough, alias, before]
      by_cases saved : transfer first = .saved
      · simpa [persist, planned, saved, changed] using ih changed same
      · simpa [persist, planned, saved, changed] using same

theorem complete_staging_limits_attempts_to_ordered_prefix (layout : Layout) (transfer : File → Transfer) (staged : Pending)
    (disk : Disk) (order : List File) (prepared : ∀ file ∈ order, (staged file).isSome) :
    ∃ rest, (persist layout transfer staged disk order).writes ++ rest = order := by
  induction order generalizing disk with
  | nil => exact ⟨[], rfl⟩
  | cons first rest ih =>
    cases planned : staged first with
    | none => have impossible := prepared first (by simp); simp [planned] at impossible
    | some doc =>
      by_cases saved : transfer first = .saved
      · let changed := writeThrough layout disk first (fun current => writeContents (transfer first) current doc)
        obtain ⟨suffix, kept⟩ := ih changed (fun file found => prepared file (List.mem_cons_of_mem _ found))
        refine ⟨suffix, ?_⟩
        simpa [persist, planned, saved, changed] using congrArg (first :: ·) kept
      · exact ⟨rest, by simp [persist, planned, saved]⟩

/-- Evaluate the write history for just one file identity. In particular,
    later complete writes replace the whole view from any earlier draft. -/
def observedBytes (layout : Layout) (transfer : File → Transfer) (staged : Pending) (file : File)
    (initial : Contents) (writes : List File) : Contents :=
  writes.foldl (fun bytes writer =>
    if layout file = layout writer then
      match staged writer with
      | none => bytes
      | some draft => writeContents (transfer writer) bytes draft
    else bytes) initial

theorem persistence_agrees_with_file_history (layout : Layout) (transfer : File → Transfer)
    (staged : Pending) (disk : Disk) (order : List File) (file : File) :
    let final := persist layout transfer staged disk order
    final.disk file = observedBytes layout transfer staged file (disk file) final.writes := by
  induction order generalizing disk with
  | nil => rfl
  | cons first rest ih =>
    cases planned : staged first with
    | none => simpa [persist, planned] using ih disk
    | some doc =>
      let changed := writeThrough layout disk first (fun current => writeContents (transfer first) current doc)
      by_cases saved : transfer first = .saved
      · simpa [persist, planned, saved, changed, observedBytes, writeThrough] using ih changed
      · simp [persist, planned, saved, observedBytes, writeThrough]

structure Attempt where
  request : Request
  disk : Disk
  readOverride : Edit → Option Contents := fun _ => none
  transfer : File → Transfer := fun _ => .saved
  layout : Layout := id

structure Observation where
  disk : Disk
  reads : List Edit
  writes : List File
  issue : Option Error

def prepare (attempt : Attempt) : Preparation :=
  if attempt.request = .invalid then ⟨[], .error .invalidVersion⟩
  else stage attempt.request (fun edit => (attempt.readOverride edit).getD (attempt.disk edit.file))
    (fun _ => none) edits

def stamp (attempt : Attempt) (order : List File := files) : Observation :=
  let planned := prepare attempt
  match planned.pending with
  | .error error => ⟨attempt.disk, planned.reads, [], some error⟩
  | .ok staged =>
    let result := persist attempt.layout attempt.transfer staged attempt.disk order
    ⟨result.disk, planned.reads, result.writes, result.issue⟩

/-- Distinct paths and successful transfers. The second call runs after the
    first call writes `Cargo.toml`, while the first retains its edit plan. -/
def overlapAfterCargoWrite (disk : Disk) (first second : Request) : Except Error (Observation × Observation) := do
  let planned := prepare { request := first, disk }
  let pending ← planned.pending
  let firstWrite := persist id (fun _ => .saved) pending disk [.cargoManifest]
  let middle := stamp { request := second, disk := firstWrite.disk }
  let tail := persist id (fun _ => .saved) pending middle.disk files.tail
  return (⟨tail.disk, planned.reads, firstWrite.writes ++ tail.writes, tail.issue⟩, middle)

theorem rejected_plan_does_not_write (attempt : Attempt) (error : Error)
    (rejected : (prepare attempt).pending = .error error) :
    (stamp attempt).writes = [] ∧ (stamp attempt).disk = attempt.disk := by
  simp [stamp, rejected]

theorem stamp_preserves_shared_views (attempt : Attempt) (a b : File)
    (alias : attempt.layout a = attempt.layout b) (before : attempt.disk a = attempt.disk b) :
    (stamp attempt).disk a = (stamp attempt).disk b := by
  cases done : (prepare attempt).pending with
  | error error => simpa [stamp, done] using before
  | ok staged =>
    simpa [stamp, done] using aliases_remain_equal attempt.layout attempt.transfer staged
      attempt.disk files a b alias before

theorem stamp_attempts_writes_in_file_order (attempt : Attempt) :
    ∃ rest, (stamp attempt).writes ++ rest = files := by
  cases done : (prepare attempt).pending with
  | error error => exact ⟨files, by simp [stamp, done]⟩
  | ok staged =>
    have valid : attempt.request ≠ .invalid := by
      intro invalid
      simp [prepare, invalid] at done
    have completed : (stage attempt.request
        (fun edit => (attempt.readOverride edit).getD (attempt.disk edit.file))
        (fun _ => none) edits).pending = .ok staged := by simpa [prepare, valid] using done
    have eligible (file : File) : file ∈ edits.map Edit.file := by cases file <;> decide
    obtain ⟨rest, prefixEq⟩ := complete_staging_limits_attempts_to_ordered_prefix attempt.layout attempt.transfer
      staged attempt.disk files (fun file _ =>
        stage_preserves_or_prepares_files _ _ _ _ _ completed file (Or.inr (eligible file)))
    exact ⟨rest, by simpa [stamp, done] using prefixEq⟩

def baseline : Disk := fun file =>
  .document ⟨(edits.filter (fun edit => edit.file == file)).map (fun edit => { target := edit }), .lf, true⟩

def regular : Attempt := { request := .stable, disk := baseline }

/-- A staged replacement either leaves the destination intact or installs the
    entire prepared file before the error is reported. -/
def stagedReplacementError (attempt : Attempt) (file : File) (installed : Bool) : Observation :=
  let transfer := if installed then Transfer.savedThenFailed else .refused
  stamp { attempt with transfer := setFile (fun _ => .saved) file transfer }

/-- After successful preparation and `completed` successful replacements,
    process exit skips cleanup of the files whose replacements did not run. -/
def stagedProcessExit (attempt : Attempt) (completed : Nat) : Observation × List File :=
  (stamp attempt (files.take completed), files.drop completed)

namespace Staged

/-- The parser has already identified the semantic version fields. A quoted
    example has no editable field, regardless of its spelling or adjacency. -/
def stampSemanticRow (edit : Edit) (version : String) (row : Row) : Row :=
  if row.target == edit && !row.inLiteral then { row with version } else row

theorem semantic_edit_preserves_example (edit : Edit) (version : String) (row : Row)
    (quoted : row.inLiteral = true) :
    stampSemanticRow edit version row = row := by
  simp [stampSemanticRow, quoted]

theorem semantic_edit_is_idempotent (edit : Edit) (version : String) (row : Row) :
    stampSemanticRow edit version (stampSemanticRow edit version row) =
      stampSemanticRow edit version row := by
  by_cases selected : (row.target == edit && !row.inLiteral) = true <;>
    simp [stampSemanticRow, selected]

/-- Once preparation and transfer have succeeded, replacing a prefix installs
    whole drafts by pathname, even when the original paths shared an inode. -/
def installPrefix (original draft : File → α) (completed : Nat) : File → α :=
  fun file => if file ∈ files.take completed then draft file else original file

theorem uninstalled_path_keeps_original (original draft : File → α) (completed : Nat)
    (file : File) (uninstalled : file ∉ files.take completed) :
    installPrefix original draft completed file = original file := by
  simp [installPrefix, uninstalled]

/-- Each file's semantic version edit is idempotent for the same request. -/
theorem retry_after_any_prefix (original : File → α) (stampFile : File → α → α)
    (idempotent : ∀ file value, stampFile file (stampFile file value) = stampFile file value)
    (completed : Nat) (file : File) :
    stampFile file (installPrefix original (fun key => stampFile key (original key)) completed file) =
      stampFile file (original file) := by
  unfold installPrefix
  split <;> simp [idempotent]

inductive Admission | acquired | busy
  deriving DecidableEq

structure Checkout where
  owner : Option Request
  disk : Disk

def acquire (checkout : Checkout) (request : Request) : Admission × Checkout :=
  if checkout.owner.isSome then (.busy, checkout)
  else (.acquired, { checkout with owner := some request })

def install (checkout : Checkout) (prepared : Disk) (completed : Nat) : Checkout :=
  { checkout with disk := installPrefix checkout.disk prepared completed }

def release (checkout : Checkout) : Checkout := { checkout with owner := none }

theorem competitor_cannot_change_a_locked_prefix (checkout : Checkout) (request retry : Request)
    (prepared : Disk) (completed : Nat) (held : checkout.owner = some request) :
    acquire (install checkout prepared completed) retry = (.busy, install checkout prepared completed) := by
  simp [acquire, install, held]

theorem later_request_can_acquire_after_release (checkout : Checkout) (request : Request) :
    acquire (release checkout) request = (.acquired, { checkout with owner := some request }) := rfl

inductive Stage where
  | missing | empty | marked (drafts : List File) | occupied
  deriving DecidableEq

/-- An occupied directory has unrecognized content or an invalid ownership
    marker. Only drafts in a recognized directory are eligible for removal. -/
def openStage : Stage → Option Stage
  | .occupied => none
  | .missing | .empty | .marked _ => some (.marked [])

def discardPrefix (drafts : List File) (count : Nat) : Stage := .marked (drafts.drop count)

def closeStage : Stage → Stage
  | .marked _ => .missing
  | other => other

theorem occupied_stage_is_refused : openStage .occupied = none := rfl

theorem retry_discards_every_draft_even_after_interrupted_cleanup (drafts : List File) (count : Nat) :
    openStage (discardPrefix drafts count) = some (.marked []) := rfl

theorem successful_stage_has_no_directory (prior : Stage) (opened : Stage)
    (approved : openStage prior = some opened) (newDrafts : List File) :
    opened = .marked [] ∧ closeStage (.marked newDrafts) = .missing := by
  cases prior <;> simp_all [openStage, closeStage]

end Staged

namespace Formatted

inductive Terminator | lf | crlf | eof
  deriving DecidableEq, Repr

def Terminator.render : Terminator → String
  | .lf => "\n"
  | .crlf => "\r\n"
  | .eof => ""

/-- TOML parsing has already located editable version tokens. The surrounding
    text includes quotes, whitespace, comments, and unbound example lines. -/
structure Line where
  leading : String
  field : Option (Edit × String) := none
  trailing : String := ""
  terminator : Terminator := .lf

def Line.render (line : Line) : String :=
  line.leading ++ (line.field.map Prod.snd).getD "" ++ line.trailing ++ line.terminator.render

def updateLine (request : Request) (line : Line) : Line :=
  { line with field := line.field.map fun (edit, _) => (edit, request.render edit) }

def renderDocument (lines : List Line) : String := String.join (lines.map Line.render)

def updateDocument (request : Request) (lines : List Line) : List Line :=
  lines.map (updateLine request)

theorem unbound_line_is_preserved (request : Request) (line : Line) (unbound : line.field = none) :
    updateLine request line = line := by
  cases line
  simp_all [updateLine]

theorem surrounding_text_is_preserved (request : Request) (line : Line) :
    let updated := updateLine request line
    (updated.leading, updated.trailing) = (line.leading, line.trailing) := rfl

theorem update_preserves_line_terminators (request : Request) (lines : List Line) :
    (updateDocument request lines).map Line.terminator = lines.map Line.terminator := by
  simp only [updateDocument, List.map_map] <;> rfl

theorem repeated_update_preserves_the_serialized_document (request : Request) (lines : List Line) :
    renderDocument (updateDocument request (updateDocument request lines)) =
      renderDocument (updateDocument request lines) := by
  have idempotent (line : Line) : updateLine request (updateLine request line) = updateLine request line := by
    cases line with
    | mk leading field trailing terminator =>
      cases field <;> simp [updateLine]
  simp [updateDocument, List.map_map, Function.comp_def, idempotent]

end Formatted

theorem complete_staged_prefix_can_retry_same_version (completed : Nat) (file : File) :
    let attempt := { regular with request := .dev }
    let stopped := (stagedProcessExit attempt completed).1
    let retried := stamp { attempt with disk := stopped.disk }
    retried.issue = none ∧ retried.disk file = (stamp attempt).disk file := by
  match completed with
  | 0 => cases file <;> exact ⟨rfl, rfl⟩
  | 1 => cases file <;> exact ⟨rfl, rfl⟩
  | 2 => cases file <;> exact ⟨rfl, rfl⟩
  | 3 => cases file <;> exact ⟨rfl, rfl⟩
  | n + 4 =>
    have allFiles : files.take (n + 4) = files := List.take_of_length_le (by
      change 4 ≤ n + 4
      omega)
    simp only [stagedProcessExit, allFiles]
    cases file <;> exact ⟨rfl, rfl⟩

theorem overlapping_successes_mix_distinct_requests :
    match overlapAfterCargoWrite baseline .dev .stable with
    | .error _ => False
    | .ok (first, second) =>
      first.issue = none ∧ second.issue = none ∧
        ∀ file, first.disk file = if file = .cargoManifest then (stamp regular).disk file
          else (stamp { regular with request := .dev }).disk file :=
  ⟨rfl, rfl, by intro file; cases file <;> rfl⟩

def sharing (representative : File) (others : List File) : Attempt :=
  let members := representative :: others
  let rows := (edits.filter (fun edit => members.contains edit.file)).map (fun edit => { target := edit })
  { regular with
    disk := fun file => if members.contains file then .document ⟨rows, .lf, true⟩ else baseline file
    layout := fun file => if members.contains file then representative else file }

def sharedCargoAndUv := sharing .cargoManifest [.pythonLock]

def lastLockContent : Contents := .document ⟨[{ target := .workspace },
  { target := .lockProject, version := "1.2.3" }], .lf, true⟩

theorem shared_success_keeps_the_last_paths_plan :
    let observed := stamp sharedCargoAndUv
    observed.issue = none ∧ observed.writes = files ∧
      observed.disk .cargoManifest = lastLockContent ∧ observed.disk .pythonLock = lastLockContent :=
  ⟨rfl, rfl, rfl, rfl⟩

theorem retry_with_shared_paths_keeps_the_same_last_plan :
    let observed := stamp sharedCargoAndUv
    let retried := stamp { sharedCargoAndUv with disk := observed.disk }
    retried.issue = none ∧ retried.disk .cargoManifest = lastLockContent := ⟨rfl, rfl⟩

end HoiminOracle.ReleaseVersionWrite
