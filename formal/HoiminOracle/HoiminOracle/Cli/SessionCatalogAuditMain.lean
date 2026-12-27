import HoiminOracle.SessionCatalogCases

namespace HoiminOracle.Cli.SessionCatalogAuditMain

open HoiminOracle.SessionCatalog

def main (args : List String) : IO UInt32 := do
  let args := if args.head? = some "--" then args.drop 1 else args
  match args with
  | ["--output", path] => IO.FS.writeFile path corpus *> pure 0
  | ["--check", path] =>
    if (← IO.FS.readFile path) = corpus then return 0
    IO.eprintln s!"stale session catalog corpus: {path}"
    return 1
  | ["--sensitivity"] => sensitivity
  | _ => IO.eprintln "usage: generate_session_catalog --output PATH | --check PATH | --sensitivity" *> pure 2

end HoiminOracle.Cli.SessionCatalogAuditMain

def main := HoiminOracle.Cli.SessionCatalogAuditMain.main
