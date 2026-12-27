import HoiminOracle.ProgressInputCases
import HoiminOracle.ProgressDuplicateCases
import HoiminOracle.BufferedComparisonCases
import Lean.Data.Json

namespace HoiminOracle.Cli.ProgressInputAuditMain

open HoiminOracle HoiminOracle.ProgressInput HoiminOracle.MutationScoreExitPolicy

private def statusName : Status → String
  | .killed => "killed"
  | .survived => "survived"
  | .timeout => "timeout"
  | .outOfMemory => "out_of_memory"
  | .processLimit => "process_limit"
  | .error => "error"
  | .notRun => "not_run"

private def dispositionName : Disposition → String
  | .invalid => "invalid"
  | .usable => "usable"
  | .incomplete => "incomplete"
  | .baselineFailed => "baseline_failed"
  | .missingBaseline => "missing_baseline"

private def latestName : ProgressDecision.LatestState → String
  | .saturated => "saturated"
  | .stalled => "stalled"
  | .improving => "improving"
  | .regressing => "regressing"
  | .indeterminate => "indeterminate"

private def caseJson (id : String) (input : Input) : Lean.Json := Id.run do
  let counts := summarize input.statuses
  let score := match exactScore counts with
    | none => Lean.Json.null
    | some score => Lean.Json.mkObj [
        ("numerator", Lean.toJson score.numerator),
        ("denominator", Lean.toJson score.denominator)]
  let history := match toProgressReport input with
    | none => Lean.Json.null
    | some report =>
      let result := ProgressDecision.compareHistory [report, report] 1
      Lean.Json.mkObj [
        ("latest_state", .str (latestName result.latest)),
        ("consecutive_stalls", Lean.toJson result.consecutiveStalls),
        ("comparisons", Lean.toJson result.comparisons.length)]
  let resultFields := match input.resultFields with
    | none => []
    | some fields => [("result_fields", Lean.Json.mkObj [
        ("termination", match fields.termination with
          | none => .null
          | some .exitZero => Lean.Json.mkObj [("Exit", Lean.toJson (0 : Nat))]
          | some .exitNonzero => Lean.Json.mkObj [("Exit", Lean.toJson (1 : Nat))]
          | some .timeout => .str "Timeout"
          | some .outOfMemory => .str "OutOfMemory"
          | some .processLimit => .str "ProcessLimit"
          | some .cancelled => .str "Cancelled"),
        ("output_state", .str (if fields.outputState == .complete then "complete" else "close_timed_out"))])]
  return Lean.Json.mkObj ([
    ("schema", Lean.toJson (1 : Nat)), ("id", .str id), ("mode", .str "strict"),
    ("statuses", Lean.toJson (input.statuses.map statusName)),
    ("baseline", .str (match input.baseline with
      | .passed => "passed" | .failed => "failed" | .missing => "missing")),
    ("complete", Lean.toJson input.reportedComplete),
    ("exit_code", Lean.toJson input.reportedExit),
    ("counts", Lean.Json.mkObj [
      ("killed", Lean.toJson counts.killed), ("survived", Lean.toJson counts.survived),
      ("timeout", Lean.toJson counts.timeout), ("out_of_memory", Lean.toJson counts.outOfMemory),
      ("process_limit", Lean.toJson counts.processLimit), ("error", Lean.toJson counts.error),
      ("not_run", Lean.toJson counts.notRun), ("inconclusive", Lean.toJson (inconclusive counts))]),
    ("score", score), ("expected_disposition", .str (dispositionName (classify input))),
    ("expected_history", history)] ++ resultFields)

private def renderCorpus : String :=
  String.join (cases.map fun (id, input) => (caseJson id input).compress ++ "\n")

def main (args : List String) : IO UInt32 := do
  unless sensitivities.all (·.2) do
    IO.eprintln "progress input sensitivity failed"
    return 2
  let args := match args with | "--" :: rest => rest | _ => args
  match args with
  | ["--output", path] =>
    IO.FS.writeFile path renderCorpus
    return 0
  | ["--check", path] =>
    if (← IO.FS.readFile path) == renderCorpus then return 0
    IO.eprintln s!"stale progress input corpus: {path}"
    return 1
  | ["--output-duplicates", path] =>
    IO.FS.writeFile path ProgressDuplicate.corpus
    return 0
  | ["--check-duplicates", path] =>
    if (← IO.FS.readFile path) == ProgressDuplicate.corpus then return 0
    IO.eprintln s!"stale progress duplicate corpus: {path}"
    return 1
  | ["--output-buffered-comparison", path] =>
    IO.FS.writeFile path BufferedComparison.corpus
    return 0
  | ["--check-buffered-comparison", path] =>
    if (← IO.FS.readFile path) == BufferedComparison.corpus then return 0
    IO.eprintln s!"stale buffered comparison corpus: {path}"
    return 1
  | ["--sensitivity"] =>
    for (name, detected) in sensitivities do IO.println s!"{name}={detected}"
    let status ← ProgressDuplicate.sensitivity
    if status != 0 then return status
    BufferedComparison.sensitivity
  | ["--stats"] =>
    IO.println s!"profiles={profiles.length} summary_cases={summaryCases.length} result_cases={resultCases.length} cases={cases.length} exit_codes=8 complete_values=2 statuses=7 terminations=7 output_states=2"
    return 0
  | _ =>
    IO.eprintln "usage: generate_progress_input --output PATH | --check PATH | --output-duplicates PATH | --check-duplicates PATH | --output-buffered-comparison PATH | --check-buffered-comparison PATH | --sensitivity | --stats"
    return 2

end HoiminOracle.Cli.ProgressInputAuditMain

def main := HoiminOracle.Cli.ProgressInputAuditMain.main
