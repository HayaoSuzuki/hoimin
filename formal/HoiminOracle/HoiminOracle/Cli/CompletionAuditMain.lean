import HoiminOracle.CompletionTrace

namespace HoiminOracle.Completion.Audit
open Lean (Json toJson)

private structure Scenario where
  name : String
  first : Nat
  commands : List Command

-- The last allocatable ID is limit - 1. The initial prefix is compact:
-- no allocation or iteration is proportional to the numeric starting ID.
private def scenarios : List Scenario :=
  let first := limit - 3
  let issue := [Command.issue .output, .issue .reset, .issue .budget]
  let output := Command.complete first (.success .output)
  let reset := Command.complete (first + 1) (.success .reset)
  let budget := Command.complete (first + 2) (.success .budget)
  let orders := [[output, reset, budget], [output, budget, reset],
    [reset, output, budget], [reset, budget, output], [budget, output, reset],
    [budget, reset, output]]
  let boundary := orders.zipIdx.map fun (order, index) =>
    Scenario.mk s!"exhaustion_{index}" first
      (issue ++ [.issue .reset, .complete limit .failure, .complete (first - 1) .failure] ++
       order ++ [output, reset, budget, .issue .output])
  boundary ++ [
    ⟨"retire_at_limit", first, issue ++
      [budget, .retire, output, reset, budget, .issue .output, .retire, .complete 0 .failure]⟩,
    ⟨"retire_then_issue", first, [.issue .output, .issue .reset, reset, .retire,
      .issue .budget, output, .complete (first + 2) .failure, budget, .issue .reset]⟩,
    ⟨"cleanup_retries", 1, [.issue (.cleanup [0, limit, 5]), .issue .output,
      .complete 2 (.success .output), .complete 1 (.success .output),
      .complete 1 (.success (.cleanup [limit, 5, 5])),
      .complete 1 (.success (.cleanup [5, 0, limit])), .complete 1 .failure]⟩,
    ⟨"invalid_request", 1, [.issue (.cleanup [limit, limit]),
      .complete 1 (.success (.cleanup [limit])), .complete 1 (.success (.cleanup [limit, limit])),
      .complete 1 .failure, .complete 1 .failure]⟩,
    ⟨"separate_gaps", 1, List.replicate 8 (.issue .budget) ++
      [8, 2, 4, 7, 5, 1, 3, 6].map (fun id => .complete id .failure)⟩]

private def render (test : Scenario) : Except String String := do
  unless 0 < test.first && test.first ≤ limit do throw "invalid initial completion prefix"
  let mut s := Trace.start test.first
  let mut rows := #[Json.mkObj (Trace.initial s)]
  for cmd in test.commands do
    let (next, fields) ← Trace.advance s cmd
    rows := rows.push (Json.mkObj fields)
    s := next
  let doc := Json.mkObj [("name", .str test.name), ("first", Trace.number test.first),
    ("rows", .arr rows)]
  return doc.compress ++ "\n"

def corpus (path : System.FilePath) (write : Bool) : IO UInt32 := do
  let expected := String.join (← IO.ofExcept (scenarios.mapM render))
  if write then IO.FS.writeFile path expected
  else if (← IO.FS.readFile path) != expected then
    IO.eprintln s!"stale completion corpus: {path}"
    return 1
  let count := (scenarios.map (·.commands.length)).sum
  IO.println s!"{scenarios.length} completion cases, {count} transitions"
  return 0

end HoiminOracle.Completion.Audit

open HoiminOracle.Completion

namespace HoiminOracle.Cli.CompletionAuditMain

def main (args : List String) : IO UInt32 := do
  let args := match args with
    | "--" :: rest => rest
    | _ => args
  match args with
  | ["--output", path] => Audit.corpus path true
  | ["--check", path] => Audit.corpus path false
  | ["--check-quint", dir] => Trace.checkQuint dir
  | ["--sensitivity"] => Trace.sensitivity
  | _ =>
    IO.eprintln "usage: generate_completion --output PATH | --check PATH | --check-quint DIR | --sensitivity"
    return 2

end HoiminOracle.Cli.CompletionAuditMain

def main := HoiminOracle.Cli.CompletionAuditMain.main
