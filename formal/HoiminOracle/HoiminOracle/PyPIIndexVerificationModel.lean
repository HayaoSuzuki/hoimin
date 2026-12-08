namespace HoiminOracle.PyPIIndexVerification

inductive Digest | original | updated
  deriving DecidableEq, Repr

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

def resultFor (wheel : Wheel) : Result :=
  if wheel.downloaded != wheel.atDownloadCheck then .downloadMismatch
  else if wheel.statement != wheel.atStatementCheck then .subjectMismatch
  else if wheel.statement != wheel.downloaded then .distributionMismatch
  else .verified

theorem successful_wheel_checks_bind_the_download (wheel : Wheel)
    (success : resultFor wheel = .verified) :
    wheel.downloaded = wheel.atDownloadCheck ∧ wheel.statement = wheel.atStatementCheck ∧
      wheel.statement = wheel.downloaded := by
  by_cases body : wheel.downloaded = wheel.atDownloadCheck <;>
    by_cases subject : wheel.statement = wheel.atStatementCheck <;>
    by_cases dist : wheel.statement = wheel.downloaded <;>
    simp_all [resultFor]

def checkWheel (wheel : Wheel) (index : Nat) : Observation :=
  let downloaded := [(.download, index), (.downloadedDigest, index), (.localDigest, index)]
  let provenance := downloaded ++ [(.provenance, index), (.localDigest, index)]
  let signature := provenance ++ [(.verifyStatement, index)]
  let result := resultFor wheel
  ⟨result, match result with
    | .downloadMismatch => downloaded
    | .subjectMismatch => provenance
    | .distributionMismatch => signature
    | .verified => signature ++ [(.verifyBuild, index), (.verifyStatement, index)]
    | .inventoryMismatch => []⟩

def checkWheels (wheels : List Wheel) (index : Nat) : Observation :=
  match wheels with
  | [] => ⟨.verified, []⟩
  | wheel :: rest =>
    let observed := checkWheel wheel index
    if observed.result = .verified then
      let later := checkWheels rest (index + 1)
      { later with events := observed.events ++ later.events }
    else observed

def verify (wheels : List Wheel) : Observation :=
  let inventory := (.releaseMetadata, 0) :: (List.range wheels.length).map (fun index => (.localDigest, index))
  if wheels.all (fun wheel => wheel.reported == wheel.atInventory) then
    let observed := checkWheels wheels 0
    { observed with events := inventory ++ observed.events }
  else ⟨.inventoryMismatch, inventory⟩

theorem check_wheels_requires_each_success (wheels : List Wheel) (index : Nat)
    (success : (checkWheels wheels index).result = .verified) :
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

theorem verified_inventory_matches_download_when_local_bytes_stay_stable
    (wheels : List Wheel) (success : (verify wheels).result = .verified) (wheel : Wheel)
    (member : wheel ∈ wheels) (stable : wheel.atInventory = wheel.atDownloadCheck) :
    wheel.reported = wheel.downloaded := by
  cases good : wheels.all (fun entry => entry.reported == entry.atInventory) with
  | false => simp [verify, good] at success
  | true =>
    have inventory := (List.all_eq_true.mp good) wheel member
    have body := check_wheels_requires_each_success wheels 0 (by simpa [verify, good] using success) wheel member
    have reported : wheel.reported = wheel.atInventory := by simpa using inventory
    have downloaded := (successful_wheel_checks_bind_the_download wheel body).1
    exact reported.trans (stable.trans downloaded.symm)

def changesAfterInventory : Wheel := {
  downloaded := .updated, atDownloadCheck := .updated,
  statement := .updated, atStatementCheck := .updated
}

theorem verified_can_observe_different_inventory_and_download :
    (verify [{}, changesAfterInventory, {}]).result = .verified ∧
      changesAfterInventory.reported ≠ changesAfterInventory.downloaded := by decide

end HoiminOracle.PyPIIndexVerification
