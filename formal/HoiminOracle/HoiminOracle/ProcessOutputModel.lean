import Std

namespace HoiminOracle.ProcessOutput

inductive ExecutionKind
  | baseline | mutant | probe
  deriving Repr, DecidableEq, BEq, ReflBEq, LawfulBEq

inductive Termination
  | exitSuccess
  | exitFailure
  | timeout
  | outOfMemory
  | processLimit
  | cancelled
  deriving Repr, DecidableEq, BEq, ReflBEq, LawfulBEq

inductive ProcessOutcome
  | known (termination : Termination)
  | failed
  deriving Repr, DecidableEq, BEq, ReflBEq, LawfulBEq

inductive OutputOutcome
  | complete
  | closeTimedOut
  | failed
  deriving Repr, DecidableEq, BEq, ReflBEq, LawfulBEq

inductive DrainSource
  | stdout | stderr | collector
  deriving Repr, DecidableEq, BEq

-- Ordered evidence from the three output tasks. A definite failure takes
-- precedence over a timeout, with task order breaking ties of the same kind.
def drainEvidence (stdout stderr collector : OutputOutcome) : List (DrainSource × OutputOutcome) :=
  [(.stdout, stdout), (.stderr, stderr), (.collector, collector)]

def selectDrainError (stdout stderr collector : OutputOutcome) : Option (DrainSource × OutputOutcome) :=
  let evidence := drainEvidence stdout stderr collector
  (evidence.find? fun item => item.2 == .failed).orElse
    (fun _ => evidence.find? fun item => item.2 == .closeTimedOut)

inductive Status
  | killed
  | survived
  | timeout
  | outOfMemory
  | processLimit
  | notRun
  | error
  deriving Repr, DecidableEq, BEq, ReflBEq, LawfulBEq

inductive FailureSource
  | process | output
  deriving Repr, DecidableEq, BEq

def failureDiagnostics (processFailed outputFailed admissionRefused : Bool) : List FailureSource :=
  if outputFailed && admissionRefused then
    .output :: (if processFailed then [.process] else [])
  else if processFailed then [.process]
  else if outputFailed then [.output]
  else []

inductive AdmissionRefusal
  | ownedLimit | filesystemReserve
  deriving DecidableEq

inductive JoinDiagnostic
  | admission (refusal : AdmissionRefusal)
  | spool | pipe | join | closeTimeout | process
  deriving DecidableEq

def preferRecordedRefusal (recorded : Option AdmissionRefusal) (drain : Option JoinDiagnostic) :
    List JoinDiagnostic :=
  match recorded with
  | none => drain.toList
  | some refusal =>
      let primary := JoinDiagnostic.admission refusal
      primary :: (drain.toList.filter (fun error => decide (error ≠ primary)))

def mutantJoinDiagnostics (recorded : Option AdmissionRefusal) (drain : Option JoinDiagnostic)
    (processFailed : Bool) : List JoinDiagnostic :=
  match preferRecordedRefusal recorded drain with
  | .admission refusal :: rest =>
      .admission refusal :: (rest ++ if processFailed then [.process] else [])
  | errors => if processFailed then [.process] else errors.filter (fun error => decide (error ≠ .closeTimeout))

def preserveObservedSpool (recorded drain : Option JoinDiagnostic) : List JoinDiagnostic :=
  match recorded with
  | none => drain.toList
  | some (.admission refusal) => preferRecordedRefusal (some refusal) drain
  | some known =>
      match drain with
      | none => [known]
      | some .closeTimeout => [known, .closeTimeout]
      | some error =>
          if error = known then [known] else [error, known]

structure Decision where
  failure : Option FailureSource := none
  status : Option Status
  termination : Option Termination
  outputIncomplete : Bool
  diagnostic : Bool
  continueRun : Bool
  deriving Repr, DecidableEq, BEq

def Decision.fatal (decision : Decision) : Bool := decision.failure.isSome

def classify : Termination → Status
  | .exitSuccess => .survived
  | .exitFailure => .killed
  | .timeout => .timeout
  | .outOfMemory => .outOfMemory
  | .processLimit => .processLimit
  | .cancelled => .notRun

def decideOutcome : ExecutionKind → ProcessOutcome → OutputOutcome → Decision
  | _, .failed, _ =>
      { failure := some .process, status := none, termination := none,
        outputIncomplete := false, diagnostic := false, continueRun := false }
  | .mutant, .known termination, .complete =>
      { status := some (classify termination), termination := some termination,
        outputIncomplete := false, diagnostic := false, continueRun := true }
  | _, .known termination, .complete =>
      { status := none, termination := some termination,
        outputIncomplete := false, diagnostic := false, continueRun := true }
  | .mutant, .known termination, .closeTimedOut =>
      { status := some .error, termination := some termination,
        outputIncomplete := true, diagnostic := true, continueRun := true }
  | _, .known _, _ =>
      { failure := some .output, status := none, termination := none,
        outputIncomplete := false, diagnostic := false, continueRun := false }

-- No previously recorded spool error. The collector supplies the
-- cleanup evidence independently of the diagnostic selected above.
structure Drain where
  stdout : OutputOutcome
  stderr : OutputOutcome
  collector : OutputOutcome
  deriving Repr, DecidableEq

def Drain.failure (d : Drain) := selectDrainError d.stdout d.stderr d.collector

def Drain.outcome (d : Drain) : OutputOutcome :=
  (d.failure.map Prod.snd).getD .complete

-- Rust retains the source for I/O failures but shares one timeout code.
inductive DrainCode
  | clean
  | timeout
  | failed (source : DrainSource)
  deriving DecidableEq

def Drain.code (d : Drain) : DrainCode :=
  match d.failure with
  | some (s, .failed) => .failed s
  | some (_, .closeTimedOut) => .timeout
  | _ => .clean

-- await_output aborts stderr on a definite stdout failure. It then
-- folds the earlier tasks into the collector result in reverse order.
private def pick (source : DrainSource) (task : OutputOutcome)
    (later : Option (DrainSource × OutputOutcome)) : Option (DrainSource × OutputOutcome) :=
  match task, later with
  | .complete, _ | .closeTimedOut, some (_, .failed) => later
  | _, _ => some (source, task)

def Drain.operational (d : Drain) : Option (DrainSource × OutputOutcome) :=
  let stderr := if d.stdout == .failed then .complete else d.stderr
  pick .stdout d.stdout (pick .stderr stderr (pick .collector d.collector none))

def Drain.joined (d : Drain) := d.collector != .closeTimedOut

def Drain.record (prior : Bool) (d : Drain) := prior && d.joined

def Drain.decision (d : Drain) (t : Termination) :=
  decideOutcome .mutant (.known t) d.outcome

def drainJoinSensitivity : Bool :=
  let pipe : Drain := ⟨.closeTimedOut, .complete, .complete⟩
  let pending : Drain := ⟨.complete, .complete, .closeTimedOut⟩
  let failure : Drain := ⟨.failed, .complete, .closeTimedOut⟩
  pipe.joined != (pipe.outcome != .closeTimedOut) &&
  pending.joined != (pending.decision .exitSuccess).continueRun &&
  failure.joined != (failure.outcome != .closeTimedOut)

def executions : List ExecutionKind := [.baseline, .mutant, .probe]

def processOutcomes : List ProcessOutcome := [
  .known .exitSuccess,
  .known .exitFailure,
  .known .timeout,
  .known .outOfMemory,
  .known .processLimit,
  .known .cancelled,
  .failed
]

def outputOutcomes : List OutputOutcome := [.complete, .closeTimedOut, .failed]

def drainAssignments : List (OutputOutcome × OutputOutcome × OutputOutcome) :=
  outputOutcomes.flatMap fun stdout => outputOutcomes.flatMap fun stderr =>
    outputOutcomes.map fun collector => (stdout, stderr, collector)

def drainErrorSensitivity : Bool :=
  let evidence := drainEvidence .closeTimedOut .failed .complete
  let broken := evidence.find? fun item => item.2 != .complete
  selectDrainError .closeTimedOut .failed .complete == some (.stderr, .failed) &&
    selectDrainError .closeTimedOut .failed .complete != broken

def assignments : List (ExecutionKind × ProcessOutcome × OutputOutcome) :=
  executions.flatMap fun execution =>
    processOutcomes.flatMap fun process =>
      outputOutcomes.map fun output => (execution, process, output)

def safeDecision (execution : ExecutionKind) (process : ProcessOutcome)
    (output : OutputOutcome) : Bool :=
  let decision := decideOutcome execution process output
  let degradable := execution == .mutant && process matches .known _ &&
    output == .closeTimedOut
  let normal := output == .complete && process matches .known _
  let expectedFailure :=
    match process with
    | .failed => some FailureSource.process
    | .known _ => if degradable || normal then none else some .output
  (decision.failure == expectedFailure) &&
    (decision.outputIncomplete == degradable) &&
    (decision.diagnostic == degradable) &&
    (decision.continueRun == !decision.fatal) &&
    (degradable → decision.status == some .error) &&
    (decision.termination.isSome == !decision.fatal)

def allSafe : Bool := assignments.all fun entry =>
  safeDecision entry.1 entry.2.1 entry.2.2

def brokenDegradeBaseline : ExecutionKind → ProcessOutcome → OutputOutcome → Decision
  | _, .known termination, .closeTimedOut =>
      { status := some .error, termination := some termination,
        outputIncomplete := true, diagnostic := true, continueRun := true }
  | execution, process, output => decideOutcome execution process output

def brokenLoseTermination : ExecutionKind → ProcessOutcome → OutputOutcome → Decision
  | .mutant, .known _, .closeTimedOut =>
      { status := some .error, termination := none,
        outputIncomplete := true, diagnostic := true, continueRun := true }
  | execution, process, output => decideOutcome execution process output

def brokenClassifyTermination : ExecutionKind → ProcessOutcome → OutputOutcome → Decision
  | .mutant, .known termination, .closeTimedOut =>
      { status := some (classify termination), termination := some termination,
        outputIncomplete := true, diagnostic := true, continueRun := true }
  | execution, process, output => decideOutcome execution process output

def brokenSwallowProcessFailure : ExecutionKind → ProcessOutcome → OutputOutcome → Decision
  | .mutant, .failed, .closeTimedOut =>
      { status := some .error, termination := none,
        outputIncomplete := true, diagnostic := true, continueRun := true }
  | execution, process, output => decideOutcome execution process output

def brokenStopAfterError : ExecutionKind → ProcessOutcome → OutputOutcome → Decision
  | .mutant, .known termination, .closeTimedOut =>
      { status := some .error, termination := some termination,
        outputIncomplete := true, diagnostic := true, continueRun := false }
  | execution, process, output => decideOutcome execution process output

def brokenPreferOutput : ExecutionKind → ProcessOutcome → OutputOutcome → Decision
  | execution, .failed, .failed =>
      { decideOutcome execution .failed .failed with failure := some .output }
  | execution, process, output => decideOutcome execution process output

def sensitivityPasses : Bool :=
  brokenDegradeBaseline .baseline (.known .exitSuccess) .closeTimedOut !=
      decideOutcome .baseline (.known .exitSuccess) .closeTimedOut &&
    brokenDegradeBaseline .probe (.known .exitSuccess) .closeTimedOut !=
      decideOutcome .probe (.known .exitSuccess) .closeTimedOut &&
    brokenLoseTermination .mutant (.known .timeout) .closeTimedOut !=
      decideOutcome .mutant (.known .timeout) .closeTimedOut &&
    brokenClassifyTermination .mutant (.known .exitSuccess) .closeTimedOut !=
      decideOutcome .mutant (.known .exitSuccess) .closeTimedOut &&
    brokenSwallowProcessFailure .mutant .failed .closeTimedOut !=
      decideOutcome .mutant .failed .closeTimedOut &&
    brokenStopAfterError .mutant (.known .exitFailure) .closeTimedOut !=
      decideOutcome .mutant (.known .exitFailure) .closeTimedOut &&
    brokenPreferOutput .probe .failed .failed != decideOutcome .probe .failed .failed

end HoiminOracle.ProcessOutput
