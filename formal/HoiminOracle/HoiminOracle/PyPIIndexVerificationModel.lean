namespace HoiminOracle.PyPIIndexVerification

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

end HoiminOracle.PyPIIndexVerification
