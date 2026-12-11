import HoiminOracle.PyPIPropagationModel
import HoiminOracle.PyPIIndexVerificationModel
import Lean.Data.Json

open HoiminOracle.PyPIPropagation
open Lean (Json toJson)

private abbrev Operation := HoiminOracle.PyPIIndexVerification.Operation

private inductive Response
  | verified | metadataMissing | downloadMissing | provenanceMissing | unavailable | incompleteInventory
  deriving DecidableEq

private structure Attempt where
  response : Response := .verified
  duration : Nat := 0
  oversleep : Nat := 0
  startLag : Nat := 0

private structure Fixture where
  id : String
  mode : Mode := .verify
  attempts : List Attempt

private def firstMissing : Attempt := { response := .metadataMissing }

private def fixtures : List Fixture := [
  { id := "inspection_metadata_404_allows_upload", mode := .inspect, attempts := [firstMissing, {}] },
  { id := "inspection_download_404_is_an_error", mode := .inspect, attempts := [{ response := .downloadMissing }, {}] },
  { id := "inspection_provenance_404_is_an_error", mode := .inspect, attempts := [{ response := .provenanceMissing }, {}] },
  { id := "verification_restarts_after_metadata_404", attempts := [firstMissing, {}] },
  { id := "verification_rechecks_earlier_wheel_after_download_404", attempts := [{ response := .downloadMissing }, {}] },
  { id := "verification_rechecks_earlier_wheel_after_provenance_404", attempts := [{ response := .provenanceMissing }, {}] },
  { id := "partial_inventory_after_retry_is_terminal", attempts := [
      { response := .provenanceMissing }, { response := .incompleteInventory }, {}] },
  { id := "http_503_after_retry_is_terminal", attempts := [firstMissing, { response := .unavailable }, {}] },
  { id := "download_404_consumes_deadline", attempts := [{ response := .downloadMissing, duration := 601 }, {}] },
  { id := "exact_wake_deadline_reports_latest_error", attempts := [firstMissing,
      { response := .provenanceMissing, duration := 589 }, {}] },
  { id := "oversleep_cancels_a_retry", attempts := [{ firstMissing with duration := 588, oversleep := 2 }, {}] },
  { id := "admitted_retry_starts_after_deadline", attempts := [firstMissing, { startLag := 591 }] },
  { id := "repeated_404s_exhaust_the_deadline_with_clipped_backoff", attempts := List.replicate 12 firstMissing ++ [{}] }
]

private def responseName : Response → String
  | .verified => "verified" | .metadataMissing => "metadata_404" | .downloadMissing => "download_404"
  | .provenanceMissing => "provenance_404" | .unavailable => "http_503"
  | .incompleteInventory => "incomplete_inventory"

private def reply : Response → Reply
  | .verified => .verified
  | .metadataMissing => .failed .releaseMissing
  | .downloadMissing | .provenanceMissing => .failed .wheelOrProvenanceMissing
  | .unavailable => .failed .otherHttp
  | .incompleteInventory => .failed .invalidPublication

private def fullAttempt : List (Operation × Nat) :=
  (HoiminOracle.PyPIIndexVerification.verify [{}, {}, {}]).events

private def through (target : Operation × Nat) : List (Operation × Nat) :=
  fullAttempt.takeWhile (· != target) ++ [target]

private def operations : Response → List (Operation × Nat)
  | .verified => fullAttempt
  | .metadataMissing | .unavailable => through (.releaseMetadata, 0)
  | .incompleteInventory => through (.localDigest, 2)
  | .downloadMissing => through (.download, 1)
  | .provenanceMissing => through (.provenance, 1)

private def attemptOperations (fixture : Fixture) (index : Nat) (response : Response) :
    List (Operation × Nat) :=
  let hadInventory := (fixture.attempts.take index).any fun attempt =>
    attempt.response != .metadataMissing && attempt.response != .unavailable
  if hadInventory then (operations response).filter (fun (op, _) => op != .localDigest)
  else operations response

private def operationName : Operation → String
  | .releaseMetadata => "release_metadata" | .localDigest => "local_digest"
  | .download => "download" | .downloadedDigest => "downloaded_digest"
  | .provenance => "provenance" | .verifyStatement => "verify_statement" | .verifyBuild => "verify_build"

private structure Observation where
  result : String
  errorFrom : Option Nat
  starts : List Nat
  sleeps : List Nat
  events : List (Operation × Nat)
  deriving DecidableEq

private def terminal (attempt : Attempt) (index : Nat) (result : Result) : Observation :=
  match result with
  | .verified => ⟨"verified", none, [], [], []⟩
  | .absent => ⟨"absent", none, [], [], []⟩
  | .failed _ => ⟨responseName attempt.response, some index, [], [], []⟩

private def replay (cfg : Config) (classify : Response → Reply)
    (attemptEvents : Nat → Response → List (Operation × Nat)) (state : State) :
    List Attempt → Except String Observation
  | [] => throw "missing scripted verification attempt"
  | attempt :: rest => do
    let startTime := state.time + attempt.startLag
    let some started := step cfg state (.start startTime) | throw "attempt not admitted"
    let some finished := step cfg started (.complete (startTime + attempt.duration) (classify attempt.response))
      | throw "cannot complete verification"
    let index := started.attempts - 1
    let tail ← match finished.phase with
      | .finished result => pure (terminal attempt index result)
      | .waiting wakeAfter _ => do
        let some woke := step cfg finished (.wake (wakeAfter + attempt.oversleep)) | throw "cannot wake"
        let next ← match woke.phase with
          | .finished result => pure (terminal attempt index result)
          | .admitted => replay cfg classify attemptEvents woke rest
          | _ => throw "unexpected wake state"
        pure { next with sleeps := (wakeAfter - finished.time) :: next.sleeps }
      | _ => throw "unexpected completion state"
    pure { tail with starts := startTime :: tail.starts, events := attemptEvents index attempt.response ++ tail.events }

private def evaluate (fixture : Fixture) : Except String Observation :=
  replay production reply (attemptOperations fixture) (initial fixture.mode) fixture.attempts

private def attemptJson (attempt : Attempt) : Json := Json.mkObj [
  ("response", .str (responseName attempt.response)), ("duration", toJson attempt.duration),
  ("oversleep", toJson attempt.oversleep), ("start_lag", toJson attempt.startLag)]

private def outputJson (observed : Observation) : Json := Json.mkObj [
  ("result", .str observed.result), ("error_from", toJson observed.errorFrom),
  ("starts", toJson observed.starts), ("sleeps", toJson observed.sleeps),
  ("events", .arr (observed.events.map (fun (op, i) => Json.arr #[.str (operationName op), toJson i])).toArray)]

private def corpus : Except String String := do
  let rows ← fixtures.mapM fun fixture => do
    let observed ← (evaluate fixture).mapError (fun message => s!"{fixture.id}: {message}")
    let mode := match fixture.mode with | .inspect => "inspect" | .verify => "verify"
    pure ((Json.mkObj [("schema", toJson (1 : Nat)), ("mode", .str "internal-fixture"), ("id", .str fixture.id),
      ("purpose", .str mode), ("attempts", .arr (fixture.attempts.map attemptJson).toArray),
      ("expected", outputJson observed)]).compress ++ "\n")
  return String.join rows

private def variants : List (String × (Fixture → Except String Observation)) := [
  ("inspect_accepts_any_404_as_absent", fun fixture =>
    let classify := fun response => match response with
      | .downloadMissing | .provenanceMissing => Reply.failed .releaseMissing
      | other => reply other
    replay production classify (attemptOperations fixture) (initial fixture.mode) fixture.attempts),
  ("retry_after_exact_deadline", fun fixture =>
    replay { production with deadline := production.deadline + 1 } reply (attemptOperations fixture)
      (initial fixture.mode) fixture.attempts),
  ("retry_incomplete_inventory", fun fixture =>
    let classify := fun response => match response with
      | .incompleteInventory => Reply.failed .releaseMissing
      | other => reply other
    replay production classify (attemptOperations fixture) (initial fixture.mode) fixture.attempts),
  ("rehash_local_wheels_after_retry", fun fixture =>
    replay production reply (fun _ => operations) (initial fixture.mode) fixture.attempts),
  ("reuse_first_wheel_after_retry", fun fixture =>
    let earlierVerified := fixture.attempts.head?.any fun attempt =>
      attempt.response == .downloadMissing || attempt.response == .provenanceMissing
    let events := fun index response =>
      let observed := attemptOperations fixture index response
      if index = 0 || !earlierVerified then observed
      else observed.filter (fun (op, wheel) => op == .releaseMetadata || op == .localDigest || wheel != 0)
    replay production reply events (initial fixture.mode) fixture.attempts)
]

def main (args : List String) : IO UInt32 := do
  let args := match args with | "--" :: rest => rest | _ => args
  let .ok rows := corpus | do
    if let .error message := corpus then IO.eprintln message
    return 2
  match args with
  | ["--output", path] =>
    IO.FS.writeFile path rows
    return 0
  | ["--check", path] =>
    if (← IO.FS.readFile path) == rows then return 0
    IO.eprintln s!"stale PyPI propagation corpus: {path}"
    return 1
  | ["--sensitivity"] =>
    for (label, broken) in variants do
      let some fixture := fixtures.find? (fun fixture => match broken fixture, evaluate fixture with
        | .ok changed, .ok original => changed != original
        | _, _ => false) | do
        IO.eprintln s!"missed PyPI propagation variant: {label}"
        return 2
      IO.println s!"{label}: {fixture.id}"
    return 0
  | _ =>
    IO.eprintln "usage: generate_pypi_propagation --output PATH | --check PATH | --sensitivity"
    return 2
