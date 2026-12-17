import HoiminOracle.EnvironmentDisposalModel
import Lean.Data.Json

open Lean HoiminOracle.EnvironmentDisposal

-- The adapter supplies the named OS schedule and observes real child starts.
inductive Schedule where
  | normal | idleCutoff | busy | lostReap | lostOutput | dropped | running | registeredCutoff | concurrent
  deriving Repr, DecidableEq

def prefixEvents : Schedule → List Input
  | .normal => []
  | .idleCutoff => [.admit true false]
  | .busy | .lostReap | .lostOutput => [.admit false true]
  | .dropped => [.admit true true, .dropWaiter]
  | .running => [.admit true true, .spawn, .dropWaiter]
  | .registeredCutoff => [.admit true true, .expiredBeforeSpawn]
  | .concurrent => [.admit true true, .observe]

def events (schedule : Schedule) (outcome : Outcome) : List Input :=
  let quiet := schedule != .lostReap && schedule != .lostOutput
  prefixEvents schedule ++ [.admit quiet true, .spawn, .finish outcome, .observe]

def report : State → String
  | .owed => "deferred"
  | .registered | .running | .terminal .unknown => "unconfirmed"
  | .terminal .removed => "clean"
  | .terminal .failed => "failed"

def cases : List (Schedule × Outcome) :=
  [Schedule.normal, .idleCutoff, .busy, .lostReap, .lostOutput, .dropped, .running,
    .registeredCutoff, .concurrent].flatMap (fun s => [(s, Outcome.removed), (s, .failed)]) ++
    [(.normal, .unknown)]

def label (s : Schedule) : String :=
  match s with
  | .normal => "normal" | .idleCutoff => "idle_cutoff" | .busy => "busy"
  | .lostReap => "lost_reap" | .lostOutput => "lost_output" | .dropped => "dropped"
  | .running => "running"
  | .registeredCutoff => "registered_cutoff" | .concurrent => "concurrent"

def row (s : Schedule) (o : Outcome) : Json :=
  let es := events s o
  let again := es ++ [.admit true true, .spawn, .finish o, .observe]
  let repeated := if s == .lostReap || s == .lostOutput then es ++ es else again
  let first := match s with
    | .normal | .dropped | .running => Json.null
    | _ => toJson (report (run .owed (prefixEvents s)))
  Json.mkObj [("schema", toJson 1), ("mode", toJson "strict"), ("schedule", toJson (label s)),
    ("hook", toJson (match o with | .removed => "pass" | .failed => "fail" | .unknown => "timeout")),
    ("first", first), ("result", toJson (report (run .owed es))),
    ("again", toJson (report (run .owed repeated))), ("starts", toJson (launches .owed repeated))]

def corpus := String.join (cases.map fun (s, o) => (row s o).compress ++ "\n")

def sensitivity : Bool :=
  let detects := fun (broken : State → Input → State) =>
    cases.any fun (s, o) =>
      let es := events s o
      report (es.foldl broken .owed) != report (run .owed es)
  detects (fun s e => if e == .observe then .terminal .removed else step s e) &&
  detects (fun s e => if e == .dropWaiter then .terminal .unknown else step s e) &&
  detects (fun s e => if e == .expiredBeforeSpawn then .terminal .failed else step s e) &&
  detects (fun s e => if e == .admit false true then .registered else step s e) &&
  detects (fun s e => if e == .admit true false then .terminal .unknown else step s e) &&
  detects (fun s e => if e == .finish .unknown then .terminal .removed else step s e)

def main (args : List String) : IO UInt32 := do
  let args := if args.head? = some "--" then args.drop 1 else args
  if !sensitivity then return 1
  match args with
  | ["--output", path] => IO.FS.writeFile path corpus *> pure 0
  | ["--check", path] => if (← IO.FS.readFile path) == corpus then return 0 else return 1
  | ["--sensitivity"] => IO.println s!"environment_disposal_cases={cases.length}" *> pure 0
  | _ => return 2
