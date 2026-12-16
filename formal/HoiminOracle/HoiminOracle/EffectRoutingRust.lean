import HoiminOracle.EffectRoutingProofs

namespace HoiminOracle.EffectRouting

-- Compare the compiled Rust classifier itself with the model. Request
-- payloads are moved unchanged. Rust checks coverage of RunEffect,
-- while exhaustive and unique cover the domain on the Lean side.
private def variant [Repr α] (x : α) : String :=
  (((reprStr x).splitOn ".").getLastD "").capitalize

private def patternFor (e : Effect) : String :=
  "RunEffect::" ++ variant e ++ "(_)"

private def arm (e : Effect) : String :=
  let v := variant e
  let output := if route e == .serial then "Serial(SerialEffect::" ++ v ++ "(v))"
    else variant (route e) ++ "(v)"
  "        RunEffect::" ++ v ++ "(v) => Dispatch::" ++ output ++ ","

def render : String :=
  let guards := (effects.filter guarded).map patternFor
  let direct := effects.filter fun e => route e != .blocking && route e != .serial
  let blocking := effects.filter fun e => route e == .blocking
  let serial := effects.filter fun e => route e == .serial
  String.intercalate "\n" [
    "//! The Lean effect routing audit checks this exhaustive table.",
    "use super::{Dispatch, RunEffect, SerialEffect};",
    "",
    "pub(super) fn is_disk_guarded_dispatch(effect: &RunEffect) -> bool {",
    "    matches!(",
    "        effect,",
    "        " ++ String.intercalate " | " guards,
    "    )",
    "}",
    "",
    "pub(super) fn route(effect: RunEffect) -> Dispatch {",
    "    match effect {",
    String.intercalate "\n" (direct.map arm),
    "        " ++ String.intercalate "\n        | " (blocking.map patternFor) ++
      " => Dispatch::Blocking(effect),",
    String.intercalate "\n" (serial.map arm),
    "    }",
    "}",
    ""]

end HoiminOracle.EffectRouting
