import HoiminOracle.WorkerSettlementFailureProofs

namespace HoiminOracle.WorkerSettlement.Recovery

-- A generic failure of a replacement output reissues the same candidate
-- event with a fresh effect ID. Only an acknowledgement moves the cursor.
inductive Input | ack | fail | delivery | defer
  deriving Repr, DecidableEq

inductive Reason | original | replacement | delivery
  deriving Repr, DecidableEq

inductive Issue | failed | deferred
  deriving Repr, DecidableEq

inductive Mode
  | drain (more : Nat) (reissued : Bool)
  | diagnostic (reason : Reason)
  | cleanup (broken : Bool)
  | cleanupDiagnostic (broken : Bool) (issue : Issue)
  | report (issue : Option Issue)
  | closeSession
  | done
  deriving Repr, DecidableEq

def outputs (reissued : Bool) : Nat → Mode
  | 0 => .diagnostic (if reissued then .replacement else .original)
  | n+1 => .drain n reissued

def initial (kind : Failure.Kind) (pending : Nat) : Mode :=
  match kind with
  | .effect => outputs false pending
  | .delivery => .diagnostic .delivery

def afterCleanup (broken : Bool) (issue : Option Issue) : Mode :=
  if broken then .done else .report issue

def step (session : Bool) : Mode → Input → Option Mode
  | .drain n reissued, .ack => some (outputs reissued n)
  | .drain n _, .fail => some (.drain n true)
  | .drain .., .delivery => some (.diagnostic .delivery)
  | .diagnostic reason, .ack | .diagnostic reason, .fail =>
    some (.cleanup (reason == .delivery))
  | .diagnostic _, .delivery => some (.cleanup true)
  | .cleanup broken, .ack => some (afterCleanup broken none)
  | .cleanup broken, .fail => some (.cleanupDiagnostic broken .failed)
  | .cleanup broken, .defer => some (.cleanupDiagnostic broken .deferred)
  | .cleanupDiagnostic broken issue, .ack | .cleanupDiagnostic broken issue, .fail =>
    some (afterCleanup broken (some issue))
  | .cleanupDiagnostic .., .delivery => some .done
  | .report _, .ack => some (if session then .closeSession else .done)
  | .report _, .fail | .report _, .delivery => some .done
  | .closeSession, .ack | .closeSession, .fail => some .done
  | _, _ => none

def run (session : Bool) : Mode → List Input → Option Mode
  | m, [] => some m
  | m, e :: es => (step session m e).bind (fun next => run session next es)

def Mode.pending : Mode → Nat
  | .drain n _ => n + 1
  | _ => 0

def retry : Mode → Input → Bool
  | .drain .., .fail => true
  | _, _ => false

-- Count retries only while draining. Diagnostic and final report
-- failures consume their request permanently.
def retries (session : Bool) : Mode → List Input → Nat
  | _, [] => 0
  | m, e :: es => (if retry m e then 1 else 0) +
      (step session m e).elim 0 (fun next => retries session next es)

def rank (session : Bool) : Mode → Nat
  | .drain n _ => n + 1 + (if session then 5 else 4)
  | .diagnostic reason => if reason == .delivery then 3 else if session then 5 else 4
  | .cleanup broken => if broken then 2 else if session then 4 else 3
  | .cleanupDiagnostic broken _ => if broken then 1 else if session then 3 else 2
  | .report _ => if session then 2 else 1
  | .closeSession => 1
  | .done => 0

-- There is no absolute bound on the number of reissues.
theorem repeated (session : Bool) (more k : Nat) :
    run session (.drain more true) (List.replicate k .fail) =
      some (.drain more true) := by
  induction k with
  | zero => rfl
  | succ k ih => rw [List.replicate_succ]; exact ih

end HoiminOracle.WorkerSettlement.Recovery
