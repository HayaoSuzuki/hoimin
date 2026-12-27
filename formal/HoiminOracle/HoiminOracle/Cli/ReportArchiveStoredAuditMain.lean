import HoiminOracle.ReportArchiveStoredModel
import Lean.Data.Json

namespace HoiminOracle.Cli.ReportArchiveStoredAuditMain

open HoiminOracle.ReportArchiveStored

private structure Fixture where
  id : String
  initial : State
  calls : List HoiminOracle.SnapshotRead.Call

private def fixtures : List Fixture := [
  ⟨"empty_request_at_limit", ⟨4, some 0⟩, [⟨0, .available 4⟩, ⟨4, .available 4⟩]⟩,
  ⟨"both_exact", ⟨2, some 2⟩, [⟨8, .available 2⟩, ⟨8, .available 0⟩]⟩,
  ⟨"growth_at_both_limits", ⟨2, some 2⟩, [⟨8, .available 2⟩, ⟨8, .available 4⟩]⟩,
  ⟨"premature_eof_at_limit", ⟨4, some 2⟩, [⟨8, .available 4⟩, ⟨8, .available 0⟩]⟩,
  ⟨"stored_limit_hashes_probe", ⟨4, some 2⟩, [⟨8, .available 4⟩, ⟨8, .available 4⟩]⟩,
  ⟨"descriptor_limit_first", ⟨2, some 4⟩, [⟨8, .available 4⟩, ⟨8, .available 0⟩]⟩,
  ⟨"growth_with_credit_left", ⟨2, some 4⟩, [⟨8, .available 2⟩, ⟨8, .available 4⟩]⟩,
  ⟨"growth_without_aggregate", ⟨2, none⟩, [⟨8, .available 2⟩, ⟨8, .available 4⟩]⟩,
  ⟨"interrupted_zero_credit_probe", ⟨0, some 0⟩, [⟨8, .interrupted⟩, ⟨8, .available 0⟩]⟩,
  ⟨"source_error_at_both_limits", ⟨0, some 0⟩, [⟨8, .ioError⟩]⟩,
  ⟨"source_error_at_aggregate_limit", ⟨2, some 0⟩, [⟨8, .ioError⟩]⟩,
  ⟨"short_read_debits_actual_bytes", ⟨4, some 3⟩,
    [⟨8, .available 1⟩, ⟨8, .interrupted⟩, ⟨1, .available 2⟩, ⟨8, .available 1⟩,
     ⟨8, .available 1⟩]⟩,
  ⟨"wide_descriptor_and_credit", ⟨2^64 - 1, some (2^64 - 1)⟩,
    [⟨8, .available 1⟩, ⟨1, .available 4⟩, ⟨8, .ioError⟩]⟩
]

private def callJson (call : HoiminOracle.SnapshotRead.Call) : Lean.Json :=
  let reply := match call.reply with
    | .available bytes => [("kind", .str "available"), ("bytes", Lean.toJson bytes)]
    | .interrupted => [("kind", .str "interrupted")]
    | .ioError => [("kind", .str "io_error")]
  Lean.Json.mkObj [("capacity", Lean.toJson call.capacity), ("reply", Lean.Json.mkObj reply)]

private def outcomeName : Outcome → String
  | .emptyRequest => "empty_request"
  | .data _ => "data"
  | .eof => "eof"
  | .grew => "grew"
  | .shrank => "shrank"
  | .interrupted => "interrupted"
  | .ioError => "io_error"
  | .storedLimit => "stored_limit"

private def trace (step : State → HoiminOracle.SnapshotRead.Call → Observation)
    (state : State) : List HoiminOracle.SnapshotRead.Call → List Observation
  | [] => []
  | call :: rest =>
    let observed := step state call
    observed :: trace step observed.state rest

private def Fixture.json (fixture : Fixture) : Lean.Json :=
  let expected := trace read fixture.initial fixture.calls
  Lean.Json.mkObj [
    ("schema", Lean.toJson (1 : Nat)), ("mode", .str "internal-fixture"), ("id", .str fixture.id),
    ("length", Lean.toJson fixture.initial.snapshot), ("credit", Lean.toJson fixture.initial.credit),
    ("calls", .arr (fixture.calls.map callJson).toArray),
    ("expected", .arr (expected.map fun obs => Lean.Json.mkObj [
      ("requested", Lean.toJson obs.requested), ("consumed", Lean.toJson obs.consumed),
      ("hashed", Lean.toJson obs.hashed), ("forwarded", Lean.toJson obs.outcome.forwarded),
      ("outcome", .str (outcomeName obs.outcome)), ("credit", Lean.toJson obs.state.credit)
    ]).toArray)]

private def corpus : String :=
  String.join (fixtures.map fun fixture => fixture.json.compress ++ "\n")

private def sensitivity : List (String × (State → HoiminOracle.SnapshotRead.Call → Observation)) := [
  ("skip_probe", fun state call =>
    if state.credit == some 0 && call.capacity != 0 then ⟨state, none, 0, 0, .eof⟩
    else read state call),
  ("mask_growth_as_work_limit", fun state call =>
    let observed := read state call
    if state.credit == some 0 && observed.outcome == .grew then
      { observed with outcome := .storedLimit }
    else observed),
  ("hash_growth", fun state call =>
    let observed := read state call
    if observed.outcome == .grew then { observed with hashed := observed.consumed } else observed),
  ("hash_only_forwarded", fun state call =>
    let observed := read state call
    { observed with hashed := observed.outcome.forwarded }),
  ("debit_requested_bytes", fun state call =>
    let observed := read state call
    if observed.outcome.forwarded != 0 then
      { observed with state := { observed.state with
        credit := state.credit.map (· - observed.requested.getD 0) } }
    else observed)]

def main (args : List String) : IO UInt32 := do
  let args := match args with | "--" :: rest => rest | _ => args
  match args with
  | ["--output", path] =>
    IO.FS.writeFile path corpus
    return 0
  | ["--check", path] =>
    if (← IO.FS.readFile path) == corpus then return 0
    IO.eprintln s!"stale report archive stored corpus: {path}"
    return 1
  | ["--sensitivity"] =>
    for (name, variant) in sensitivity do
      if let some witness := fixtures.find? (fun fixture =>
          trace variant fixture.initial fixture.calls != trace read fixture.initial fixture.calls) then
        IO.println s!"{name}: {witness.id}"
      else
        IO.eprintln s!"missed report archive stored variant: {name}"
        return 2
    return 0
  | ["--stats"] =>
    let reads := fixtures.foldl (fun count fixture => count + fixture.calls.length) 0
    IO.println s!"cases={fixtures.length} reply_kinds=3 reads={reads}"
    return 0
  | _ =>
    IO.eprintln "usage: generate_report_archive_stored --output PATH | --check PATH | --sensitivity | --stats"
    return 2

end HoiminOracle.Cli.ReportArchiveStoredAuditMain

def main := HoiminOracle.Cli.ReportArchiveStoredAuditMain.main
