import ReleaseOracle.PyPIPropagationModel
import ReleaseOracle.PyPIIndexVerificationModel
import Lean.Data.Json

namespace ReleaseOracle.Cli.PyPIPropagationAuditMain

open ReleaseOracle.PyPIPropagation
open Lean (Json toJson)

private abbrev Operation := ReleaseOracle.PyPIIndexVerification.Operation
private abbrev Digest := ReleaseOracle.PyPIIndexVerification.Digest

private inductive Response
  | verified | replacementInventory | metadataMissing | downloadMissing | provenanceMissing
  | unavailable | incompleteInventory
  deriving DecidableEq

private structure Attempt where
  response : Response := .verified
  duration : Nat := 0
  oversleep : Nat := 0
  startLag : Nat := 0
  replaceAtMetadata : Bool := false
  replaceDuringSleep : Bool := false

private structure Fixture where
  id : String
  mode : Mode := .verify
  attempts : List Attempt

private def firstMissing : Attempt := { response := .metadataMissing }

private def fixtures : List Fixture := [
  { id := "inspection_metadata_404_allows_upload", mode := .inspect, attempts := [firstMissing, {}] },
  { id := "inspection_download_404_is_an_error", mode := .inspect, attempts := [{ response := .downloadMissing }, {}] },
  { id := "inspection_provenance_404_is_an_error", mode := .inspect, attempts := [{ response := .provenanceMissing }, {}] },
  { id := "metadata_404_wait_rejects_replacement_inventory", attempts := [
      { firstMissing with replaceDuringSleep := true }, { response := .replacementInventory }] },
  { id := "verification_restarts_after_metadata_404", attempts := [firstMissing, {}] },
  { id := "metadata_404_wait_still_accepts_original_inventory", attempts := [
      { firstMissing with replaceDuringSleep := true }, {}] },
  { id := "first_metadata_request_cannot_change_local_snapshot", attempts := [
      { response := .replacementInventory, replaceAtMetadata := true }] },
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
  | .replacementInventory => "replacement_inventory"

private def reply : Response → Reply
  | .verified | .replacementInventory => .verified
  | .metadataMissing => .failed .releaseMissing
  | .downloadMissing | .provenanceMissing => .failed .wheelOrProvenanceMissing
  | .unavailable => .failed .otherHttp
  | .incompleteInventory => .failed .invalidPublication

private def localReads : List (Operation × Nat) :=
  ReleaseOracle.PyPIIndexVerification.localDigestReads 3

private def wheelChecks : List (Operation × Nat) :=
  (ReleaseOracle.PyPIIndexVerification.checkWheels [{}, {}, {}] 0 true).events

private def through (target : Operation × Nat) : List (Operation × Nat) :=
  wheelChecks.takeWhile (· != target) ++ [target]

private def verificationOperations : Response → List (Operation × Nat)
  | .verified | .replacementInventory => wheelChecks
  | .metadataMissing | .unavailable | .incompleteInventory => []
  | .downloadMissing => through (.download, 1)
  | .provenanceMissing => through (.provenance, 1)

private structure DigestState where
  staged : Digest := .original
  captured : Option Digest := none

private structure AttemptObservation where
  digests : DigestState
  response : Response
  events : List (Operation × Nat)

private def observeAttempt (mode : Mode) (snapshotFirst : Bool) (attempt : Attempt)
    (digests : DigestState) : AttemptObservation :=
  let before := mode == .verify && snapshotFirst && digests.captured.isNone
  let captured := if before then ReleaseOracle.PyPIIndexVerification.captureDigest digests.captured digests.staged
    else digests.captured
  let staged := if attempt.replaceAtMetadata then .updated else digests.staged
  let hasInventory := attempt.response != .metadataMissing && attempt.response != .unavailable
  let after := hasInventory && captured.isNone
  let captured := if after then ReleaseOracle.PyPIIndexVerification.captureDigest captured staged else captured
  let reported : Digest := if attempt.response == .replacementInventory then .updated else .original
  let response := if hasInventory && captured != some reported then .incompleteInventory else attempt.response
  let events := (if before then localReads else []) ++ [(.releaseMetadata, 0)] ++
    (if after then localReads else []) ++ verificationOperations response
  ⟨⟨staged, captured⟩, response, events⟩

private def expectedAttempt (fixture : Fixture) (_ : Nat) := observeAttempt fixture.mode true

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

private def terminal (response : Response) (index : Nat) (result : Result) : Observation :=
  match result with
  | .verified => ⟨"verified", none, [], [], []⟩
  | .absent => ⟨"absent", none, [], [], []⟩
  | .failed _ => ⟨responseName response, some index, [], [], []⟩

private def replay (cfg : Config) (classify : Response → Reply)
    (observe : Nat → Attempt → DigestState → AttemptObservation) (state : State) (digests : DigestState) :
    List Attempt → Except String Observation
  | [] => throw "missing scripted verification attempt"
  | attempt :: rest => do
    let startTime := state.time + attempt.startLag
    let some started := step cfg state (.start startTime) | throw "attempt not admitted"
    let index := started.attempts - 1
    let observed := observe index attempt digests
    let some finished := step cfg started (.complete (startTime + attempt.duration) (classify observed.response))
      | throw "cannot complete verification"
    let tail ← match finished.phase with
      | .finished result => pure (terminal observed.response index result)
      | .waiting wakeAfter _ => do
        let some woke := step cfg finished (.wake (wakeAfter + attempt.oversleep)) | throw "cannot wake"
        let next ← match woke.phase with
          | .finished result => pure (terminal observed.response index result)
          | .admitted =>
            let nextDigests := if attempt.replaceDuringSleep
              then { observed.digests with staged := .updated } else observed.digests
            replay cfg classify observe woke nextDigests rest
          | _ => throw "unexpected wake state"
        pure { next with sleeps := (wakeAfter - finished.time) :: next.sleeps }
      | _ => throw "unexpected completion state"
    pure { tail with starts := startTime :: tail.starts, events := observed.events ++ tail.events }

private def evaluate (fixture : Fixture) : Except String Observation :=
  replay production reply (expectedAttempt fixture) (initial fixture.mode) {} fixture.attempts

private def attemptJson (attempt : Attempt) : Json := Json.mkObj [
  ("response", .str (responseName attempt.response)), ("duration", toJson attempt.duration),
  ("oversleep", toJson attempt.oversleep), ("start_lag", toJson attempt.startLag),
  ("replace_at_metadata", toJson attempt.replaceAtMetadata), ("replace_during_sleep", toJson attempt.replaceDuringSleep)]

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
    replay production classify (expectedAttempt fixture) (initial fixture.mode) {} fixture.attempts),
  ("retry_after_exact_deadline", fun fixture =>
    replay { production with deadline := production.deadline + 1 } reply (expectedAttempt fixture)
      (initial fixture.mode) {} fixture.attempts),
  ("retry_incomplete_inventory", fun fixture =>
    let classify := fun response => match response with
      | .incompleteInventory => Reply.failed .releaseMissing
      | other => reply other
    replay production classify (expectedAttempt fixture) (initial fixture.mode) {} fixture.attempts),
  ("capture_delayed_until_first_visible_metadata", fun fixture =>
    replay production reply (fun _ => observeAttempt fixture.mode false) (initial fixture.mode) {} fixture.attempts),
  ("rehash_local_wheels_after_retry", fun fixture =>
    let rehash := fun (_ : Nat) (attempt : Attempt) (digests : DigestState) =>
      observeAttempt fixture.mode true attempt { digests with captured := none }
    replay production reply rehash (initial fixture.mode) {} fixture.attempts),
  ("reuse_first_wheel_after_retry", fun fixture =>
    let earlierVerified := fixture.attempts.head?.any fun attempt =>
      attempt.response == .downloadMissing || attempt.response == .provenanceMissing
    let attemptWithoutFirstWheel := fun index attempt digests =>
      let observed := expectedAttempt fixture index attempt digests
      if index = 0 || !earlierVerified then observed
      else
        let events := observed.events.filter fun (op, wheel) =>
          op == .releaseMetadata || op == .localDigest || wheel != 0
        { observed with events }
    replay production reply attemptWithoutFirstWheel (initial fixture.mode) {} fixture.attempts)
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

end ReleaseOracle.Cli.PyPIPropagationAuditMain

def main := ReleaseOracle.Cli.PyPIPropagationAuditMain.main
