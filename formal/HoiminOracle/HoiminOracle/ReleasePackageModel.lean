/- The model records the ordered members recoverable from an archive. Source
   errors happen before a member is written. A late close error is injected
   after the archive library has written its final bytes. -/
namespace HoiminOracle.ReleasePackage

inductive Platform | windows | linux | macos | other
  deriving DecidableEq, Repr

inductive Format | zip | tarGz
  deriving DecidableEq, Repr

def formatFor : Platform → Option Format
  | .windows => some .zip
  | .linux | .macos => some .tarGz
  | .other => none

inductive Member | executable | readme | license | ruffLicense | zstdLicense
  deriving DecidableEq, Repr

def inventory := [Member.executable, .readme, .license, .ruffLicense, .zstdLicense]

inductive Source | file | empty | directory | linkToFile | linkToEmpty | missing
  deriving DecidableEq, Repr

inductive StoredKind | file | emptyFile | directory | link
  deriving DecidableEq, Repr

structure Entry where
  member : Member
  kind : StoredKind
  forcedExecutableMode : Bool
  deriving DecidableEq, Repr

inductive Issue | invalidVersion | unknownPlatform | missingExecutable | emptyExecutable
  | mkdirFailed | openFailed | missingMember (member : Member) | directoryMember (member : Member)
  | closeFailed | gzipCloseFailed
  deriving DecidableEq, Repr

inductive Outcome | packaged | failed (issue : Issue)
  deriving DecidableEq, Repr

inductive Output | absent | previous | directory | archive (format : Format) (entries : List Entry) (sealed : Bool)
  deriving DecidableEq, Repr

structure Body where
  entries : List Entry
  issue : Option Issue
  deriving DecidableEq, Repr

def writeMember (format : Format) (member : Member) (source : Source) : Except Issue Entry :=
  let force := format == .tarGz && member == .executable
  match source with
  | .missing => .error (.missingMember member)
  | .file => .ok ⟨member, .file, force⟩
  | .empty => .ok ⟨member, .emptyFile, force⟩
  | .directory => if format = .zip then .ok ⟨member, .directory, false⟩ else .error (.directoryMember member)
  | .linkToFile => .ok ⟨member, if format = .zip then .file else .link, force⟩
  | .linkToEmpty => .ok ⟨member, if format = .zip then .emptyFile else .link, force⟩

def writeMembers (format : Format) (sources : Member → Source) : List Member → Body
  | [] => ⟨[], none⟩
  | member :: rest =>
    match writeMember format member (sources member) with
    | .error issue => ⟨[], some issue⟩
    | .ok entry =>
      let tail := writeMembers format sources rest
      ⟨entry :: tail.entries, tail.issue⟩

theorem member_identity (format : Format) (member : Member) (source : Source) (entry : Entry)
    (written : writeMember format member source = .ok entry) : entry.member = member := by
  cases source <;> cases format <;> simp [writeMember] at written <;> cases written <;> rfl

theorem forced_mode_only_for_tar_executable (format : Format) (member : Member)
    (source : Source) (entry : Entry) (written : writeMember format member source = .ok entry) :
    entry.forcedExecutableMode = (format == .tarGz && member == .executable) := by
  cases source <;> cases format <;> simp [writeMember] at written <;> cases written <;> rfl

theorem written_entries_form_prefix (format : Format) (sources : Member → Source) (plan : List Member) :
    ∃ suffix, ((writeMembers format sources plan).entries.map Entry.member) ++ suffix = plan := by
  induction plan with
  | nil => exact ⟨[], rfl⟩
  | cons member rest ih =>
    cases written : writeMember format member (sources member) with
    | error issue => exact ⟨member :: rest, by simp [writeMembers, written]⟩
    | ok entry =>
      obtain ⟨suffix, kept⟩ := ih
      exact ⟨suffix, by simp [writeMembers, written, member_identity _ _ _ _ written, kept]⟩

theorem complete_body_has_planned_inventory (format : Format) (sources : Member → Source) (plan : List Member)
    (complete : (writeMembers format sources plan).issue = none) :
    (writeMembers format sources plan).entries.map Entry.member = plan := by
  induction plan with
  | nil => rfl
  | cons member rest ih =>
    cases written : writeMember format member (sources member) with
    | error issue => simp [writeMembers, written] at complete
    | ok entry =>
      have tail : (writeMembers format sources rest).issue = none := by simpa [writeMembers, written] using complete
      simp [writeMembers, written, member_identity _ _ _ _ written, ih tail]

inductive BinaryProbe | present | empty | missing
  deriving DecidableEq, Repr

structure Attempt where
  versionOK : Bool := true
  platform : Platform
  binary : BinaryProbe := .present
  mkdirOK : Bool := true
  output : Output := .absent
  inputs : Member → Source := fun _ => .file
  closeOK : Bool := true
  gzipCloseOK : Bool := true

structure Observation where
  outcome : Outcome
  output : Output
  deriving DecidableEq, Repr

def preflight (attempt : Attempt) : Except Issue Format :=
  if !attempt.versionOK then .error .invalidVersion
  else match formatFor attempt.platform with
    | none => .error .unknownPlatform
    | some format => match attempt.binary with
      | .missing => .error .missingExecutable
      | .empty => .error .emptyExecutable
      | .present =>
        if !attempt.mkdirOK then .error .mkdirFailed
        else if attempt.output = .directory then .error .openFailed
        else .ok format

def finish (format : Format) (body : Body) (closeOK gzipCloseOK : Bool) : Observation :=
  let sealed := format == .zip || body.issue.isNone
  let outcome :=
    if format == .tarGz && !gzipCloseOK then Outcome.failed .gzipCloseFailed
    else if sealed && !closeOK then Outcome.failed .closeFailed
    else match body.issue with
      | none => Outcome.packaged
      | some issue => Outcome.failed issue
  ⟨outcome, .archive format body.entries sealed⟩

def package (attempt : Attempt) : Observation :=
  match preflight attempt with
  | .error issue => ⟨.failed issue, attempt.output⟩
  | .ok format => finish format (writeMembers format attempt.inputs inventory) attempt.closeOK attempt.gzipCloseOK

theorem failed_preflight_preserves_output (attempt : Attempt) (issue : Issue)
    (failed : preflight attempt = .error issue) : (package attempt).output = attempt.output := by
  simp [package, failed]

theorem success_has_ordered_sealed_inventory (attempt : Attempt)
    (success : (package attempt).outcome = .packaged) :
    ∃ format entries, (package attempt).output = .archive format entries true ∧
      entries.map Entry.member = inventory := by
  cases start : preflight attempt with
  | error issue => simp [package, start] at success
  | ok format =>
    cases issue : (writeMembers format attempt.inputs inventory).issue with
    | none =>
      exact ⟨format, _, by simp [package, start, finish, issue],
        complete_body_has_planned_inventory _ _ _ issue⟩
    | some error =>
      cases format <;> simp [package, start, finish, issue] at success <;>
        repeat (first | contradiction | split at success)

theorem successful_retry_replaces_prior_archive (attempt : Attempt) (prior : Output) (format : Format)
    (start : preflight attempt = .ok format) (pathWritable : prior ≠ .directory) :
    package { attempt with output := prior } = package attempt := by
  have available : attempt.output ≠ .directory := by
    intro blocked
    simp [preflight, blocked] at start
    repeat (first | contradiction | split at start)
  have same : preflight { attempt with output := prior } = preflight attempt := by
    simp [preflight, pathWritable, available]
  simp [package, same, start]

def defaultAttempt (platform : Platform) : Attempt := { platform }

def withSource (attempt : Attempt) (member : Member) (source : Source) : Attempt :=
  { attempt with inputs := fun key => if key = member then source else attempt.inputs key }

end HoiminOracle.ReleasePackage
