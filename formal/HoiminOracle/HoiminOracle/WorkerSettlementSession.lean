import HoiminOracle.WorkerSettlementPolicy
import HoiminOracle.SessionModel

namespace HoiminOracle.WorkerSettlement.Stream.Session
open SessionAudit

def status : SessionAudit.Status → ResultLifecycle.Status
  | .killed => .killed
  | .survived => .survived
  | .timeout => .timeout
  | .outOfMemory => .outOfMemory
  | .processLimit => .processLimit
  | .error => .error
  | .notRun => .notRun

def delivered (v : Verdict) : Option ResultLifecycle.Status :=
  v.storedResult.map fun row => status row.status

theorem determinate (st : SessionAudit.Status) :
    (reuse (some (status st))).isSome = st.isDeterminate := by
  cases st <;> rfl

-- Compare both decisions at exactly the same session snapshot. Valid
-- writes for a new or inconclusive row succeed. Reusing a conclusive row
-- corresponds to an immutable entry and a rejected duplicate write.
theorem lookup_write (db : SessionAudit.State) (handler : Handler) (run : Run)
    (mutant : Mutant) (result : SessionAudit.Status) (payload : Payload)
    (accepted : (SessionAudit.step db (.lookup handler run mutant)).rejection = none) :
    let row := delivered (SessionAudit.step db (.lookup handler run mutant))
    let write := SessionAudit.step db (.persist handler run mutant result payload .valid)
    if (reuse row).isSome then
      write.rejection = some .duplicateResult ∧ write.state = db
    else
      write.rejection = none ∧
      write.state = replaceResult db ⟨run, mutant, result, payload⟩ := by
  simp only [SessionAudit.step, lookupResult, persistResult] at accepted ⊢
  repeat' split at accepted
  all_goals first | contradiction | simp_all [accept, reject, delivered]
  all_goals
    cases found : findResult db run mutant with
    | none => simp [reuse]
    | some old =>
      cases h : old.status <;>
        simp [h, status, reuse, SessionAudit.Status.isDeterminate]

theorem plan_write (p : Plan) (id : Nat) (enabled : p.lookup id = true)
    (db : SessionAudit.State) (handler : Handler) (run : Run)
    (mutant : Mutant) (result : SessionAudit.Status) (payload : Payload)
    (accepted : (SessionAudit.step db (.lookup handler run mutant)).rejection = none)
    (source : p.stored[id]?.join = delivered (SessionAudit.step db (.lookup handler run mutant))) :
    let write := SessionAudit.step db (.persist handler run mutant result payload .valid)
    if (p.cached id).isSome then
      write.rejection = some .duplicateResult ∧ write.state = db
    else
      write.rejection = none ∧
      write.state = replaceResult db ⟨run, mutant, result, payload⟩ := by
  simpa only [Plan.cached, enabled, ite_true, source] using
    lookup_write db handler run mutant result payload accepted

end HoiminOracle.WorkerSettlement.Stream.Session
