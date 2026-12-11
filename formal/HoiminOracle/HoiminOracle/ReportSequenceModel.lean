import Std

namespace HoiminOracle.ReportSequence

inductive RunId
  | first
  | second
  deriving Repr, DecidableEq, BEq

inductive MutantId
  | alpha
  | beta
  deriving Repr, DecidableEq, BEq

inductive Status
  | survived
  | killed
  | timeout
  | outOfMemory
  | processLimit
  | error
  | notRun
  deriving Repr, DecidableEq, BEq, ReflBEq, LawfulBEq

inductive Termination
  | exitZero
  | exitNonzero
  | timeout
  | outOfMemory
  | processLimit
  | cancelled
  deriving Repr, DecidableEq, BEq

inductive OutputState
  | complete
  | closeTimedOut
  deriving Repr, DecidableEq, BEq

inductive ReusedStatus
  | killed
  | survived
  deriving Repr, DecidableEq, BEq

inductive Outcome
  | executed (termination : Termination) (outputState : OutputState)
  | reused (status : ReusedStatus)
  | notRun
  deriving Repr, DecidableEq, BEq

inductive EventKind
  | runStarted
  | mutantStarted (id : MutantId) (mutantSequence : Nat)
  | mutantFinished (id : MutantId) (mutantSequence : Nat)
      (outcome : Outcome)
  | diagnostic
  | runFinished
  deriving Repr, DecidableEq, BEq

structure Event where
  runId : RunId
  sequence : Nat
  kind : EventKind
  deriving Repr, DecidableEq, BEq

inductive Rejection
  | runNotStarted
  | runAlreadyStarted (runId : RunId)
  | runAlreadyFinished (runId : RunId)
  | runFinishedWithActiveMutants (count : Nat)
  | runIdMismatch (expected received : RunId)
  | notMonotonic (previous received : Nat)
  | mutantAlreadyStarted (id : MutantId) (mutantSequence : Nat)
  | duplicateMutantIdentity (id : MutantId) (mutantSequence : Nat)
  | mutantIdentitySequenceMismatch
      (id : MutantId) (expectedSequence receivedSequence : Nat)
  | mutantNotStarted (id : MutantId) (mutantSequence : Nat)
  deriving Repr, DecidableEq, BEq

structure State where
  last : Option Nat
  runId : Option RunId
  active : List (MutantId × Nat)
  seen : List (MutantId × Nat)
  finished : Bool
  deriving Repr, DecidableEq, BEq

structure Verdict where
  state : State
  rejection : Option Rejection
  deriving Repr, DecidableEq, BEq

def initial : State where
  last := none
  runId := none
  active := []
  seen := []
  finished := false

def classify : Termination → Status
  | .exitZero => .survived
  | .exitNonzero => .killed
  | .timeout => .timeout
  | .outOfMemory => .outOfMemory
  | .processLimit => .processLimit
  | .cancelled => .notRun

def statusOfOutcome : Outcome → Status
  | .executed _ .closeTimedOut => .error
  | .executed termination .complete => classify termination
  | .reused .killed => .killed
  | .reused .survived => .survived
  | .notRun => .notRun

def reportedStatusMatches (outcome : Outcome) (reported : Option Status) : Bool :=
  decide (reported = some (statusOfOutcome outcome))

theorem accepted_status_is_the_derived_status (outcome : Outcome) (reported : Option Status) :
    reportedStatusMatches outcome reported = true ↔ reported = some (statusOfOutcome outcome) := by
  simp [reportedStatusMatches]

theorem close_timeout_cannot_claim_a_conclusive_status (termination : Termination) :
    reportedStatusMatches (.executed termination .closeTimedOut) (some .killed) = false ∧
      reportedStatusMatches (.executed termination .closeTimedOut) (some .survived) = false := by
  exact ⟨rfl, rfl⟩

def Status.conclusive : Status → Bool
  | .killed | .survived => true
  | _ => false

def inconclusiveCount (statuses : List Status) : Nat :=
  (statuses.filter fun status => !status.conclusive).length

theorem conclusive_and_inconclusive_partition (statuses : List Status) :
    statuses.count .killed + statuses.count .survived + inconclusiveCount statuses = statuses.length := by
  induction statuses with
  | nil => rfl
  | cons status rest ih =>
    cases status <;> simp [inconclusiveCount, Status.conclusive] at * <;> omega

def seenSequence? : List (MutantId × Nat) → MutantId → Option Nat
  | [], _ => none
  | (seenId, sequence) :: rest, id =>
      if seenId = id then some sequence else seenSequence? rest id

def reject (state : State) (reason : Rejection) : Verdict where
  state := state
  rejection := some reason

def lifecycleError? (state : State) (event : Event) : Option Rejection :=
  if state.finished then
    some (.runAlreadyFinished (state.runId.getD event.runId))
  else
    match event.kind, state.runId with
    | .runStarted, some _ => some (.runAlreadyStarted event.runId)
    | .runStarted, none => none
    | _, none => some .runNotStarted
    | _, some expected =>
        if event.runId = expected then none
        else some (.runIdMismatch expected event.runId)

def mutantError? (state : State) (event : Event) : Option Rejection :=
  match event.kind with
  | .mutantStarted id mutantSequence =>
      if state.active.contains (id, mutantSequence) then
        some (.mutantAlreadyStarted id mutantSequence)
      else
        match seenSequence? state.seen id with
        | some expectedSequence =>
            if expectedSequence = mutantSequence then
              some (.duplicateMutantIdentity id mutantSequence)
            else
              some (.mutantIdentitySequenceMismatch id expectedSequence mutantSequence)
        | none => none
  | .mutantFinished id mutantSequence _ =>
      match seenSequence? state.seen id with
      | some expectedSequence =>
          if expectedSequence ≠ mutantSequence then
            some (.mutantIdentitySequenceMismatch id expectedSequence mutantSequence)
          else if !state.active.contains (id, mutantSequence) then
            some (.mutantNotStarted id mutantSequence)
          else none
      | none => some (.mutantNotStarted id mutantSequence)
  | .runFinished =>
      if state.active.isEmpty then none
      else some (.runFinishedWithActiveMutants state.active.length)
  | .runStarted | .diagnostic => none

def accept (state : State) (event : Event) : State :=
  let advanced := { state with last := some event.sequence }
  match event.kind with
  | .runStarted => { advanced with runId := some event.runId }
  | .mutantStarted id mutantSequence =>
      { advanced with
          active := (id, mutantSequence) :: state.active
          seen := (id, mutantSequence) :: state.seen }
  | .mutantFinished id mutantSequence _ =>
      { advanced with active := state.active.erase (id, mutantSequence) }
  | .runFinished => { advanced with finished := true }
  | .diagnostic => advanced

def step (state : State) (event : Event) : Verdict :=
  match lifecycleError? state event with
  | some reason => reject state reason
  | none =>
      match mutantError? state event with
      | some reason => reject state reason
      | none =>
          match state.last with
          | some previous =>
              if event.sequence ≤ previous then
                reject state (.notMonotonic previous event.sequence)
              else { state := accept state event, rejection := none }
          | none => { state := accept state event, rejection := none }

def run : State → List Event → State
  | state, [] => state
  | state, event :: rest => run (step state event).state rest

-- The archive reader treats baseline as an ordinary lifecycle event and
-- additionally requires it once, before any mutant starts.
inductive ArchiveEvent where
  | report (event : Event)
  | baseline (runId : RunId) (sequence : Nat)

def ArchiveEvent.event : ArchiveEvent → Event
  | .report event => event
  | .baseline runId sequence => ⟨runId, sequence, .diagnostic⟩

def ArchiveEvent.isBaseline : ArchiveEvent → Bool
  | .report _ => false
  | .baseline .. => true

structure ArchiveState where
  sequence : State := initial
  baselineSeen : Bool := false

def baselineOrderAllows (state : ArchiveState) : ArchiveEvent → Bool
  | .baseline .. => !state.baselineSeen
  | .report ⟨_, _, .mutantStarted ..⟩ => state.baselineSeen
  | .report _ => true

def archiveStep (state : ArchiveState) (event : ArchiveEvent) : Option ArchiveState :=
  let verdict := step state.sequence event.event
  if baselineOrderAllows state event && verdict.rejection.isNone then
    some { sequence := verdict.state, baselineSeen := state.baselineSeen || event.isBaseline }
  else none

def archiveSequenceAccepted (events : List ArchiveEvent) : Bool :=
  (events.foldlM archiveStep ({} : ArchiveState)).any (·.sequence.finished)

theorem accepted_archive_mutant_start_requires_baseline (state : ArchiveState)
    (runId : RunId) (sequence candidateSequence : Nat) (id : MutantId) (next : ArchiveState)
    (accepted : archiveStep state (.report ⟨runId, sequence, .mutantStarted id candidateSequence⟩) =
      some next) : state.baselineSeen = true := by
  cases baseline : state.baselineSeen <;> simp [archiveStep, baselineOrderAllows, baseline] at *

theorem duplicate_baseline_cannot_advance_archive (state : ArchiveState) (runId : RunId) (sequence : Nat)
    (seen : state.baselineSeen = true) :
    archiveStep state (.baseline runId sequence) = none := by
  simp [archiveStep, baselineOrderAllows, seen]

end HoiminOracle.ReportSequence
