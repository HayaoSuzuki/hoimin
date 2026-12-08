/- The inputs are the records recognized by the release tool's text edits and
   the reads and write results of one invocation. This model does not parse
   TOML. A read of an already edited file can still fail before the cached
   document is selected. -/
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

def setFile (store : File → α) (file : File) (value : α) : File → α :=
  fun key => if key = file then value else store key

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

def persist (transfer : File → Transfer) (staged : Pending) (disk : Disk) : List File → Persisted
  | [] => ⟨disk, [], none⟩
  | file :: rest =>
    match staged file with
    | none => persist transfer staged disk rest
    | some planned =>
      let written := setFile disk file (writeContents (transfer file) (disk file) planned)
      if transfer file = .saved then
        let next := persist transfer staged written rest
        ⟨next.disk, file :: next.writes, next.issue⟩
      else ⟨written, [file], some (.writeFailed file)⟩

theorem never_attempted_file_is_unchanged (transfer : File → Transfer) (staged : Pending)
    (disk : Disk) (order : List File) (file : File)
    (untouched : file ∉ (persist transfer staged disk order).writes) :
    (persist transfer staged disk order).disk file = disk file := by
  induction order generalizing disk with
  | nil => rfl
  | cons first rest ih =>
    cases planned : staged first with
    | none => simpa [persist, planned] using ih disk (by simpa [persist, planned] using untouched)
    | some doc =>
      by_cases saved : transfer first = .saved
      · let changed := setFile disk first (writeContents (transfer first) (disk first) doc)
        have outside : file ≠ first ∧ file ∉ (persist transfer staged changed rest).writes := by
          simpa [persist, planned, saved, changed] using untouched
        simpa [persist, planned, saved, changed, setFile, outside.1] using ih changed outside.2
      · have distinct : file ≠ first := by simpa [persist, planned, saved] using untouched
        simp [persist, planned, saved, setFile, distinct]

theorem complete_staging_limits_attempts_to_ordered_prefix (transfer : File → Transfer) (staged : Pending)
    (disk : Disk) (order : List File) (prepared : ∀ file ∈ order, (staged file).isSome) :
    ∃ rest, (persist transfer staged disk order).writes ++ rest = order := by
  induction order generalizing disk with
  | nil => exact ⟨[], rfl⟩
  | cons first rest ih =>
    cases planned : staged first with
    | none => have impossible := prepared first (by simp); simp [planned] at impossible
    | some doc =>
      by_cases saved : transfer first = .saved
      · let changed := setFile disk first (writeContents (transfer first) (disk first) doc)
        obtain ⟨suffix, kept⟩ := ih changed (fun file found => prepared file (List.mem_cons_of_mem _ found))
        refine ⟨suffix, ?_⟩
        simpa [persist, planned, saved, changed] using congrArg (first :: ·) kept
      · exact ⟨rest, by simp [persist, planned, saved]⟩

structure Attempt where
  request : Request
  disk : Disk
  readOverride : Edit → Option Contents := fun _ => none
  transfer : File → Transfer := fun _ => .saved

structure Observation where
  disk : Disk
  reads : List Edit
  writes : List File
  issue : Option Error

def prepare (attempt : Attempt) : Preparation :=
  if attempt.request = .invalid then ⟨[], .error .invalidVersion⟩
  else stage attempt.request (fun edit => (attempt.readOverride edit).getD (attempt.disk edit.file))
    (fun _ => none) edits

def stamp (attempt : Attempt) : Observation :=
  let planned := prepare attempt
  match planned.pending with
  | .error error => ⟨attempt.disk, planned.reads, [], some error⟩
  | .ok staged =>
    let result := persist attempt.transfer staged attempt.disk files
    ⟨result.disk, planned.reads, result.writes, result.issue⟩

theorem rejected_plan_does_not_write (attempt : Attempt) (error : Error)
    (rejected : (prepare attempt).pending = .error error) :
    (stamp attempt).writes = [] ∧ (stamp attempt).disk = attempt.disk := by
  simp [stamp, rejected]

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
    obtain ⟨rest, prefixEq⟩ := complete_staging_limits_attempts_to_ordered_prefix attempt.transfer
      staged attempt.disk files (fun file _ =>
        stage_preserves_or_prepares_files _ _ _ _ _ completed file (Or.inr (eligible file)))
    exact ⟨rest, by simpa [stamp, done] using prefixEq⟩

def baseline : Disk := fun file =>
  .document ⟨(edits.filter (fun edit => edit.file == file)).map (fun edit => { target := edit }), .lf, true⟩

def regular : Attempt := { request := .stable, disk := baseline }

end HoiminOracle.ReleaseVersionWrite
