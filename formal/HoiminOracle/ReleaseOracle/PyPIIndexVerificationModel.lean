import ReleaseOracle.BuildAttestationStagingModel

namespace ReleaseOracle.PyPIIndexVerification

inductive Digest | original | updated
  deriving DecidableEq, Repr

/-- An attempt can record the local digest once. Later attempts reuse it. -/
def captureDigest (captured : Option Digest) (staged : Digest) : Option Digest :=
  captured.orElse (fun _ => some staged)

theorem retries_keep_first_capture (initial : Digest) (later : List Digest) :
    later.foldl captureDigest (some initial) = some initial := by
  induction later with
  | nil => rfl
  | cons next rest ih => simpa [List.foldl, captureDigest] using ih

/-- The index has one metadata row per expected wheel, with valid names and
    both expected statements. Signature, identity, and transport checks pass
    except for a possible mismatch with the downloaded distribution. -/
structure Wheel where
  reported : Digest := .original
  atInventory : Digest := .original
  downloaded : Digest := .original
  atDownloadCheck : Digest := .original
  statement : Digest := .original
  atStatementCheck : Digest := .original
  deriving DecidableEq, Repr

inductive Result
  | inventoryMismatch | downloadMismatch | subjectMismatch | distributionMismatch | verified
  deriving DecidableEq, Repr

inductive Operation
  | releaseMetadata | localDigest | download | downloadedDigest | provenance | verifyStatement | verifyBuild
  deriving DecidableEq, Repr

structure Observation where
  result : Result
  events : List (Operation × Nat)
  deriving DecidableEq, Repr

def resultFor (wheel : Wheel) (pin : Bool := true) : Result :=
  let bodyExpected := if pin then wheel.atInventory else wheel.atDownloadCheck
  let subjectExpected := if pin then wheel.atInventory else wheel.atStatementCheck
  if wheel.downloaded != bodyExpected then .downloadMismatch
  else if wheel.statement != subjectExpected then .subjectMismatch
  else if wheel.statement != wheel.downloaded then .distributionMismatch
  else .verified

theorem successful_wheel_checks_bind_download_and_subject (wheel : Wheel)
    (success : resultFor wheel = .verified) :
    wheel.downloaded = wheel.atInventory ∧ wheel.statement = wheel.atInventory := by
  by_cases body : wheel.downloaded = wheel.atInventory <;>
    by_cases subject : wheel.statement = wheel.atInventory <;>
    simp_all [resultFor]

def checkWheel (wheel : Wheel) (index : Nat) (pin : Bool) : Observation :=
  let laterRead : List (Operation × Nat) := if pin then [] else [(.localDigest, index)]
  let downloaded := [(.download, index), (.downloadedDigest, index)] ++ laterRead
  let provenance := downloaded ++ [(.provenance, index)] ++ laterRead
  let signature := provenance ++ [(.verifyStatement, index)]
  let result := resultFor wheel pin
  ⟨result, match result with
    | .downloadMismatch => downloaded
    | .subjectMismatch => provenance
    | .distributionMismatch => signature
    | .verified => signature ++ [(.verifyBuild, index), (.verifyStatement, index)]
    | .inventoryMismatch => []⟩

def checkWheels (wheels : List Wheel) (index : Nat) (pin : Bool) : Observation :=
  match wheels with
  | [] => ⟨.verified, []⟩
  | wheel :: rest =>
    let observed := checkWheel wheel index pin
    if observed.result = .verified then
      let later := checkWheels rest (index + 1) pin
      { later with events := observed.events ++ later.events }
    else observed

def localDigestReads (count : Nat) : List (Operation × Nat) :=
  (List.range count).map (fun index => (.localDigest, index))

def verify (wheels : List Wheel) (pin : Bool := true) : Observation :=
  let inventory := localDigestReads wheels.length ++ [(.releaseMetadata, 0)]
  if wheels.all (fun wheel => wheel.reported == wheel.atInventory) then
    let observed := checkWheels wheels 0 pin
    { observed with events := inventory ++ observed.events }
  else ⟨.inventoryMismatch, inventory⟩

theorem check_wheels_requires_each_success (wheels : List Wheel) (index : Nat)
    (success : (checkWheels wheels index true).result = .verified) :
    ∀ wheel ∈ wheels, resultFor wheel = .verified := by
  induction wheels generalizing index with
  | nil => simp
  | cons first rest ih =>
    by_cases accepted : resultFor first = .verified
    · simp [checkWheels, checkWheel, accepted] at success
      intro wheel member
      rcases List.mem_cons.mp member with same | later
      · simpa [same] using accepted
      · exact ih (index + 1) success wheel later
    · simp [checkWheels, checkWheel, accepted] at success

theorem verified_inventory_matches_download_and_subject
    (wheels : List Wheel) (success : (verify wheels).result = .verified) (wheel : Wheel)
    (member : wheel ∈ wheels) :
    wheel.reported = wheel.downloaded ∧ wheel.reported = wheel.statement := by
  cases good : wheels.all (fun entry => entry.reported == entry.atInventory) with
  | false => simp [verify, good] at success
  | true =>
    have inventory := (List.all_eq_true.mp good) wheel member
    have body := check_wheels_requires_each_success wheels 0 (by simpa [verify, good] using success) wheel member
    have reported : wheel.reported = wheel.atInventory := by simpa using inventory
    obtain ⟨downloaded, subject⟩ := successful_wheel_checks_bind_download_and_subject wheel body
    exact ⟨reported.trans downloaded.symm, reported.trans subject.symm⟩

def changesAfterInventory : Wheel := {
  downloaded := .updated, atDownloadCheck := .updated,
  statement := .updated, atStatementCheck := .updated
}

theorem rereading_can_accept_different_inventory_and_download :
    (verify [{}, changesAfterInventory, {}] false).result = .verified ∧
      changesAfterInventory.reported ≠ changesAfterInventory.downloaded := by decide

theorem pinning_rejects_the_historical_counterexample :
    (verify [{}, changesAfterInventory, {}]).result = .downloadMismatch := by decide

open ReleaseOracle.BuildAttestationStaging

inductive FileResult | verified | occupied | nonregular | distributionMismatch | waiting
  deriving DecidableEq, Repr

inductive FileCheck
  | openFile (operation : FileOperation) (entry : FileEntry)
  | record (operation : Operation × Nat)
  | matchSubject (actual expected : Digest)

structure FileObservation where
  result : FileResult
  events : List (Operation × Nat)
  peerChanged : Bool := false
  deriving DecidableEq, Repr

/-- Index file failures are terminal. The outer retry policy is entered only
    for an HTTP 404, which can occur when fetching metadata or file contents. -/
def checkFiles (policy : FilePolicy) : List FileCheck → FileObservation
  | [] => ⟨.verified, [], false⟩
  | .record operation :: rest =>
    let remaining := checkFiles policy rest
    { remaining with events := operation :: remaining.events }
  | .matchSubject actual expected :: rest =>
    if actual = expected then checkFiles policy rest else ⟨.distributionMismatch, [], false⟩
  | .openFile op entry :: rest =>
    match fileAccess policy op entry with
    | .advance => checkFiles policy rest
    | .refuse => ⟨if op == .create then .occupied else .nonregular, [], false⟩
    | .wait => ⟨.waiting, [], false⟩
    | .overwrite => { checkFiles policy rest with peerChanged := true }

structure IndexFiles where
  downloadName : FileEntry := .vacant
  buildRead : FileEntry := .regular
  buildBytes : Digest := .original
  bundleName : FileEntry := .vacant
  publishRead : FileEntry := .regular
  publishBytes : Digest := .original
  publishFirst : Bool := false

/-- The inventory, downloaded checksum and statement envelope already agree
    at initial comparison. Each signature checks the current distribution,
    including when the index lists the publish statement first. -/
def fileChecks (files : IndexFiles) (expected : Digest) (index : Nat) : List FileCheck :=
  let build := [.openFile .read files.buildRead, .record (.verifyStatement, index),
    .matchSubject files.buildBytes expected, .openFile .create files.bundleName,
    .record (.verifyBuild, index)]
  let publish := [.openFile .read files.publishRead, .record (.verifyStatement, index),
    .matchSubject files.publishBytes expected]
  [.record (.download, index), .openFile .create files.downloadName, .record (.downloadedDigest, index),
   .record (.provenance, index)] ++ if files.publishFirst then publish ++ build else build ++ publish

def indexFileChecks (wheels : List IndexFiles) (expected : Digest) : List FileCheck :=
  (localDigestReads wheels.length).map .record ++ [.record (.releaseMetadata, 0)] ++
    (wheels.zipIdx.flatMap fun (files, index) => fileChecks files expected index)

theorem file_checks_preserve_peer_and_finish (checks : List FileCheck) :
    (checkFiles guardedFiles checks).peerChanged = false ∧
      (checkFiles guardedFiles checks).result ≠ .waiting := by
  induction checks with
  | nil => simp [checkFiles]
  | cons first rest ih =>
    cases first with
    | record operation => exact ih
    | matchSubject actual expected =>
      by_cases same : actual = expected <;> simp_all [checkFiles]
    | openFile operation entry =>
      cases operation <;> cases entry <;> simp_all [checkFiles, fileAccess, guardedFiles]

theorem verified_checks_each_subject (policy : FilePolicy) (checks : List FileCheck)
    (actual expected : Digest) (member : .matchSubject actual expected ∈ checks)
    (verified : (checkFiles policy checks).result = .verified) : actual = expected := by
  induction checks with
  | nil => simp at member
  | cons first rest ih =>
    cases first with
    | record operation => exact ih (by simpa using member) (by simpa [checkFiles] using verified)
    | matchSubject seen wanted =>
      by_cases same : seen = wanted
      · rcases List.mem_cons.mp member with equal | later
        · injection equal with observed target
          exact observed.trans (same.trans target.symm)
        · exact ih later (by simpa [checkFiles, same] using verified)
      · simp [checkFiles, same] at verified
    | openFile operation entry =>
      cases access : fileAccess policy operation entry
      · exact ih (by simpa using member) (by simpa [checkFiles, access] using verified)
      · cases operation <;> simp [checkFiles, access] at verified
      · simp [checkFiles, access] at verified
      · exact ih (by simpa using member) (by simpa [checkFiles, access] using verified)

theorem verified_requires_matching_signature_bytes (files : IndexFiles) (expected : Digest)
    (index : Nat)
    (verified : (checkFiles guardedFiles (fileChecks files expected index)).result = .verified) :
    files.buildBytes = expected ∧ files.publishBytes = expected := by
  constructor <;> apply verified_checks_each_subject _ _ _ _ _ verified <;>
    cases order : files.publishFirst <;> simp [fileChecks, order]

end ReleaseOracle.PyPIIndexVerification
