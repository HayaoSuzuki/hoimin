import HoiminOracle.VerifySelectionFlowCases

namespace HoiminOracle.Cli.VerifySelectionFlowAuditMain

open HoiminOracle.VerifySelectionFlow

def main (args : List String) : IO UInt32 := do
  let args := if args.head? = some "--" then args.drop 1 else args
  match args with
  | ["--output", path] => IO.FS.writeFile path corpus *> pure 0
  | ["--check", path] =>
    if (← IO.FS.readFile path) = corpus then return 0
    IO.eprintln s!"stale verify selection flow corpus: {path}"
    return 1
  | ["--sensitivity"] => sensitivity
  | _ => IO.eprintln "usage: generate_verify_selection_flow --output PATH | --check PATH | --sensitivity" *> pure 2

end HoiminOracle.Cli.VerifySelectionFlowAuditMain

def main := HoiminOracle.Cli.VerifySelectionFlowAuditMain.main
