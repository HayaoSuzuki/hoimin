import HoiminOracle.SmokeReportWireModel

namespace HoiminOracle.SmokeArtifact

open HoiminOracle.SmokeReportWire (ReportFilePlan observeReportFile)

inductive Digest | original | replacement
  deriving DecidableEq, Repr

inductive Kind | archive | linuxArchive | wheel | abiWheel
  deriving DecidableEq, Repr

inductive Use | extract | elf | metadata | auditwheel | uvx | pip | execute | report
  deriving DecidableEq, Repr

inductive Receipt | standalone | validated (digest : Digest) | invalidManifest | missingAsset
  deriving DecidableEq, Repr

def pipeline : Kind → List Use
  | .archive => [.extract, .execute, .report]
  | .linuxArchive => [.extract, .elf, .execute, .report]
  | .wheel => [.metadata, .uvx, .pip, .execute, .report]
  | .abiWheel => [.metadata, .auditwheel, .uvx, .pip, .execute, .report]

def authorize (receipt : Receipt) (captured : Option Digest) : Option Digest :=
  match receipt with
  | .standalone => captured
  | .validated expected => if captured = some expected then captured else none
  | .invalidManifest | .missingAsset => none

theorem release_authorization_requires_the_approved_digest (expected observed : Digest)
    (captured : Option Digest) (authorized : authorize (.validated expected) captured = some observed) :
    captured = some expected ∧ observed = expected := by
  by_cases equal : captured = some expected <;> simp_all [authorize]

abbrev Edit := Use × Option Digest
abbrev Trace := List (Use × Option Digest)

def preservedTrace (kind : Kind) (captured : Digest) : Trace :=
  (pipeline kind).map (·, some captured)

theorem every_use_reads_the_captured_digest
    (kind : Kind) (captured : Digest) (use : Use) (observed : Option Digest)
    (consumed : (use, observed) ∈ preservedTrace kind captured) :
    observed = some captured := by
  obtain ⟨_, _, equality⟩ := List.mem_map.mp consumed
  exact (congrArg Prod.snd equality).symm

private def readsMutableFile (source installed : Option Digest) (edits : List Edit) :
    List Use → Trace
  | [] => []
  | use :: rest =>
    let source := ((edits.find? (fun edit => edit.1 == use)).map Prod.snd).getD source
    let observed := if use == .execute || use == .elf then installed else source
    let installed := if use == .extract || use == .pip then observed else installed
    (use, observed) :: readsMutableFile source installed edits rest

def evaluate (kind : Kind) (receipt : Receipt) (source : Option Digest) (edits : List Edit)
    (preserve := true) : Option Trace :=
  (authorize receipt source).map fun captured =>
    if preserve then preservedTrace kind captured
    else readsMutableFile source none edits (pipeline kind)

theorem successful_smoke_verification_and_reporting_use_the_approved_bytes
    (kind : Kind) (expected : Digest) (source : Option Digest) (edits : List Edit)
    (trace : Trace) (success : evaluate kind (.validated expected) source edits = some trace) :
    source = some expected ∧ trace = preservedTrace kind expected := by
  by_cases equal : source = some expected <;> simp_all [evaluate, authorize]

structure InputFiles where
  artifact : ReportFilePlan := {}
  manifest : ReportFilePlan := {}

def capturedArtifact (files : InputFiles) (source : Option Digest) (reopen := false) : Option Digest :=
  match observeReportFile files.artifact false reopen with
  | .matchingBytes => source
  | .differentBytes => some .replacement
  | _ => none

def capturedReceipt (files : InputFiles) (receipt : Receipt) (reopen := false) : Receipt :=
  match receipt with
  | .standalone => .standalone
  | _ => match observeReportFile files.manifest false reopen with
    | .matchingBytes => receipt
    | _ => .invalidManifest

def evaluateOpened (kind : Kind) (receipt : Receipt) (source : Option Digest) (edits : List Edit)
    (files : InputFiles) (preserve := true) (reopen := false) : Option Trace :=
  evaluate kind (capturedReceipt files receipt reopen) (capturedArtifact files source reopen) edits preserve

def blockingWaitsForWriter (files : InputFiles) (receipt : Receipt) (source : Option Digest) : Bool :=
  observeReportFile files.artifact true == .waitingForWriter ||
    ((capturedArtifact files source).isSome && receipt != .standalone &&
      observeReportFile files.manifest true == .waitingForWriter)

theorem standalone_smoke_is_independent_of_the_manifest_path
    (kind : Kind) (source : Option Digest) (edits : List Edit) (artifact before after : ReportFilePlan) :
    evaluateOpened kind .standalone source edits ⟨artifact, before⟩ =
      evaluateOpened kind .standalone source edits ⟨artifact, after⟩ := rfl

theorem release_smoke_rejects_a_nonregular_opened_manifest
    (kind : Kind) (expected : Digest) (source : Option Digest) (edits : List Edit) (files : InputFiles)
    (nonRegular : observeReportFile files.manifest = .nonRegular) :
    evaluateOpened kind (.validated expected) source edits files = none := by
  simp [evaluateOpened, capturedReceipt, nonRegular, evaluate, authorize]

theorem release_smoke_requires_a_matching_artifact_and_manifest
    (kind : Kind) (expected : Digest) (source : Option Digest) (edits : List Edit)
    (files : InputFiles) (trace : Trace)
    (accepted : evaluateOpened kind (.validated expected) source edits files = some trace) :
    observeReportFile files.manifest = .matchingBytes ∧ capturedArtifact files source = some expected := by
  cases manifest : observeReportFile files.manifest <;>
    simp [evaluateOpened, capturedReceipt, manifest, evaluate, authorize] at accepted ⊢
  obtain ⟨_, ⟨matching, _⟩, _⟩ := accepted
  exact matching

inductive EntryPoint | wheel | archive | exerciseCli
  deriving DecidableEq

inductive AssertionMode | enabled | optimized | optimizedWithoutDocstrings
  deriving DecidableEq

def enterSmoke (entry : EntryPoint) (mode : AssertionMode) (check := true) : Option EntryPoint :=
  if !check || mode == .enabled then some entry else none

theorem smoke_entry_requires_enabled_assertions (entry observed : EntryPoint) (mode : AssertionMode)
    (admitted : enterSmoke entry mode = some observed) : mode = .enabled ∧ entry = observed := by
  cases mode <;> simp_all [enterSmoke]

theorem all_smoke_entries_can_start_when_assertions_are_enabled (entry : EntryPoint) :
    enterSmoke entry .enabled = some entry := rfl

end HoiminOracle.SmokeArtifact
