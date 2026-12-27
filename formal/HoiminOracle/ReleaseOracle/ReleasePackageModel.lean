/- The model records completed archive members and the current member's
   persisted bytes if reading its data fails. Late close faults happen after
   the archive or gzip stream writes its final bytes. -/
namespace ReleaseOracle.ReleasePackage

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

inductive StoredKind
  | file | emptyFile | shortFile (written : Nat) | grownFile (written : Nat)
  | directory | link | hardLink (target : Member)
  deriving DecidableEq, Repr

structure Entry where
  member : Member
  kind : StoredKind
  forcedExecutableMode : Bool
  deriving DecidableEq, Repr

inductive ReadError | ioError | prematureEOF
  deriving DecidableEq, Repr

inductive Issue | invalidVersion | unknownPlatform | missingExecutable | emptyExecutable
  | mkdirFailed | openFailed | missingMember (member : Member) | directoryMember (member : Member)
  | readFailed (member : Member) (error : ReadError) | closeFailed | gzipCloseFailed | candidateMismatch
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

inductive ReadEvent
  | duringRead (written additionalUnread : Nat)
  | prematureEOF (written additionalUnread : Nat)
  | eofProbeError (size : Nat)
  | grows (sampled additionalGrowth : Nat)

/-- A class with distinct members represents distinct input paths to the same
    regular file, with a nonzero inode and a link count greater than one. -/
abbrev Layout := Member → Member

def StoredKind.regular : StoredKind → Bool
  | .file | .emptyFile | .grownFile _ => true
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

inductive CopyResult
  | copied (kind : StoredKind)
  | failed (error : ReadError) (written sourceSize : Nat)

def tarCopyChunkSize : Nat := 16384

def copyMember (format : Format) (kind : StoredKind) (event : Option ReadEvent) : CopyResult :=
  match format, kind, event with
  | _, .file, some (.duringRead written rest) => .failed .ioError written (written + 1 + rest)
  | .tarGz, .file, some (.prematureEOF available rest) =>
    .failed .prematureEOF (available - available % tarCopyChunkSize) (available + 1 + rest)
  | .zip, .file, some (.prematureEOF written _) => .copied (.shortFile written)
  | .zip, .file, some (.eofProbeError size) => .failed .ioError size size
  | .zip, .emptyFile, some (.eofProbeError 0) => .failed .ioError 0 0
  | format, .file, some (.grows sampled extra) =>
    .copied (.grownFile (if format = .zip then sampled + 1 + extra else sampled))
  | format, .emptyFile, some (.grows 0 extra) =>
    .copied (.grownFile (if format = .zip then 1 + extra else 0))
  | _, _, _ => .copied kind

def interruptedEntry (format : Format) (member : Member) (written sourceSize : Nat) : InterruptedEntry :=
  ⟨member, written, if format = .zip then written else sourceSize⟩

def writeMembers (format : Format) (sources : Member → Source) (layout : Layout)
    (faults : Member → Option ReadEvent) : List Member → List Entry → Body
  | [], _ => ⟨[], none, none⟩
  | member :: rest, prior =>
    match writeMember format member (sources member) (previousData layout member prior) with
    | .error issue => ⟨[], some issue, none⟩
    | .ok entry =>
      match copyMember format entry.kind (faults entry.member) with
      | .failed error written size => ⟨[], some (.readFailed member error), some (interruptedEntry format member written size)⟩
      | .copied kind =>
        let stored := { entry with kind }
        let tail := writeMembers format sources layout faults rest (prior ++ [stored])
        ⟨stored :: tail.entries, tail.issue, tail.interrupted⟩

theorem failed_tar_copy_leaves_unread_bytes (kind : StoredKind) (fault : Option ReadEvent)
    (error : ReadError) (written size : Nat)
    (failed : copyMember .tarGz kind fault = .failed error written size) : written < size := by
  cases kind <;> cases fault with
  | none => simp [copyMember] at failed
  | some fault =>
    cases fault <;> simp [copyMember] at failed
    all_goals first | omega | split at failed <;> simp_all

theorem tar_premature_eof_discards_only_short_read (available unread : Nat) :
    ∃ retained, copyMember .tarGz .file (some (.prematureEOF available unread)) =
        .failed .prematureEOF retained (available + 1 + unread) ∧
      retained ≤ available ∧ available < retained + tarCopyChunkSize := by
  refine ⟨available - available % tarCopyChunkSize, rfl, Nat.sub_le .., ?_⟩
  have small := Nat.mod_lt available (by decide : 0 < tarCopyChunkSize)
  omega

theorem tar_does_not_probe_eof (kind : StoredKind) (size : Nat) :
    copyMember .tarGz kind (some (.eofProbeError size)) = .copied kind := by
  cases kind <;> rfl

theorem grown_file_uses_format_bound (sampled extra : Nat) :
    let kind := if sampled = 0 then StoredKind.emptyFile else StoredKind.file
    copyMember .tarGz kind (some (.grows sampled extra)) = .copied (.grownFile sampled) ∧
      copyMember .zip kind (some (.grows sampled extra)) = .copied (.grownFile (sampled + 1 + extra)) := by
  cases sampled <;> exact ⟨rfl, rfl⟩

theorem growth_does_not_change_tar_hard_link (target : Member) (sampled extra : Nat) :
    copyMember .tarGz (.hardLink target) (some (.grows sampled extra)) = .copied (.hardLink target) := rfl

theorem copied_hard_link_keeps_target (format : Format) (kind : StoredKind) (fault : Option ReadEvent)
    (target : Member) (copied : copyMember format kind fault = .copied (.hardLink target)) :
    kind = .hardLink target := by
  cases format <;> cases kind <;> cases fault with
  | none => simp_all [copyMember]
  | some fault => cases fault <;> simp_all [copyMember] <;> try (split at copied <;> simp_all)

theorem member_identity (format : Format) (member : Member) (source : Source) (target : Option Member) (entry : Entry)
    (written : writeMember format member source target = .ok entry) : entry.member = member := by
  cases source <;> cases format <;> simp [writeMember] at written <;> cases written <;> rfl

theorem forced_mode_only_for_tar_executable (format : Format) (member : Member)
    (source : Source) (target : Option Member) (entry : Entry) (written : writeMember format member source target = .ok entry) :
    entry.forcedExecutableMode = (format == .tarGz && member == .executable) := by
  cases source <;> cases format <;> simp [writeMember] at written <;> cases written <;> rfl

theorem written_entries_form_prefix (format : Format) (sources : Member → Source)
    (layout : Layout) (faults : Member → Option ReadEvent) (plan : List Member) (prior : List Entry) :
    ∃ suffix, ((writeMembers format sources layout faults plan prior).entries.map Entry.member) ++ suffix = plan := by
  induction plan generalizing prior with
  | nil => exact ⟨[], rfl⟩
  | cons member rest ih =>
    cases written : writeMember format member (sources member) (previousData layout member prior) with
    | error issue => exact ⟨member :: rest, by simp [writeMembers, written]⟩
    | ok entry =>
      have identity := member_identity _ _ _ _ _ written
      subst member
      cases copied : copyMember format entry.kind (faults entry.member) with
      | failed error count size => exact ⟨entry.member :: rest, by simp [writeMembers, written, copied]⟩
      | copied kind =>
        obtain ⟨suffix, kept⟩ := ih (prior ++ [{ entry with kind }])
        exact ⟨suffix, by simp [writeMembers, written, copied, kept]⟩

theorem complete_body_has_planned_inventory (format : Format) (sources : Member → Source)
    (layout : Layout) (faults : Member → Option ReadEvent) (plan : List Member) (prior : List Entry)
    (complete : (writeMembers format sources layout faults plan prior).issue = none) :
    let body := writeMembers format sources layout faults plan prior
    body.entries.map Entry.member = plan ∧ body.interrupted = none := by
  induction plan generalizing prior with
  | nil => exact ⟨rfl, rfl⟩
  | cons member rest ih =>
    cases written : writeMember format member (sources member) (previousData layout member prior) with
    | error issue => simp [writeMembers, written] at complete
    | ok entry =>
      have identity := member_identity _ _ _ _ _ written
      subst member
      cases copied : copyMember format entry.kind (faults entry.member) with
      | failed error count size => simp [writeMembers, written, copied] at complete
      | copied kind =>
        have tail : (writeMembers format sources layout faults rest (prior ++ [{ entry with kind }])).issue = none := by
          simpa [writeMembers, written, copied] using complete
        obtain ⟨names, noFault⟩ := ih _ tail
        simp [writeMembers, written, copied, names, noFault]

theorem interrupted_member_follows_complete_entries (format : Format) (sources : Member → Source)
    (layout : Layout) (faults : Member → Option ReadEvent) (plan : List Member) (prior : List Entry)
    (fragment : InterruptedEntry) (interrupted : (writeMembers format sources layout faults plan prior).interrupted = some fragment) :
    let body := writeMembers format sources layout faults plan prior
    (∃ suffix, body.entries.map Entry.member ++ fragment.member :: suffix = plan) ∧
      (∃ error, body.issue = some (.readFailed fragment.member error)) ∧
      (if format = .zip then fragment.written = fragment.declaredSize else fragment.written < fragment.declaredSize) := by
  induction plan generalizing prior with
  | nil => simp [writeMembers] at interrupted
  | cons member rest ih =>
    cases written : writeMember format member (sources member) (previousData layout member prior) with
    | error issue => simp [writeMembers, written] at interrupted
    | ok entry =>
      have identity := member_identity _ _ _ _ _ written
      subst member
      cases copied : copyMember format entry.kind (faults entry.member) with
      | failed error count size =>
        have same : interruptedEntry format entry.member count size = fragment := by
          simpa [writeMembers, written, copied] using interrupted
        subst fragment
        refine ⟨⟨rest, ?_⟩, ⟨error, ?_⟩, ?_⟩
        · simp [writeMembers, written, copied, interruptedEntry]
        · simp [writeMembers, written, copied, interruptedEntry]
        · cases format with
          | zip => simp [interruptedEntry]
          | tarGz => simpa [interruptedEntry] using failed_tar_copy_leaves_unread_bytes _ _ _ _ _ copied
      | copied kind =>
        have tail : (writeMembers format sources layout faults rest (prior ++ [{ entry with kind }])).interrupted = some fragment := by
          simpa [writeMembers, written, copied] using interrupted
        obtain ⟨⟨suffix, names⟩, issue, bytes⟩ := ih _ tail
        exact ⟨⟨suffix, by simp [writeMembers, written, copied, names]⟩,
          by simpa [writeMembers, written, copied] using issue, bytes⟩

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
    (layout : Layout) (faults : Member → Option ReadEvent) (plan : List Member) (prior : List Entry) :
    linksPointBackward layout prior (writeMembers format sources layout faults plan prior).entries := by
  induction plan generalizing prior with
  | nil => trivial
  | cons member rest ih =>
    cases written : writeMember format member (sources member) (previousData layout member prior) with
    | error issue => simp [writeMembers, written, linksPointBackward]
    | ok entry =>
      have identity := member_identity _ _ _ _ _ written
      subst member
      cases copied : copyMember format entry.kind (faults entry.member) with
      | failed error count size => simp [writeMembers, written, copied, linksPointBackward]
      | copied kind =>
        simp only [writeMembers, written, copied, linksPointBackward]
        refine ⟨?_, ih (prior ++ [{ entry with kind }])⟩
        intro target linked
        have found := (hard_link_requires_planned_target _ _ _ _ _ _ written (copied_hard_link_keeps_target _ _ _ _ (linked ▸ copied))).2
        unfold previousData at found
        cases search : prior.find? (fun earlier => earlier.kind.regular &&
            layout earlier.member == layout entry.member && earlier.member != entry.member) with
        | none => simp [search] at found
        | some earlier =>
          have name : earlier.member = target := by simpa [search] using found
          have matched := List.find?_some search
          obtain ⟨regular, identity⟩ := Bool.and_eq_true_iff.mp (Bool.and_eq_true_iff.mp matched).1
          exact ⟨earlier, List.mem_of_find?_eq_some search, name, regular,
            beq_iff_eq.mp identity⟩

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
    (faults : Member → Option ReadEvent) (plan : List Member) (prior : List Entry) :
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
  readEvents : Member → Option ReadEvent := fun _ => none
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
  | .ok format => finish format (writeMembers format attempt.inputs attempt.layout attempt.readEvents inventory []) attempt.closeOK attempt.gzipCloseOK

/-- The verification result compares member names and fingerprints with the
    earlier source reads. An error while preparing, writing, closing, checking,
    or installing the private candidate leaves the published path untouched. -/
def installCandidate (prior : Output) (candidate : Observation)
    (verified : Bool) (replacementOK : Bool) : Observation :=
  match candidate.outcome with
  | .failed issue => ⟨.failed issue, prior⟩
  | .packaged =>
    if !verified then ⟨.failed .candidateMismatch, prior⟩
    else if !replacementOK then ⟨.failed .openFailed, prior⟩
    else candidate

theorem install_failure_preserves_output (prior : Output) (candidate : Observation)
    (verified replacementOK : Bool) (issue : Issue)
    (failed : (installCandidate prior candidate verified replacementOK).outcome = .failed issue) :
    (installCandidate prior candidate verified replacementOK).output = prior := by
  cases status : candidate.outcome <;> cases verified <;> cases replacementOK <;>
    simp_all [installCandidate]

theorem installed_archive_requires_approval (prior : Output) (candidate : Observation)
    (verified replacementOK : Bool)
    (accepted : (installCandidate prior candidate verified replacementOK).outcome = .packaged) :
    verified = true ∧ replacementOK = true ∧ candidate.outcome = .packaged ∧
      (installCandidate prior candidate verified replacementOK).output = candidate.output := by
  cases status : candidate.outcome <;> cases verified <;> cases replacementOK <;>
    simp_all [installCandidate]

/-- Outcomes calculated for the modeled baseline captured before archive
    reads. Growth omitted by TAR still matches that baseline. -/
def matchesBaseline (attempt : Attempt) : Output → Bool
  | .archive format entries true none =>
    entries.map Entry.member == inventory &&
      entries.all (fun entry => match entry.kind with
        | .shortFile _ | .directory => false
        | .grownFile _ => format == .tarGz
        | .link => entry.member != .executable
        | .emptyFile => entry.member != .executable
        | _ => true) &&
      attempt.inputs .executable != .empty
  | _ => false

def stagedPackage (attempt : Attempt) : Observation :=
  let candidate := package attempt
  installCandidate attempt.output candidate (matchesBaseline attempt candidate.output) true

structure ArchiveFileAccess where
  sourceFIFO : Bool := false
  sourceBecomesFIFO : Bool := false
  occupiedDraft : Bool := false
  draftFIFO : Bool := false
  deriving Repr

inductive ArchiveAccessOutcome
  | result (outcome : Outcome) | sourceNotRegular | occupiedDraft | draftNotRegular | waitingForWriter
  deriving DecidableEq, Repr

structure ArchiveAccessResult where
  outcome : ArchiveAccessOutcome
  published : Output
  peerChanged : Bool
  deriving DecidableEq, Repr

/-- An occupied draft names a peer's file. A change to the source pathname
    after its descriptor is open affects only a reader that opens it again. -/
def guardedPackage (attempt : Attempt) (files : ArchiveFileAccess)
    (nonblocking := true) (exclusiveDraft := true) (sameHandle := true) : ArchiveAccessResult :=
  if files.occupiedDraft && exclusiveDraft then ⟨.occupiedDraft, attempt.output, false⟩
  else
    let peerChanged := files.occupiedDraft
    if files.sourceFIFO || (files.sourceBecomesFIFO && !sameHandle) then
      ⟨if nonblocking then .sourceNotRegular else .waitingForWriter, attempt.output, peerChanged⟩
    else
      let candidate := package attempt
      match candidate.outcome with
      | .failed issue => ⟨.result (.failed issue), attempt.output, peerChanged⟩
      | .packaged =>
        if files.draftFIFO then
          ⟨if nonblocking then .draftNotRegular else .waitingForWriter, attempt.output, peerChanged⟩
        else
          let installed := installCandidate attempt.output candidate
            (matchesBaseline attempt candidate.output) true
          ⟨.result installed.outcome, installed.output, peerChanged⟩

theorem guarded_package_returns_and_keeps_peer (attempt : Attempt) (files : ArchiveFileAccess) :
    let result := guardedPackage attempt files
    result.outcome ≠ .waitingForWriter ∧ result.peerChanged = false := by
  rcases files with ⟨source, replaced, occupied, readback⟩
  cases body : (package attempt).outcome <;>
    cases source <;> cases occupied <;> cases readback <;> simp_all [guardedPackage]

theorem guarded_package_refusal_keeps_previous (attempt : Attempt) (files : ArchiveFileAccess)
    (refused : (guardedPackage attempt files).outcome ≠ .result .packaged) :
    (guardedPackage attempt files).published = attempt.output := by
  rcases files with ⟨source, replaced, occupied, readback⟩
  cases body : (package attempt).outcome <;>
    cases source <;> cases occupied <;> cases readback <;>
    simp_all [guardedPackage, installCandidate]
  by_cases agrees : matchesBaseline attempt (package attempt).output <;> simp_all

theorem replacement_after_source_open_preserves_installation (attempt : Attempt)
    (files : ArchiveFileAccess) :
    guardedPackage attempt { files with sourceBecomesFIFO := true } =
      guardedPackage attempt files := by
  simp [guardedPackage]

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
    cases issue : (writeMembers format attempt.inputs attempt.layout attempt.readEvents inventory []).issue with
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

end ReleaseOracle.ReleasePackage
