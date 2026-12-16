import HoiminOracle.BaselineCancellation
import HoiminOracle.ProcessOutputModel

namespace HoiminOracle.BaselineOutput.Handoff

open HoiminOracle.ProcessOutput

-- Stderr diagnostics precede one request for the baseline event on
-- stdout. A failed token lookup or open produces no spool header.
inductive Notice where
  | header
  | body (event : Entry)
  | warning
  deriving BEq

def diagnostics (termination : Termination) (file : Option Loop.Result) : List Notice :=
  if termination = .exitSuccess then [] else
  match file with
  | none => [.warning]
  | some r =>
    .header :: r.output.events.map Notice.body ++
      (if r.remaining = 0 then [] else [.warning])

-- One outcome per entered report operation. Expiry here occurs after
-- admission, so the active write can finish. Drop cases describe a
-- successful worker that outlives the caller at the shutdown cutoff.
inductive Attempt where
  | ok | writeError | flushError | panic | expire | dropWrite | dropFlush
  deriving BEq, DecidableEq, Repr

inductive Reply where
  | acknowledged | ioFailure | unavailable | refused | dropped
  deriving BEq, DecidableEq, Repr

structure Trace where
  stderr : List Notice := []
  stdout : Bool := false
  lateDiagnostic : Option Notice := none
  lateOutput : Bool := false
  reply : Reply
  expired : Bool := false

def Trace.settled (t : Trace) : List Notice := t.stderr ++ t.lateDiagnostic.toList
def Trace.settledOutput (t : Trace) : Bool := t.stdout || t.lateOutput

def Trace.push (n : Notice) (t : Trace) : Trace := { t with stderr := n :: t.stderr }

-- Only the primary operation can produce the outer effect's reply.
def primary : Attempt → Trace
  | .ok => { stdout := true, reply := .acknowledged }
  | .writeError => { reply := .ioFailure }
  | .flushError => { stdout := true, reply := .ioFailure }
  | .panic => { reply := .unavailable }
  | .expire => { stdout := true, reply := .acknowledged, expired := true }
  | .dropWrite => { lateOutput := true, reply := .dropped, expired := true }
  | .dropFlush => { stdout := true, reply := .dropped, expired := true }

-- Ordinary diagnostic failures end the export, but the shell still
-- calls report.handle with the original request. A missing handler or
-- expired admission prevents that request from entering the writer.
def dispatch (output : Attempt) (outcome : Nat → Attempt) (index : Nat) :
    List Notice → Trace
  | [] => primary output
  | n :: rest =>
    match outcome index with
    | .ok => (dispatch output outcome (index + 1) rest).push n
    | .writeError => primary output
    | .flushError => (primary output).push n
    | .panic => { reply := .unavailable }
    | .expire => { stderr := [n], reply := .refused, expired := true }
    | .dropWrite => { lateDiagnostic := some n, reply := .dropped, expired := true }
    | .dropFlush => { stderr := [n], reply := .dropped, expired := true }

def Trace.quiescent (t : Trace) : Bool :=
  match t.reply with
  | .unavailable | .dropped => false
  | _ => true

-- Explicit flush after the effect or a dropped wait, with no fresh
-- failure on flush. A successful late join restores an idle handler.
def Trace.canFlush (t : Trace) : Bool := !t.expired && t.reply != .unavailable

def Trace.ack (t : Trace) (requestId : Nat) : Option Nat :=
  if t.reply = .acknowledged then some requestId else none

end HoiminOracle.BaselineOutput.Handoff
