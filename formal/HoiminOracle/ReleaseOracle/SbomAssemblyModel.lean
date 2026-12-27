/- The release inventory has already been admitted. The validator reads each
   SBOM and its companion asset. Assembly then reopens the SBOM for its lock
   claim and later reopens both files for the manifest. Version identifiers
   stand for byte sequences; the model does not compute SHA-256. -/
namespace ReleaseOracle.SbomAssembly

inductive Claim | digest (value : Nat) | malformed (identity : Nat)
  deriving DecidableEq, Repr

inductive Asset | bytes (revision : Nat) | empty | absent | fifo
  deriving DecidableEq, Repr

structure Report where
  revision : Nat := 0
  graphOK : Bool := true
  lock : Option Claim := some (.digest 0)
  declaredAsset : Asset := .bytes 0
  deriving DecidableEq, Repr

inductive Document | json (report : Report) | badJson | empty | absent | fifo
  deriving DecidableEq, Repr

inductive FileKind | regular | absent | fifo
  deriving DecidableEq, Repr

inductive OpenResult | opened | rejected | waitingForWriter
  deriving DecidableEq, Repr

def openInput (kind : FileKind) (nonblocking := true) : OpenResult :=
  match kind with
  | .regular => .opened
  | .absent => .rejected
  | .fifo => if nonblocking then .rejected else .waitingForWriter

def FileKind.readable (kind : FileKind) : Bool := openInput kind == .opened

def Asset.kind : Asset → FileKind
  | .absent => .absent
  | .fifo => .fifo
  | _ => .regular

def Document.kind : Document → FileKind
  | .absent => .absent
  | .fifo => .fifo
  | _ => .regular

structure Pair where
  checkedReport : Document
  checkedAsset : Asset
  lockRead : Document
  hashedReport : Document
  hashedAsset : Asset
  reportPassedProbe : Bool := true
  assetPassedProbe : Bool := true
  deriving DecidableEq, Repr

inductive Error | invalidReport | unreadableLockClaim | differentLocks | unreadableHash | manifestMismatch
  | snapshotUnavailable | changedAfterValidation
  deriving DecidableEq, Repr

def validDocument (document : Document) (asset : Asset) : Bool :=
  document.kind.readable && asset.kind.readable && match document with
  | .json report =>
    report.graphOK && report.declaredAsset == asset &&
      match report.lock with | some (.digest _) => true | _ => false
  | _ => false

def sample : Document → Option Claim
  | .json report => report.lock
  | _ => none

def readPair (pair : Pair) : Except Error Claim :=
  if validDocument pair.checkedReport pair.checkedAsset then
    match sample pair.lockRead with
    | some claim => .ok claim
    | none => .error .unreadableLockClaim
  else .error .invalidReport

def readPairs : List Pair → Except Error (List Claim)
  | [] => .ok []
  | first :: rest =>
    match readPair first with
    | .error error => .error error
    | .ok claim => match readPairs rest with
      | .error error => .error error
      | .ok claims => .ok (claim :: claims)

def agreedClaim (claims : List Claim) : Option Claim :=
  match claims with
  | [] => none
  | first :: rest => if rest.all (· == first) then some first else none

def hashable (pair : Pair) : Bool :=
  pair.reportPassedProbe && pair.assetPassedProbe &&
    pair.hashedReport.kind.readable && pair.hashedAsset.kind.readable

def assemble (pairs : List Pair) : Except Error Claim :=
  match readPairs pairs with
  | .error error => .error error
  | .ok claims => match agreedClaim claims with
    | none => .error .differentLocks
    | some claim => if pairs.all hashable then .ok claim else .error .unreadableHash

def checkedVersions (pairs : List Pair) : List (Document × Asset) :=
  pairs.map fun pair => (pair.checkedReport, pair.checkedAsset)

def hashedVersions (pairs : List Pair) : List (Document × Asset) :=
  pairs.map fun pair => (pair.hashedReport, pair.hashedAsset)

def sampleFromValidation (pair : Pair) : Pair := { pair with
  lockRead := pair.checkedReport
  reportPassedProbe := pair.reportPassedProbe && pair.hashedReport != .empty
  assetPassedProbe := pair.assetPassedProbe && pair.hashedAsset != .empty }

def assembleBound (pairs : List Pair) : Except Error Claim :=
  match assemble (pairs.map sampleFromValidation) with
  | .error error => .error error
  | .ok agreed => if hashedVersions pairs = checkedVersions pairs then .ok agreed else .error .changedAfterValidation

def verifyBound (pairs : List Pair) (manifest : Option (List (Document × Asset))) : Except Error Claim := do
  let agreed ← assembleBound pairs
  if manifest = some (hashedVersions pairs) then return agreed
  else throw .manifestMismatch

/-- A canonical manifest is represented by the byte versions it records.
    ReleaseChecksum models the exact sort order and serialized rows. -/
def verifyManifest (pairs : List Pair) (manifest : Option (List (Document × Asset))) : Except Error Claim :=
  match assemble pairs with
  | .error error => .error error
  | .ok claim => if manifest = some (hashedVersions pairs) then .ok claim else .error .manifestMismatch

theorem verify_compares_the_hashed_versions (pairs : List Pair) (claim : Claim)
    (assembled : assemble pairs = .ok claim) (manifest : Option (List (Document × Asset))) :
    verifyManifest pairs manifest = .ok claim ↔ manifest = some (hashedVersions pairs) := by
  by_cases same : manifest = some (hashedVersions pairs) <;> simp [verifyManifest, assembled, same]

def stable (pair : Pair) : Prop :=
  pair.lockRead = pair.checkedReport ∧ pair.hashedReport = pair.checkedReport ∧
  pair.hashedAsset = pair.checkedAsset

def frozen (pair : Pair) : Pair := { pair with
  lockRead := pair.checkedReport
  hashedReport := pair.checkedReport
  hashedAsset := pair.checkedAsset
  reportPassedProbe := pair.checkedReport != .absent && pair.checkedReport != .empty
  assetPassedProbe := pair.checkedAsset != .absent && pair.checkedAsset != .empty
}

/-- The copy records the input bytes selected before validation. A listed
    file can disappear before it has been captured. -/
def capture (pairs : List Pair) : Except Error (List Pair) :=
  if pairs.any (fun pair => !pair.checkedReport.kind.readable || !pair.checkedAsset.kind.readable) then
    .error .snapshotUnavailable
  else .ok (pairs.map frozen)

theorem agreement_applies_to_every_claim (claims : List Claim) (claim : Claim)
    (agreed : agreedClaim claims = some claim) (observed : Claim) (member : observed ∈ claims) :
    observed = claim := by
  cases claims with
  | nil => simp [agreedClaim] at agreed
  | cons first rest =>
    by_cases allSame : rest.all (· == first)
    · have same : first = claim := by simpa [agreedClaim, allSame] using agreed
      rcases List.mem_cons.mp member with rfl | inRest
      · exact same
      · exact (beq_iff_eq.mp (List.all_eq_true.mp allSame observed inRest)).trans same
    · simp [agreedClaim, allSame] at agreed

theorem successful_samples_include_pair (pairs : List Pair) (claims : List Claim)
    (read : readPairs pairs = .ok claims) (pair : Pair) (member : pair ∈ pairs) :
    ∃ claim ∈ claims, readPair pair = .ok claim := by
  induction pairs generalizing claims with
  | nil => simp at member
  | cons first rest ih =>
    cases firstRead : readPair first with
    | error error => simp [readPairs, firstRead] at read
    | ok firstClaim =>
      cases restRead : readPairs rest with
      | error error => simp [readPairs, firstRead, restRead] at read
      | ok restClaims =>
        have same : firstClaim :: restClaims = claims := by
          simpa [readPairs, firstRead, restRead] using read
        subst claims
        rcases List.mem_cons.mp member with rfl | inRest
        · exact ⟨firstClaim, by simp, firstRead⟩
        · obtain ⟨claim, inClaims, sampled⟩ := ih restClaims restRead inRest
          exact ⟨claim, List.mem_cons_of_mem _ inClaims, sampled⟩

theorem accepted_observed_every_pair (pairs : List Pair) (claim : Claim)
    (accepted : assemble pairs = .ok claim) (pair : Pair) (member : pair ∈ pairs) :
    validDocument pair.checkedReport pair.checkedAsset = true ∧
      sample pair.lockRead = some claim ∧ hashable pair = true := by
  cases reads : readPairs pairs with
  | error error => simp [assemble, reads] at accepted
  | ok claims =>
    cases agreed : agreedClaim claims with
    | none => simp [assemble, reads, agreed] at accepted
    | some recorded =>
      by_cases allHashed : pairs.all hashable
      · have same : recorded = claim := by simpa [assemble, reads, agreed, allHashed] using accepted
        obtain ⟨found, observed, read⟩ := successful_samples_include_pair _ _ reads pair member
        have foundSame := (agreement_applies_to_every_claim _ _ agreed _ observed).trans same
        subst found
        have files := List.all_eq_true.mp allHashed pair member
        have checked : validDocument pair.checkedReport pair.checkedAsset = true := by
          by_cases approved : validDocument pair.checkedReport pair.checkedAsset
          · exact approved
          · simp [readPair, approved] at read
        have sampled : sample pair.lockRead = some claim := by
          cases observed : sample pair.lockRead <;> simp_all [readPair]
        exact ⟨checked, sampled, files⟩
      · simp [assemble, reads, agreed, allHashed] at accepted

theorem accepted_stable_inputs_bind_manifest (pairs : List Pair) (claim : Claim)
    (accepted : assemble pairs = .ok claim) (pair : Pair) (member : pair ∈ pairs)
    (unchanged : stable pair) :
    validDocument pair.hashedReport pair.hashedAsset = true ∧ sample pair.hashedReport = some claim := by
  obtain ⟨checked, sampled, _⟩ := accepted_observed_every_pair pairs claim accepted pair member
  rcases unchanged with ⟨lockRead, report, asset⟩
  simpa [report, asset, lockRead] using And.intro checked sampled

theorem accepted_bound_assembly_binds_every_pair (pairs : List Pair) (claim : Claim)
    (accepted : assembleBound pairs = .ok claim) (pair : Pair) (member : pair ∈ pairs) :
    validDocument pair.hashedReport pair.hashedAsset = true ∧ sample pair.hashedReport = some claim := by
  cases assembled : assemble (pairs.map sampleFromValidation) with
  | error error => simp [assembleBound, assembled] at accepted
  | ok claim' =>
    by_cases same : hashedVersions pairs = checkedVersions pairs
    · have equal : claim' = claim := by simpa [assembleBound, assembled, same] using accepted
      subst claim'
      have pairsEqual : pairs.map (fun p => (p.hashedReport, p.hashedAsset)) =
          pairs.map (fun p => (p.checkedReport, p.checkedAsset)) := same
      have pairEqual := List.map_inj_left.mp pairsEqual pair member
      have validated := accepted_stable_inputs_bind_manifest (pairs.map sampleFromValidation) claim assembled
        (sampleFromValidation pair) (List.mem_map_of_mem member)
        ⟨rfl, congrArg Prod.fst pairEqual, congrArg Prod.snd pairEqual⟩
      exact validated
    · simp [assembleBound, assembled, same] at accepted

theorem nonblocking_input_open_cannot_wait (kind : FileKind) :
    openInput kind ≠ .waitingForWriter := by
  cases kind <;> decide

theorem accepted_bound_assembly_reads_only_regular_inputs (pairs : List Pair) (claim : Claim)
    (accepted : assembleBound pairs = .ok claim) (pair : Pair) (member : pair ∈ pairs) :
    openInput pair.checkedReport.kind = .opened ∧ openInput pair.checkedAsset.kind = .opened ∧
      openInput pair.hashedReport.kind = .opened ∧ openInput pair.hashedAsset.kind = .opened := by
  cases assembled : assemble (pairs.map sampleFromValidation) with
  | error err => simp [assembleBound, assembled] at accepted
  | ok actual =>
    have ⟨valid, _, hashed⟩ := accepted_observed_every_pair _ actual assembled
      (sampleFromValidation pair) (List.mem_map_of_mem member)
    simp only [validDocument, sampleFromValidation, Bool.and_eq_true] at valid
    simp only [hashable, sampleFromValidation, Bool.and_eq_true] at hashed
    simpa [FileKind.readable] using
      And.intro valid.1.1 (And.intro valid.1.2 (And.intro hashed.1.2 hashed.2))

theorem accepted_snapshot_binds_every_captured_pair (inputs pairs : List Pair) (claim : Claim)
    (captured : capture inputs = .ok pairs) (accepted : assemble pairs = .ok claim)
    (pair : Pair) (member : pair ∈ pairs) :
    validDocument pair.hashedReport pair.hashedAsset = true ∧ sample pair.hashedReport = some claim := by
  have unchanged : stable pair := by
    unfold capture at captured
    split at captured
    · contradiction
    · have same := Except.ok.inj captured
      subst pairs
      obtain ⟨original, _, rfl⟩ := List.mem_map.mp member
      exact ⟨rfl, rfl, rfl⟩
  exact accepted_stable_inputs_bind_manifest pairs claim accepted pair member unchanged

def regularReport : Report := {}

def regular : Pair := ⟨.json regularReport, .bytes 0, .json regularReport, .json regularReport, .bytes 0, true, true⟩

def invalidGraphReport : Document := .json { regularReport with graphOK := false }
def malformedLockReport (identity : Nat) : Document := .json { regularReport with lock := some (.malformed identity) }

theorem accepted_bytes_can_differ_from_validated_report :
    assemble ({ regular with lockRead := invalidGraphReport, hashedReport := invalidGraphReport } ::
      List.replicate 5 regular) = .ok (.digest 0) := rfl

theorem shared_second_read_can_supply_invalid_lock_claim :
    assemble (List.replicate 6 { regular with lockRead := malformedLockReport 0 }) = .ok (.malformed 0) := rfl

theorem accepted_companion_can_differ_from_validated_asset :
    assemble ({ regular with hashedAsset := .bytes 1 } :: List.replicate 5 regular) = .ok (.digest 0) := rfl

theorem accepted_bytes_can_be_empty_after_positive_size_probe :
    assemble ({ regular with hashedAsset := .empty } :: List.replicate 5 regular) = .ok (.digest 0) := rfl

theorem verification_can_accept_changed_graph_with_matching_manifest :
    let pairs := { regular with hashedReport := invalidGraphReport } :: List.replicate 5 regular
    verifyManifest pairs (some (hashedVersions pairs)) = .ok (.digest 0) := rfl

end ReleaseOracle.SbomAssembly
