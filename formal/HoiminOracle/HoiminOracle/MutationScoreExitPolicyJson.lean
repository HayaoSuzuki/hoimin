import HoiminOracle.MutationScoreExitPolicyModel
import Lean.Data.Json

namespace HoiminOracle.MutationScoreExitPolicy.Wire

def statusName : Status → String
  | .killed => "killed"
  | .survived => "survived"
  | .timeout => "timeout"
  | .outOfMemory => "out_of_memory"
  | .processLimit => "process_limit"
  | .error => "error"
  | .notRun => "not_run"

def statusesJson (statuses : List Status) : Lean.Json :=
  .arr (statuses.toArray.map fun status => .str (statusName status))

def countsJson (counts : Counts) : Lean.Json := Lean.Json.mkObj [
  ("killed", Lean.toJson counts.killed),
  ("survived", Lean.toJson counts.survived),
  ("timeout", Lean.toJson counts.timeout),
  ("out_of_memory", Lean.toJson counts.outOfMemory),
  ("process_limit", Lean.toJson counts.processLimit),
  ("error", Lean.toJson counts.error),
  ("not_run", Lean.toJson counts.notRun),
  ("inconclusive", Lean.toJson (inconclusive counts)) ]

def fractionJson : Option ExactFraction → Lean.Json
  | none => .null
  | some score => Lean.Json.mkObj [
      ("numerator", Lean.toJson score.numerator),
      ("denominator", Lean.toJson score.denominator) ]

-- Keep the model ratio exact in the generated fixture. The CLI
-- comparison handles the conversion to the public number format.
def countsWithScore (o : Observation) : Lean.Json :=
  (countsJson o.counts).setObjVal! "score" (fractionJson o.score)

end HoiminOracle.MutationScoreExitPolicy.Wire
