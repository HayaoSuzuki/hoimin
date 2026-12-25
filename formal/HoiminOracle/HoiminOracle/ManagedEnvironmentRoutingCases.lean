import HoiminOracle.ManagedEnvironmentRouting
import Lean.Data.Json

namespace HoiminOracle.ManagedEnvironment.Routing.Cases

open Lean (Json toJson)
open Contention (Command)

-- Each prior state has a witness built from real request operations.
-- Ticket two is the command under test. All tickets share one worker.
private def claimAt (i : Fin 3) : List (Command 3) :=
  [.act i .submit, .act i .poll, .act i .claim]

private def finish (i : Fin 3) (ok : Bool) : List (Command 3) :=
  [.act i (.publish ok), .act i .release, .act i .leave]

private def priors : List (String × List (Command 3)) :=
  let held := claimAt 0
  let dirty := held ++ finish 0 true
  [("unused", []), ("creating", held), ("dirty", dirty),
    ("resetting", dirty ++ claimAt 1), ("retired", held ++ finish 0 false)]

private def contexts : List (String × Context) :=
  [("baseline", .test .baseline 0), ("mutant", .test .mutant 0),
    ("probe", .probe), ("hook", .hook .destroy)]

private def label : Route → String
  | .create => "create"
  | .reset => "reset"
  | .unavailable => "unavailable"
  | .direct => "direct"

private def state : Slot → String
  | .unused => "unused"
  | .dirty => "dirty"
  | .retired => "retired"
  | .creating => "creating"
  | .resetting => "resetting"
  | _ => "invalid"

private def row (pool closed : Bool) (prior : String × List (Command 3))
    (role : String × Context) : Option Json := do
  let target := fun (_ : Fin 3) => 0
  let before ← Contention.run target {} (prior.2 ++ if closed then [.close] else [])
  guard (state (before.slots 0) == prior.1)
  let route := enter pool role.2 before.sealed (before.slots 0)
  let projected := match route with
    | .direct => []
    | .unavailable => claimAt 2 ++ [.act 2 .release, .act 2 .leave]
    | .create | .reset => claimAt 2 ++ finish 2 true
  let after ← Contention.run target before projected
  let delivered := route != .unavailable
  let reply := (after.jobs 2).reply
  guard (reply == match route with
    | .direct => .pending
    | .unavailable => .unavailable
    | .create | .reset => .reusable)
  guard (Contention.active before == Contention.active after)
  let expected := Json.mkObj [("route", toJson (label route)),
    ("worker", toJson (if delivered then worker role.2 else none)),
    ("slot", toJson (state (after.slots 0))), ("otherActive", toJson (Contention.active after)),
    ("destroys", toJson (allocated (after.slots 0)))]
  return Json.mkObj [("schema", toJson 1), ("mode", toJson "internal-fixture"),
    ("configured", toJson pool), ("prior", toJson prior.1), ("sealed", toJson closed),
    ("context", toJson role.1), ("expected", expected)]

private def rows :=
  contexts.filterMap (row false false ("unused", [])) ++
    priors.flatMap fun prior => [false, true].flatMap fun closed =>
      contexts.filterMap (row true closed prior)

def corpus := String.join (rows.map fun r => r.compress ++ "\n")

def sensitivity : Bool :=
  rows.length == 44 && (rows.map Json.compress).eraseDups.length == 44 &&
  contexts.all fun (_, x) =>
    enter false x false .unused == .direct &&
    if (worker x).isSome then
      enter true x false .unused == .create && enter true x false .dirty == .reset &&
      enter true x true .dirty == .unavailable && enter true x false .resetting == .unavailable
    else enter true x false .unused == .direct && enter true x true .dirty == .direct

end HoiminOracle.ManagedEnvironment.Routing.Cases
