import HoiminOracle.ReportArchiveByteModel
import Lean.Data.Json

namespace HoiminOracle.Cli.ReportArchiveByteAuditMain

open HoiminOracle.ReportArchiveByte

private structure Fixture where
  id : String
  file : Nat
  aggregate : Option Nat
  payload : Nat
  badTail : Bool
  requests : List Nat

private def fixtures : List Fixture := [
  ⟨"file_exact", 256, none, 256, false, [512, 512]⟩,
  ⟨"file_over", 256, none, 257, false, [512, 512]⟩,
  ⟨"aggregate_over", 300, some 256, 257, false, [512, 512]⟩,
  ⟨"tie_over", 256, some 256, 257, false, [512, 512]⟩,
  ⟨"tie_exact", 256, some 256, 256, false, [1, 255, 512]⟩,
  ⟨"zero_aggregate_empty", 256, some 0, 0, false, [512]⟩,
  ⟨"zero_aggregate_output", 256, some 0, 1, false, [512]⟩,
  ⟨"zero_buffer_skips_probe", 256, some 0, 1, false, [0, 512]⟩,
  ⟨"bad_tail_after_tie", 256, some 256, 256, true, [512, 512]⟩
]

private def observe (verdict : Verdict) : Lean.Json := match verdict with
  | .received count => Lean.toJson count
  | .failed .fileLimit => .str "file_limit"
  | .failed .aggregateLimit => .str "aggregate_limit"
  | .failed .sourceError => .str "source_error"

private def Fixture.json (fixture : Fixture) : Lean.Json :=
  let initial : State := { file := fixture.file, aggregate := fixture.aggregate }
  let (remaining, observations) := fixture.requests.foldl (fun (state, observations) capacity =>
    let pull := if state.forwarded < fixture.payload then .output (fixture.payload - state.forwarded)
      else if fixture.badTail then .sourceError else .endOfInput
    let (next, verdict) := read state capacity pull
    (next, observations.push (observe verdict))) (initial, #[])
  Lean.Json.mkObj [
    ("schema", Lean.toJson (1 : Nat)), ("mode", .str "internal-fixture"), ("id", .str fixture.id),
    ("file", Lean.toJson fixture.file), ("aggregate", Lean.toJson fixture.aggregate),
    ("payload", Lean.toJson fixture.payload), ("bad_tail", Lean.toJson fixture.badTail),
    ("requests", Lean.toJson fixture.requests), ("reads", .arr observations),
    ("file_remaining", Lean.toJson remaining.file),
    ("aggregate_remaining", Lean.toJson remaining.aggregate)]

private def corpus : String :=
  String.join (fixtures.map fun fixture => fixture.json.compress ++ "\n")

private def sensitivity : List (String × Bool) :=
  let exhausted : State := { file := 0, aggregate := some 0 }
  let fileOnly : State := { file := 2, aggregate := some 1 }
  [("eof_at_zero", read exhausted 1 .endOfInput != (exhausted, .failed .fileLimit)),
   ("file_wins_tie", read exhausted 1 (.output 1) != (exhausted, .failed .aggregateLimit)),
   ("probe_charged", read exhausted 1 (.output 1) != (debit exhausted 1, .failed .fileLimit)),
   ("aggregate_enforced", read fileOnly 2 (.output 2) != (debit fileOnly 2, .received 2))]

def main (args : List String) : IO UInt32 := do
  unless sensitivity.all (·.2) do
    IO.eprintln "report archive byte sensitivity failed"
    return 2
  let args := match args with | "--" :: rest => rest | _ => args
  match args with
  | ["--output", path] =>
    IO.FS.writeFile path corpus
    return 0
  | ["--check", path] =>
    if (← IO.FS.readFile path) == corpus then return 0
    IO.eprintln s!"stale report archive byte corpus: {path}"
    return 1
  | ["--sensitivity"] =>
    for (name, detected) in sensitivity do IO.println s!"{name}={detected}"
    return 0
  | ["--stats"] =>
    let reads := fixtures.foldl (fun count fixture => count + fixture.requests.length) 0
    IO.println s!"cases={fixtures.length} pull_kinds=3 reads={reads}"
    return 0
  | _ =>
    IO.eprintln "usage: generate_report_archive_byte --output PATH | --check PATH | --sensitivity | --stats"
    return 2

end HoiminOracle.Cli.ReportArchiveByteAuditMain

def main := HoiminOracle.Cli.ReportArchiveByteAuditMain.main
