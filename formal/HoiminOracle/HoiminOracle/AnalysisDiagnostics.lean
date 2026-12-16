import Std

namespace HoiminOracle.AnalysisDiagnostics

inductive Selection | ordinary | selected | emptySelection
  deriving DecidableEq, Repr

inductive Spool | absent | empty | populated
  deriving DecidableEq, Repr

structure Input where
  selection : Selection
  moreTargets : Bool
  spool : Spool
  truncated : Bool
  diagnostics : List Nat
  deriving DecidableEq, Repr

inductive Request | nextFile | read | verify
  deriving DecidableEq, Repr

inductive Error | missingSpool | missingCandidate
  deriving DecidableEq, Repr

-- Validate the saved analysis only once the output queue drains.
def handoff (i : Input) : Except Error Request :=
  if i.selection == .ordinary && i.truncated then .ok .verify
  else match i.spool with
  | .absent =>
    if i.moreTargets && !i.truncated then .ok .nextFile
    else if i.selection == .ordinary then .ok .verify else .error .missingSpool
  | .empty =>
    if i.selection == .selected then .error .missingCandidate else .ok .verify
  | .populated => .ok .read

inductive Stop | cancel | deadline | failure
  deriving DecidableEq, Repr

inductive Event | finish | ack (index : Nat) | stop (reason : Stop)
  deriving DecidableEq, Repr

inductive Reply | accepted | duplicate | late | invalid (reason : Error)
  deriving DecidableEq, Repr

inductive State
  | analyzing
  | warning (index : Nat)
  | released (request : Request)
  | stopped (index : Nat) (reason : Stop)
  deriving DecidableEq, Repr

structure Change where
  state : State
  reply : Reply
  emitted : Option Nat := none
  deriving DecidableEq, Repr

-- Rejections have no successor in Rust. Reuse the input snapshot so
-- replay can independently probe other arrivals from the same point.
def reject (s : State) (reply : Reply) : Change := ⟨s, reply, none⟩

def advance (i : Input) (prior : State) (index : Nat) : Change :=
  match i.diagnostics[index]? with
  | some message => ⟨.warning index, .accepted, some message⟩
  | none =>
    match handoff i with
    | .ok request => ⟨.released request, .accepted, none⟩
    | .error err => reject prior (.invalid err)

def step (i : Input) (s : State) (event : Event) : Option Change :=
  match s, event with
  | .analyzing, .finish => some (advance i s 0)
  | .warning k, .ack n =>
    if n < k then some (reject s .duplicate)
    else if n = k then some (advance i s (k + 1)) else none
  | .warning k, .stop reason => some ⟨.stopped k reason, .accepted, none⟩
  | .released _, .ack n =>
    if n < i.diagnostics.length then some (reject s .duplicate) else none
  | .stopped k reason, .ack n =>
    if n > k then none
    else if n < k || reason == .failure then some (reject s .duplicate)
    else some (reject s .late)
  | _, .finish => some (reject s .duplicate)
  | _, _ => none

def State.acknowledged (i : Input) : State → Nat
  | .analyzing => 0
  | .warning k | .stopped k _ => k
  | .released _ => i.diagnostics.length

def State.issued (i : Input) : State → Nat
  | .analyzing => 0
  | .warning k | .stopped k _ => k + 1
  | .released _ => i.diagnostics.length

def State.exit (i : Input) : State → Nat
  | .analyzing => 0
  | .warning _ | .stopped _ .deadline => 4
  | .stopped _ .cancel => 130
  | .stopped _ .failure => 2
  | .released _ => if i.truncated || !i.diagnostics.isEmpty then 4 else 0

def record (e : Event) (reply : Reply) : List Nat :=
  match e, reply with
  | .ack n, .accepted => [n]
  | _, _ => []

-- These two histories come solely from actual transitions. Values may
-- repeat, but each accepted acknowledgement carries its own index.
inductive Reached (i : Input) : State → List Nat → List Nat → Prop
  | start : Reached i .analyzing [] []
  | next {s sent acks e change} :
    Reached i s sent acks → step i s e = some change →
    Reached i change.state (sent ++ change.emitted.toList) (acks ++ record e change.reply)

def State.valid (i : Input) : State → Prop
  | .analyzing => True
  | .warning k | .stopped k _ => k < i.diagnostics.length
  | .released request => handoff i = .ok request

def Invariant (i : Input) (s : State) (sent acks : List Nat) : Prop :=
  s.valid i ∧ sent = i.diagnostics.take (s.issued i) ∧ acks = List.range (s.acknowledged i)

end HoiminOracle.AnalysisDiagnostics
