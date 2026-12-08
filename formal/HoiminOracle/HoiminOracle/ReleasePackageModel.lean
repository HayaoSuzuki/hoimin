/- The model records completed archive members and the current member's
   persisted bytes if reading its data fails. Late close faults happen after
   the archive or gzip stream writes its final bytes. -/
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

inductive StoredKind | file | emptyFile | directory | link | hardLink (target : Member)
  deriving DecidableEq, Repr

structure Entry where
  member : Member
  kind : StoredKind
  forcedExecutableMode : Bool
  deriving DecidableEq, Repr

inductive Issue | invalidVersion | unknownPlatform | missingExecutable | emptyExecutable
  | mkdirFailed | openFailed | missingMember (member : Member) | directoryMember (member : Member)
  | readFailed (member : Member) | closeFailed | gzipCloseFailed
  deriving DecidableEq, Repr

inductive Outcome | packaged | failed (issue : Issue)
  deriving DecidableEq, Repr

structure InterruptedEntry where
  member : Member
  written : Nat
  declaredSize : Nat
  deriving DecidableEq, Repr

inductive Output | absent | previous | directory
  | archive (format : Format) (entries : List Entry) (sealed : Bool)
    (interrupted : Option InterruptedEntry)
  deriving DecidableEq, Repr

structure Body where
  entries : List Entry
  issue : Option Issue
  interrupted : Option InterruptedEntry
  deriving DecidableEq, Repr

/-- The last read fails with at least one byte still unread. -/
structure ReadFault where
  written : Nat
  remainingAfterFirst : Nat

def ReadFault.sourceSize (fault : ReadFault) : Nat := fault.written + 1 + fault.remainingAfterFirst

def ReadFault.interrupted (fault : ReadFault) (format : Format) (member : Member) : InterruptedEntry :=
  let size := if format = .zip then fault.written else fault.sourceSize
  ⟨member, fault.written, size⟩

/-- A class with distinct members represents distinct input paths to the same
    regular file, with a nonzero inode and a link count greater than one. -/
abbrev Layout := Member → Member

def StoredKind.regular : StoredKind → Bool
  | .file | .emptyFile => true
  | _ => false

/-- The first prior data-bearing name with the same regular-file identity.
    Symbolic links and TAR hard-link records never become data targets. -/
def previousData (layout : Layout) (member : Member) (prior : List Entry) : Option Member :=
  (prior.find? (fun entry => entry.kind.regular && layout entry.member == layout member &&
    entry.member != member)).map Entry.member

def regularKind (format : Format) (target : Option Member) (kind : StoredKind) : StoredKind :=
  match format, target with
  | .tarGz, some member => .hardLink member
  | _, _ => kind

def writeMember (format : Format) (member : Member) (source : Source) (target : Option Member) : Except Issue Entry :=
  let force := format == .tarGz && member == .executable
  match source with
  | .missing => .error (.missingMember member)
  | .file => .ok ⟨member, regularKind format target .file, force⟩
  | .empty => .ok ⟨member, regularKind format target .emptyFile, force⟩
  | .directory => if format = .zip then .ok ⟨member, .directory, false⟩ else .error (.directoryMember member)
  | .linkToFile => .ok ⟨member, if format = .zip then .file else .link, force⟩
  | .linkToEmpty => .ok ⟨member, if format = .zip then .emptyFile else .link, force⟩

def readFaultFor (faults : Member → Option ReadFault) (entry : Entry) : Option ReadFault :=
  if entry.kind = .file then faults entry.member else none

def writeMembers (format : Format) (sources : Member → Source) (layout : Layout)
    (faults : Member → Option ReadFault) : List Member → List Entry → Body
  | [], _ => ⟨[], none, none⟩
  | member :: rest, prior =>
    match writeMember format member (sources member) (previousData layout member prior) with
    | .error issue => ⟨[], some issue, none⟩
    | .ok entry =>
      match readFaultFor faults entry with
      | some fault => ⟨[], some (.readFailed member), some (fault.interrupted format member)⟩
      | none =>
        let tail := writeMembers format sources layout faults rest (prior ++ [entry])
        ⟨entry :: tail.entries, tail.issue, tail.interrupted⟩

theorem member_identity (format : Format) (member : Member) (source : Source) (target : Option Member) (entry : Entry)
    (written : writeMember format member source target = .ok entry) : entry.member = member := by
  cases source <;> cases format <;> simp [writeMember] at written <;> cases written <;> rfl

theorem forced_mode_only_for_tar_executable (format : Format) (member : Member)
    (source : Source) (target : Option Member) (entry : Entry) (written : writeMember format member source target = .ok entry) :
    entry.forcedExecutableMode = (format == .tarGz && member == .executable) := by
  cases source <;> cases format <;> simp [writeMember] at written <;> cases written <;> rfl

theorem written_entries_form_prefix (format : Format) (sources : Member → Source)
    (layout : Layout) (faults : Member → Option ReadFault) (plan : List Member) (prior : List Entry) :
    ∃ suffix, ((writeMembers format sources layout faults plan prior).entries.map Entry.member) ++ suffix = plan := by
  induction plan generalizing prior with
  | nil => exact ⟨[], rfl⟩
  | cons member rest ih =>
    cases written : writeMember format member (sources member) (previousData layout member prior) with
    | error issue => exact ⟨member :: rest, by simp [writeMembers, written]⟩
    | ok entry =>
      cases read : readFaultFor faults entry with
      | some fault => exact ⟨member :: rest, by simp [writeMembers, written, read]⟩
      | none =>
        obtain ⟨suffix, kept⟩ := ih (prior ++ [entry])
        exact ⟨suffix, by simp [writeMembers, written, read, member_identity _ _ _ _ _ written, kept]⟩

theorem complete_body_has_planned_inventory (format : Format) (sources : Member → Source)
    (layout : Layout) (faults : Member → Option ReadFault) (plan : List Member) (prior : List Entry)
    (complete : (writeMembers format sources layout faults plan prior).issue = none) :
    let body := writeMembers format sources layout faults plan prior
    body.entries.map Entry.member = plan ∧ body.interrupted = none := by
  induction plan generalizing prior with
  | nil => exact ⟨rfl, rfl⟩
  | cons member rest ih =>
    cases written : writeMember format member (sources member) (previousData layout member prior) with
    | error issue => simp [writeMembers, written] at complete
    | ok entry =>
      cases read : readFaultFor faults entry with
      | some fault => simp [writeMembers, written, read] at complete
      | none =>
        have tail : (writeMembers format sources layout faults rest (prior ++ [entry])).issue = none := by
          simpa [writeMembers, written, read] using complete
        obtain ⟨names, noFault⟩ := ih _ tail
        simp [writeMembers, written, read, member_identity _ _ _ _ _ written, names, noFault]

theorem interrupted_member_follows_complete_entries (format : Format) (sources : Member → Source)
    (layout : Layout) (faults : Member → Option ReadFault) (plan : List Member) (prior : List Entry)
    (fragment : InterruptedEntry) (interrupted : (writeMembers format sources layout faults plan prior).interrupted = some fragment) :
    let body := writeMembers format sources layout faults plan prior
    (∃ suffix, body.entries.map Entry.member ++ fragment.member :: suffix = plan) ∧
      body.issue = some (.readFailed fragment.member) ∧
      (if format = .zip then fragment.written = fragment.declaredSize else fragment.written < fragment.declaredSize) := by
  induction plan generalizing prior with
  | nil => simp [writeMembers] at interrupted
  | cons member rest ih =>
    cases written : writeMember format member (sources member) (previousData layout member prior) with
    | error issue => simp [writeMembers, written] at interrupted
    | ok entry =>
      cases read : readFaultFor faults entry with
      | some fault =>
        have same : fault.interrupted format member = fragment := by
          simpa [writeMembers, written, read] using interrupted
        subst fragment
        refine ⟨⟨rest, ?_⟩, ?_, ?_⟩
        · simp [writeMembers, written, read, ReadFault.interrupted]
        · simp [writeMembers, written, read, ReadFault.interrupted]
        · cases format <;> simp [ReadFault.interrupted, ReadFault.sourceSize] <;> omega
      | none =>
        have tail : (writeMembers format sources layout faults rest (prior ++ [entry])).interrupted = some fragment := by
          simpa [writeMembers, written, read] using interrupted
        obtain ⟨⟨suffix, names⟩, issue, bytes⟩ := ih _ tail
        exact ⟨⟨suffix, by simp [writeMembers, written, read, member_identity _ _ _ _ _ written, names]⟩,
          by simpa [writeMembers, written, read] using issue, bytes⟩

def linksPointBackward (layout : Layout) (prior : List Entry) : List Entry → Prop
  | [] => True
  | entry :: rest =>
    (∀ target, entry.kind = .hardLink target →
      ∃ previous ∈ prior, previous.member = target ∧ previous.kind.regular = true ∧
        layout previous.member = layout entry.member) ∧ linksPointBackward layout (prior ++ [entry]) rest

theorem hard_link_requires_planned_target (format : Format) (member : Member) (source : Source)
    (target : Option Member) (entry : Entry) (destination : Member)
    (written : writeMember format member source target = .ok entry)
    (linked : entry.kind = .hardLink destination) : format = .tarGz ∧ target = some destination := by
  cases source <;> cases format <;> cases target <;> simp [writeMember, regularKind] at written <;>
    subst entry <;> simp_all

theorem archive_hard_links_point_to_prior_data (format : Format) (sources : Member → Source)
    (layout : Layout) (faults : Member → Option ReadFault) (plan : List Member) (prior : List Entry) :
    linksPointBackward layout prior (writeMembers format sources layout faults plan prior).entries := by
  induction plan generalizing prior with
  | nil => trivial
  | cons member rest ih =>
    cases written : writeMember format member (sources member) (previousData layout member prior) with
    | error issue => simp [writeMembers, written, linksPointBackward]
    | ok entry =>
      cases read : readFaultFor faults entry with
      | some fault => simp [writeMembers, written, read, linksPointBackward]
      | none =>
        simp only [writeMembers, written, read, linksPointBackward]
        refine ⟨?_, ih (prior ++ [entry])⟩
        intro target linked
        have found := (hard_link_requires_planned_target _ _ _ _ _ _ written linked).2
        unfold previousData at found
        cases search : prior.find? (fun earlier => earlier.kind.regular &&
            layout earlier.member == layout member && earlier.member != member) with
        | none => simp [search] at found
        | some earlier =>
          have name : earlier.member = target := by simpa [search] using found
          have matched := List.find?_some search
          obtain ⟨regular, identity⟩ := Bool.and_eq_true_iff.mp (Bool.and_eq_true_iff.mp matched).1
          exact ⟨earlier, List.mem_of_find?_eq_some search, name, regular,
            (beq_iff_eq.mp identity).trans (congrArg layout (member_identity _ _ _ _ _ written).symm)⟩

theorem previous_data_depends_on_same_file_relation (left right : Layout)
    (sameFiles : ∀ a b, left a = left b ↔ right a = right b)
    (member : Member) (prior : List Entry) :
    previousData left member prior = previousData right member prior := by
  have sameTests : ∀ entry : Entry, (left entry.member == left member) = (right entry.member == right member) := by
    intro entry
    apply Bool.eq_iff_iff.mpr
    simpa only [beq_iff_eq] using sameFiles entry.member member
  simp [previousData, sameTests]

theorem archive_body_depends_on_same_file_relation (format : Format) (sources : Member → Source)
    (left right : Layout) (sameFiles : ∀ a b, left a = left b ↔ right a = right b)
    (faults : Member → Option ReadFault) (plan : List Member) (prior : List Entry) :
    writeMembers format sources left faults plan prior = writeMembers format sources right faults plan prior := by
  induction plan generalizing prior with
  | nil => rfl
  | cons member rest ih =>
    simp only [writeMembers, previous_data_depends_on_same_file_relation left right sameFiles]
    split <;> simp_all

inductive BinaryProbe | present | empty | missing
  deriving DecidableEq, Repr

structure Attempt where
  versionOK : Bool := true
  platform : Platform
  binary : BinaryProbe := .present
  mkdirOK : Bool := true
  output : Output := .absent
  inputs : Member → Source := fun _ => .file
  layout : Layout := id
  readFaults : Member → Option ReadFault := fun _ => none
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
  ⟨outcome, .archive format body.entries sealed body.interrupted⟩

def package (attempt : Attempt) : Observation :=
  match preflight attempt with
  | .error issue => ⟨.failed issue, attempt.output⟩
  | .ok format => finish format (writeMembers format attempt.inputs attempt.layout attempt.readFaults inventory []) attempt.closeOK attempt.gzipCloseOK

theorem failed_preflight_preserves_output (attempt : Attempt) (issue : Issue)
    (failed : preflight attempt = .error issue) : (package attempt).output = attempt.output := by
  simp [package, failed]

theorem success_has_ordered_sealed_inventory (attempt : Attempt)
    (success : (package attempt).outcome = .packaged) :
    ∃ format entries, (package attempt).output = .archive format entries true none ∧
      entries.map Entry.member = inventory := by
  cases start : preflight attempt with
  | error issue => simp [package, start] at success
  | ok format =>
    cases issue : (writeMembers format attempt.inputs attempt.layout attempt.readFaults inventory []).issue with
    | none =>
      obtain ⟨entries, noFault⟩ := complete_body_has_planned_inventory _ _ _ _ _ _ issue
      exact ⟨format, _, by simp [package, start, finish, issue, noFault], entries⟩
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
