import ReleaseOracle.PyPIPublicationModel

namespace ReleaseOracle.PyPIUploadTransport

open PyPIPublication (Files Result)

/-- The outcomes of one request with a given filename. A retryable response
    and an exception delivered by the transport have separate retry behavior. -/
inductive Effect
  | accepted | refused | unavailable | storedThenUnavailable | lostBeforeStore | lostAfterStore
  deriving DecidableEq, Repr

inductive Signal | accepted | refused | duplicate | unavailable | connectionError
  deriving DecidableEq, Repr

structure Observation where
  files : Files
  result : Result
  requests : List (Nat × Signal) := []

def store (files : Files) (wheel : Nat) : Files := PyPIPublication.store files ⟨wheel, 0, .acknowledged⟩

/-- An already accepted filename is refused. The service double checks that
    before applying a response script for an otherwise absent filename. -/
def request (files : Files) (wheel : Nat) (effect : Effect) : Files × Signal :=
  if (files wheel).isSome then (files, .duplicate)
  else match effect with
  | .accepted => (store files wheel, .accepted)
  | .refused => (files, .refused)
  | .unavailable => (files, .unavailable)
  | .storedThenUnavailable => (store files wheel, .unavailable)
  | .lostBeforeStore => (files, .connectionError)
  | .lostAfterStore => (store files wheel, .connectionError)

def send (wheel : Nat) (files : Files) (effects : List Effect) : Nat → Observation
  | 0 => ⟨files, .requestFailed, []⟩
  | fuel + 1 =>
    let (retained, signal) := request files wheel (effects.head?.getD .accepted)
    let observed : Observation := match signal with
      | .accepted => ⟨retained, .completed, []⟩
      | .duplicate => ⟨retained, .duplicate, []⟩
      | .unavailable => send wheel retained effects.tail fuel
      | .refused | .connectionError => ⟨retained, .requestFailed, []⟩
    { observed with requests := (wheel, signal) :: observed.requests }

def requestLimit : Nat := 5

def upload (limit : Nat) (files : Files) : List (Nat × List Effect) → Observation
  | [] => ⟨files, .completed, []⟩
  | (wheel, effects) :: rest =>
    let sent := send wheel files effects limit
    if sent.result = .completed then
      let later := upload limit sent.files rest
      { later with requests := sent.requests ++ later.requests }
    else sent

/-- The caller has the full local release. Every listed remote file must
    belong to it and pass digest, download and attestation checks before the
    caller queues the filenames missing from that listing. -/
def repairPlan (required visible : List Nat) (verified : Nat → Bool) : Option (List Nat) :=
  if visible ≠ [] ∧ visible.Nodup ∧ visible.all (fun wheel => required.contains wheel && verified wheel) then
    some (required.filter fun wheel => !visible.contains wheel)
  else none

theorem repair_plan_uses_only_names_missing_from_the_listing (required visible planned : List Nat)
    (verified : Nat → Bool) (eligible : repairPlan required visible verified = some planned)
    (wheel : Nat) (selected : wheel ∈ planned) : wheel ∈ required ∧ wheel ∉ visible := by
  unfold repairPlan at eligible
  split at eligible
  · have same := Option.some.inj eligible
    subst planned
    simpa using selected
  · contradiction

theorem repair_plan_requires_verified_existing_files (required visible planned : List Nat)
    (verified : Nat → Bool) (eligible : repairPlan required visible verified = some planned)
    (wheel : Nat) (present : wheel ∈ visible) : verified wheel = true := by
  unfold repairPlan at eligible
  split at eligible
  · rename_i admissible
    have checked := List.all_eq_true.mp admissible.2.2 wheel present
    cases result : verified wheel <;> simp_all
  · contradiction

/-- The batch sees the distributions at `twine check`, and the sidecars that
    are present later when `twine upload --attestations` prepares its inputs. -/
inductive LocalInput
  | complete | invalidMetadata | invalidDescription | noAttestations | malformedAttestation | publishOnly
  deriving DecidableEq, Repr

inductive Preparation | checkRejected | uploadRejected | ready
  deriving DecidableEq, Repr

def prepare (inputs : List LocalInput) : Preparation :=
  if inputs.any (fun input => input == .invalidMetadata || input == .invalidDescription) then .checkRejected
  else if inputs.any (fun input => input == .noAttestations || input == .malformedAttestation) then .uploadRejected
  else .ready

def uploadAfterPreparation (limit : Nat) (files : Files) (inputs : List LocalInput)
    (plan : List (Nat × List Effect)) : Observation :=
  if prepare inputs = .ready then upload limit files plan else ⟨files, .requestFailed, []⟩

theorem rejected_preparation_preserves_index (limit : Nat) (files : Files) (inputs : List LocalInput)
    (plan : List (Nat × List Effect)) (rejected : prepare inputs ≠ .ready) :
    uploadAfterPreparation limit files inputs plan = ⟨files, .requestFailed, []⟩ := by
  simp [uploadAfterPreparation, rejected]

theorem publish_only_attestation_permits_local_preparation :
    prepare [.complete, .complete, .publishOnly] = .ready := by decide

theorem two_present_wheels_can_complete_an_upload :
    let result := uploadAfterPreparation requestLimit (fun _ => none) [.complete, .complete]
      [(0, [.accepted]), (1, [.accepted])]
    result.result = .completed ∧ result.files 0 = some 0 ∧
      result.files 1 = some 0 ∧ result.files 2 = none := by decide

theorem send_respects_attempt_limit (wheel : Nat) (files : Files) (effects : List Effect) (limit : Nat) :
    (send wheel files effects limit).requests.length ≤ limit := by
  induction limit generalizing files effects with
  | zero => simp [send]
  | succ limit ih =>
    cases issued : request files wheel (effects.head?.getD .accepted) with
    | mk retained signal =>
      cases signal <;> simp [send, issued, Nat.succ_le_succ_iff]
      exact ih retained effects.tail

theorem send_refuses_an_existing_filename (wheel : Nat) (files : Files) (effects : List Effect) (limit : Nat)
    (existing : (files wheel).isSome = true) :
    send wheel files effects (limit + 1) = ⟨files, .duplicate, [(wheel, .duplicate)]⟩ := by
  simp [send, request, existing]

theorem stored_server_error_can_lead_to_duplicate (wheel : Nat) (files : Files) (effects : List Effect)
    (available : (files wheel).isSome = false) :
    send wheel files (.storedThenUnavailable :: effects) requestLimit =
      ⟨store files wheel, .duplicate, [(wheel, .unavailable), (wheel, .duplicate)]⟩ := by
  have stored : ((store files wheel) wheel).isSome = true := by simp [store, PyPIPublication.store]
  simp [requestLimit, send, request, available, stored]

end ReleaseOracle.PyPIUploadTransport
