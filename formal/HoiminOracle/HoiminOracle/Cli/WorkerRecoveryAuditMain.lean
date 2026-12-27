import HoiminOracle.WorkerRecoveryCases

namespace HoiminOracle.Cli.WorkerRecoveryAuditMain

open HoiminOracle.WorkerRecovery

def main (args : List String) : IO UInt32 := do
  let args := if args.head? = some "--" then args.drop 1 else args
  match args with
  | ["--output", path] => IO.FS.writeFile path corpus *> pure 0
  | ["--check", path] =>
    if (← IO.FS.readFile path) = corpus then return 0
    IO.eprintln s!"stale worker recovery corpus: {path}"
    return 1
  | ["--sensitivity"] => sensitivity
  | _ => IO.eprintln "usage: generate_worker_recovery --output PATH | --check PATH | --sensitivity" *> pure 2

end HoiminOracle.Cli.WorkerRecoveryAuditMain

def main := HoiminOracle.Cli.WorkerRecoveryAuditMain.main
