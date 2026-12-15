import HoiminOracle.BudgetOverlapGraph
import HoiminOracle.TopBudgetProjectionCases
import HoiminOracle.BaselineRestorationITF
import HoiminOracle.VerifyBudgetITF
import Lean.Data.Json

open HoiminOracle.TopBudgetProjection

namespace HoiminOracle.TopBudgetProjection.Executable

open Lean (Json)

-- verify_creusot.py binds the approved manifest to Rust and to fresh proof
-- goals. Check the portion used by satisfies_iff independently, so approving
-- a changed manifest also requires revisiting the translation in Lean.
private def uniqueEntry (doc : Json) (group id : String) : Except String Json := do
  let entries ← doc.getObjValAs? (List Json) group
  let [entry] := entries.filter (fun e => (e.getObjValAs? String "id").toOption == some id)
    | throw s!"expected one {group} entry for {id}"
  return entry

private def checkFunction (doc : Json) (id name : String) (clauses : List Creusot.Clause)
    (anchor : Option String := none) :
    Except String Unit := do
  let entry ← uniqueEntry doc "functions" id
  unless (← entry.getObjValAs? String "function") == name &&
      (entry.getObjVal? "anchor").toOption == anchor.map Json.str &&
      (← entry.getObjValAs? String "source") == "crates/hoimin-budget-math/src/projection.rs" &&
      (← entry.getObjValAs? (List String) "requires").isEmpty do
    throw s!"changed function or preconditions for {id}"
  let contracts ← entry.getObjValAs? (List Json) "contracts"
  let sources ← contracts.mapM (fun c => c.getObjValAs? String "source")
  unless sources == clauses.map (·.source) do
    throw s!"changed postconditions for {name}"

private def checkContracts (doc : Json) : Except String Unit := do
  unless (← doc.getObjValAs? String "package") == "hoimin-budget-math" &&
      (← doc.getObjValAs? Nat "schema_version") == 1 do
    throw "unexpected Creusot manifest"
  checkFunction doc "projection" "project_top_budget" Creusot.projection
  checkFunction doc "shortfall" "is_shortfall" [Creusot.shortfall] (some "impl TopBudgetProjection")
  for (id, definition) in [
    ("duration_max_nanos", "#[cfg(creusot)] #[logic(open(crate))] " ++
      "pub(crate) fn duration_max_nanos() -> Int { pearlite! { u64::MAX@ * 1_000_000_000 + 999_999_999 } }"),
    ("auto_timeout_nanos", "#[cfg(creusot)] #[logic(open(crate))] " ++
      "pub(crate) fn auto_timeout_nanos(baseline: Int) -> Int { pearlite! { " ++
      "(2 * baseline + 1_000_000_000).min(duration_max_nanos()).max(5_000_000_000) } }"),
    ("duration_view", "#[cfg(creusot)] impl View for NonZeroDuration { type ViewTy = Int; " ++
      "#[logic(open(self))] fn view(self) -> Int { pearlite! { self.0@ } } }")] do
    let entry ← uniqueEntry doc "logical_definitions" id
    unless (← entry.getObjValAs? String "source") == "crates/hoimin-budget-math/src/duration.rs" &&
        (← entry.getObjValAs? String "definition") == definition do
      throw s!"changed logical definition for {id}"

private def checkCreusot (path : System.FilePath) : IO UInt32 := do
  match Json.parse (← IO.FS.readFile path) >>= checkContracts with
  | .ok () => return 0
  | .error reason =>
    IO.eprintln s!"top-budget contract mismatch in {path}: {reason}"
    return 1

private def natString (value : Nat) : Lean.Json := .str (toString value)

private def timeoutName : TimeoutMode → String
  | .auto => "auto"
  | .fixed _ => "fixed"

private def fixedTimeoutJson : TimeoutMode → Lean.Json
  | .auto => .null
  | .fixed ticks => natString ticks

private def caseJson (item : OracleCase) : Lean.Json :=
  Lean.Json.mkObj [
    ("schema", Lean.toJson item.schema),
    ("id", .str item.id),
    ("mode", .str item.mode),
    ("selected", natString item.input.selected),
    ("jobs", natString item.input.jobs),
    ("planned_total_timeout_ns", natString item.input.plannedTotalTimeout),
    ("baseline_ns", natString item.input.baseline),
    ("timeout_mode", .str (timeoutName item.input.timeoutMode)),
    ("fixed_timeout_ns", fixedTimeoutJson item.input.timeoutMode),
    ("remaining_ns", natString item.input.remaining),
    ("duration_max_ns", natString item.input.durationMax),
    ("expected_effective_timeout_ns", natString item.expected.effectiveMutantTimeout),
    ("expected_waves", natString item.expected.waves),
    ("expected_capacity_ns", natString item.expected.projectedCapacity),
    ("expected_shortfall", Lean.toJson item.expected.shortfall)
  ]

def renderCorpus : String :=
  String.join (cases.map fun item => (caseJson item).compress ++ "\n")

private def ensureAudit : IO (Except UInt32 Unit) := do
  unless sensitivityPasses do
    IO.eprintln "top-budget projection audit did not distinguish every broken boundary"
    return .error 2
  unless fixedCasesPass do
    IO.eprintln "top-budget projection fixed cases violate the modeled contract"
    return .error 2
  return .ok ()

private def writeCorpus (path : System.FilePath) : IO UInt32 := do
  match ← ensureAudit with
  | .error code => return code
  | .ok () =>
      if let some parent := path.parent then IO.FS.createDirAll parent
      IO.FS.writeFile path renderCorpus
      return 0

private def checkCorpus (path : System.FilePath) : IO UInt32 := do
  match ← ensureAudit with
  | .error code => return code
  | .ok () =>
      try
        let actual ← IO.FS.readFile path
        if actual == renderCorpus then return 0
        IO.eprintln s!"stale Lean top-budget projection corpus: {path}"
        return 1
      catch error =>
        IO.eprintln s!"cannot check Lean top-budget projection corpus {path}: {error}"
        return 1

private def printStats : IO UInt32 := do
  match ← ensureAudit with
  | .error code => return code
  | .ok () =>
      IO.println s!"fixed_cases={cases.length}"
      IO.println s!"strict_cases={(cases.filter fun item => item.mode == "strict").length}"
      IO.println s!"duration_max_ticks={durationMax}"
      IO.println s!"sensitivity_floor={floorSensitivity}"
      IO.println s!"sensitivity_equality={equalitySensitivity}"
      IO.println s!"sensitivity_u32_capacity={u32CapacitySensitivity}"
      IO.println s!"sensitivity_auto={autoSensitivity}"
      return 0

private def printSensitivity : IO UInt32 := do
  IO.println s!"floor_detected={floorSensitivity}"
  IO.println s!"inclusive_boundary_detected={equalitySensitivity}"
  IO.println s!"u32_capacity_detected={u32CapacitySensitivity}"
  IO.println s!"auto_timeout_detected={autoSensitivity}"
  unless sensitivityPasses do return 2
  let status ← Restoration.ITF.sensitivity
  if status != 0 then return status
  Gate.ITF.sensitivity

private def printCases : IO UInt32 := do
  for item in cases do IO.println s!"{item.id}={caseSafe item}"
  return if fixedCasesPass then 0 else 2

def main (args : List String) : IO UInt32 := do
  let args := match args with
    | "--" :: rest => rest
    | _ => args
  match args with
  | ["--output", path] => writeCorpus path
  | ["--check", path] => checkCorpus path
  | ["--check-creusot", path] => checkCreusot path
  | ["--check-quint", dir] => do
      let status ← Restoration.ITF.check dir
      if status != 0 then return status
      Gate.ITF.check dir
  | ["--check-overlap", path] => Gate.Overlap.Graph.audit path false
  | ["--output-overlap", path] => Gate.Overlap.Graph.audit path true
  | ["--stats"] => printStats
  | ["--sensitivity"] => printSensitivity
  | ["--cases"] => printCases
  | _ => do
      IO.eprintln ("usage: generate_top_budget_projection --output PATH | --check PATH | " ++
        "--check-creusot PATH | --check-quint DIR | --check-overlap PATH | " ++
        "--output-overlap PATH | --stats | --sensitivity | --cases")
      return 2

end HoiminOracle.TopBudgetProjection.Executable

def main (args : List String) : IO UInt32 :=
  HoiminOracle.TopBudgetProjection.Executable.main args
