import ReleaseOracle.ReleaseMaintenanceModel
import Lean.Data.Json

namespace ReleaseOracle.Cli.ReleaseMaintenanceAuditMain

open ReleaseOracle.ReleaseMaintenance

private def maintenanceCorpus : String := Id.run do
  let mut rows := []
  for i in [false, true] do
    for s in [false, true] do
      for m in [false, true] do
        for p in [none, some 1, some 2, some 3] do
          let row := Lean.Json.mkObj [
            ("mode", .str "internal-fixture"), ("intermediate", .bool i), ("successful", .bool s), ("matching", .bool m),
            ("published", Lean.toJson p), ("now", Lean.toJson 604802),
            ("delete", .bool (retireArchive i s m p 604802))]
          rows := (row.compress ++ "\n") :: rows
  return String.join rows.reverse

def main (args : List String) : IO UInt32 := do
  let args := match args with | "--" :: rest => rest | _ => args
  match args with
  | ["--output", path] => IO.FS.writeFile path maintenanceCorpus *> pure 0
  | ["--check", path] =>
    if (← IO.FS.readFile path) == maintenanceCorpus then return 0
    IO.eprintln "stale release maintenance corpus"
    return 1
  | ["--sensitivity"] =>
    unless retireArchive true true true (some 1) 604801 &&
        !retireArchive true true true (some 1) 604800 &&
        !retireArchive true true true none 999999 &&
        !retireArchive false true true (some 1) 999999 &&
        !retireCache false true && !retireCache true false &&
        decide (confirmCreated [.absent, .found (42,true)] = .found (42,true)) do
      return 1
    return 0
  | _ => return 2

end ReleaseOracle.Cli.ReleaseMaintenanceAuditMain

def main := ReleaseOracle.Cli.ReleaseMaintenanceAuditMain.main
