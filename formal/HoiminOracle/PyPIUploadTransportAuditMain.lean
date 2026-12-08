import HoiminOracle.PyPIUploadTransportModel
import Lean.Data.Json

open HoiminOracle
open HoiminOracle.PyPIUploadTransport
open Lean (Json toJson)

private structure Fixture where
  id : String
  existing : List Nat := []
  first : List Effect := []
  second : List Effect := []
  third : List Effect := []

private def fixtures : List Fixture := [
  { id := "all_wheels_accepted" },
  { id := "transient_503_resends_the_same_wheel", first := [.unavailable] },
  { id := "fifth_request_can_succeed", first := List.replicate 4 .unavailable },
  { id := "fifth_503_stops_the_batch", first := List.replicate 5 .unavailable },
  { id := "existing_first_wheel_stops_before_other_wheels", existing := [0] },
  { id := "second_wheel_refused_after_first_was_stored", second := [.refused] },
  { id := "second_wheel_stored_503_then_duplicate_blocks_third", second := [.storedThenUnavailable] },
  { id := "final_wheel_stored_503_then_duplicate_leaves_all_wheels", third := [.storedThenUnavailable] },
  { id := "second_connection_error_before_store_leaves_first_wheel", second := [.lostBeforeStore] },
  { id := "final_connection_error_after_store_leaves_all_wheels", third := [.lostAfterStore] }
]

private def evaluate (fixture : Fixture) (limit := requestLimit) : Observation :=
  let files := fixture.existing.foldl store (fun _ => none)
  upload limit files [(0, fixture.first), (1, fixture.second), (2, fixture.third)]

private def effectName : Effect → String
  | .accepted => "accepted" | .refused => "refused" | .unavailable => "unavailable"
  | .storedThenUnavailable => "stored_then_unavailable"
  | .lostBeforeStore => "lost_before_store" | .lostAfterStore => "lost_after_store"

private def signalName : Signal → String
  | .accepted => "http_200" | .refused => "http_400_refused" | .duplicate => "http_400_duplicate"
  | .unavailable => "http_503" | .connectionError => "connection_error"

private def resultName : PyPIPublication.Result → String
  | .completed => "completed" | .reused => "reused" | .duplicate => "duplicate" | .requestFailed => "request_failed"

private def retained (observed : Observation) : List Nat :=
  [0, 1, 2].filter fun wheel => (observed.files wheel).isSome

private def nextInspection (observed : Observation) : String :=
  match retained observed with
  | [] => "absent"
  | [0, 1, 2] => "verified"
  | _ => "incomplete"

private def outputJson (observed : Observation) : Json := Json.mkObj [
  ("result", .str (resultName observed.result)), ("retained", toJson (retained observed)),
  ("requests", .arr (observed.requests.map (fun (wheel, signal) => Json.arr #[toJson wheel, .str (signalName signal)])).toArray),
  ("next_inspection", .str (nextInspection observed))]

private def corpus : String := String.join <| fixtures.map fun fixture =>
  (Json.mkObj [("schema", toJson (1 : Nat)), ("mode", .str "internal-fixture"), ("id", .str fixture.id),
    ("existing", toJson fixture.existing),
    ("replies", toJson ([fixture.first, fixture.second, fixture.third].map (·.map effectName))),
    ("expected", outputJson (evaluate fixture))]).compress ++ "\n"

private def variants : List (String × (Fixture → Observation)) := [
  ("stop_before_fifth_attempt", fun fixture => evaluate fixture 4),
  ("allow_sixth_attempt", fun fixture => evaluate fixture 6),
  ("retry_connection_exception", fun fixture =>
    let changed := fun replies => replies.map fun effect => match effect with
      | .lostBeforeStore => Effect.unavailable | .lostAfterStore => .storedThenUnavailable | other => other
    evaluate { fixture with first := changed fixture.first, second := changed fixture.second, third := changed fixture.third }),
  ("discard_files_on_failed_batch", fun fixture =>
    let result := evaluate fixture
    if result.result = .completed then result
    else { result with files := fixture.existing.foldl store (fun _ => none) })
]

def main (args : List String) : IO UInt32 := do
  let args := match args with | "--" :: rest => rest | _ => args
  match args with
  | ["--output", path] =>
    IO.FS.writeFile path corpus
    return 0
  | ["--check", path] =>
    if (← IO.FS.readFile path) == corpus then return 0
    IO.eprintln s!"stale PyPI upload transport corpus: {path}"
    return 1
  | ["--sensitivity"] =>
    for (name, broken) in variants do
      let some fixture := fixtures.find? (fun fixture => outputJson (broken fixture) != outputJson (evaluate fixture)) | do
        IO.eprintln s!"missed PyPI upload transport variant: {name}"
        return 2
      IO.println s!"{name}: {fixture.id}"
    return 0
  | _ =>
    IO.eprintln "usage: generate_pypi_upload_transport --output PATH | --check PATH | --sensitivity"
    return 2
