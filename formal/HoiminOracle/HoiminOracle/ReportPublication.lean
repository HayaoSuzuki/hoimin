import HoiminOracle.WorkerSettlementRecoveryInterruptSchedulerReceipt

namespace HoiminOracle.ReportPublication

open WorkerSettlement.Recovery.Interrupt.Scheduler.Receipt (publicationExit)

structure Report where
  data : Nat
  code : Nat
  finalEvent : Bool
  deriving Repr, DecidableEq, Hashable

def complete : Report := ⟨1, 0, true⟩
def incomplete : Report := ⟨2, 4, true⟩
def reports := [complete, incomplete, ⟨3, 3, true⟩, ⟨4, 4, false⟩, ⟨5, 130, true⟩]

inductive Phase | initial | writing | sealed | synced | checked | finished
  deriving Repr, DecidableEq, Hashable
inductive Failure
  | occupied | capacity | write | close | sync | readback | publish | live | deadline | interrupt
  deriving Repr, DecidableEq, Hashable
inductive Result | pending | saved | failed (reason : Failure)
  deriving Repr, DecidableEq, Hashable
inductive Entry | vacant | existing (id : Nat) | published (file data : Nat)
  deriving Repr, DecidableEq, Hashable
inductive Run | notStarted | running | ended | summary (code : Nat)
  deriving Repr, DecidableEq, Hashable

structure Readback where
  file : Nat
  decoded : Nat
  accepted : Bool
  deriving Repr, DecidableEq, Hashable

structure State where
  phase : Phase := .initial
  report : Report := complete
  destination : Entry := .vacant
  temporary : Bool := false
  synced : Bool := false
  readback : Readback := ⟨0, 0, false⟩
  result : Result := .pending
  run : Run := .notStarted
  tested : Bool := false
  command : Option Nat := none
  deriving Repr, DecidableEq, Hashable

-- Existing entries carry the protected identity. Each failure carries
-- the diagnostic reason, including after the live run has ended.
def State.fail (s : State) (f : Failure) : State :=
  { s with phase := .finished, result := .failed f }

def State.ended (s : State) := s.run == .ended || s.run == .summary s.report.code
def State.good (s : State) : Readback := ⟨1, s.report.data, true⟩

def State.exitCode (s : State) := publicationExit s.report.code (match s.result with
  | .failed .interrupt => .interrupted
  | .failed .deadline => .timeout
  | .failed _ => .refused
  | _ => .saved)

inductive Action
  | start (report : Report) (occupied : Bool)
  | failWrite (capacity : Bool)
  | test | finishRun | failLive
  | close (passed : Bool) | sync (passed : Bool)
  | read (response : Readback)
  | compete | publish (file : Nat) (passed : Bool)
  | stop (interrupt : Bool)
  | discard | finishCommand
  deriving Repr, DecidableEq

def actions (s : State) : List Action :=
  (reports.flatMap fun r => [Action.start r false, .start r true]) ++
  [.failWrite false, .failWrite true, .test, .finishRun, .failLive, .close true, .close false,
   .sync true, .sync false, .compete, .read s.good, .read { s.good with accepted := false },
   .read { s.good with file := 2 }, .read { s.good with decoded := s.report.data + 1 },
   .publish 1 true, .publish 1 false, .publish 2 true, .stop false, .stop true,
   .discard, .finishCommand]

def step (s : State) (a : Action) : Option State := do
  match a with
  | .start report occupied =>
    guard (s.phase == .initial)
    if occupied then return { s with report, destination := .existing 41 }.fail .occupied
    return { s with report, phase := .writing, temporary := true, run := .running }
  | .failWrite capacity =>
    guard (s.phase == .writing)
    return s.fail (if capacity then .capacity else .write)
  | .test =>
    guard (s.run == .running && !s.tested)
    return { s with tested := true }
  | .finishRun =>
    guard (s.run == .running)
    return { s with run := if s.report.finalEvent then .summary s.report.code else .ended }
  | .failLive =>
    guard (s.run == .running)
    let code := if s.report.code == 130 then 130 else 2
    let t := { s with run := .ended, report := { s.report with code, finalEvent := false } }
    return if s.result == .pending then t.fail .live else t
  | .close passed =>
    guard (s.phase == .writing && s.ended)
    return if passed then { s with phase := .sealed } else s.fail .close
  | .sync passed =>
    guard (s.phase == .sealed)
    return if passed then { s with phase := .synced, synced := true } else s.fail .sync
  | .read response =>
    guard (s.phase == .synced)
    return if response == s.good && s.report.finalEvent then
      { s with phase := .checked, readback := response } else s.fail .readback
  | .compete =>
    guard (s.temporary && s.result == .pending && s.destination == .vacant)
    return { s with destination := .existing 42 }
  | .publish file passed =>
    guard (s.phase == .checked)
    if s.destination != .vacant then return s.fail .occupied
    if file != 1 || !passed then return s.fail .publish
    return { s with
      phase := .finished, result := .saved, temporary := false,
      destination := .published file s.report.data }
  | .stop interrupt =>
    guard (s.temporary && s.result == .pending && s.ended)
    return s.fail (if interrupt then .interrupt else .deadline)
  | .discard =>
    guard (s.phase == .finished && s.temporary)
    return { s with temporary := false }
  | .finishCommand =>
    guard (s.phase == .finished && s.run != .running && s.command.isNone)
    return { s with command := some s.exitCode }

def safe (s : State) : Bool :=
  ((s.result != .pending) == (s.phase == .finished)) &&
  ((s.destination == .published 1 s.report.data) == (s.result == .saved)) &&
  (s.result != .saved || (s.synced && s.report.finalEvent && s.readback == s.good &&
    !s.temporary && s.exitCode == s.report.code)) &&
  (match s.run with | .summary code => s.report.finalEvent && code == s.report.code | _ => true) &&
  (s.command.isNone || (s.result != .pending && s.run != .running && s.command == some s.exitCode))

end HoiminOracle.ReportPublication
