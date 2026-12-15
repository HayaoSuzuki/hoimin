import HoiminOracle.ReportPublication
import HoiminOracle.ReportStaging

namespace HoiminOracle.ReportExport

inductive Operation | idle | syncing | reading | installing
  deriving Repr, DecidableEq, Hashable
inductive Alias | absent | owned | retained
  deriving Repr, DecidableEq, Hashable

structure State where
  output : ReportPublication.State := {}
  budget : ReportStaging.State := {}
  footer : Bool := false
  operation : Operation := .idle
  unconfirmed : Option Nat := none
  alias : Alias := .absent
  deriving Repr, DecidableEq, Hashable

inductive Action
  | start (limited : Bool)
  | feed | reserve (low : Bool) | settle (passed : Bool)
  | finishRun | failLive | observeFailure | close
  | beginSync | finishSync (passed : Bool)
  | beginRead | finishRead (accepted : Bool)
  | compete | stop (interrupt : Bool)
  | beginInstall | finishInstall (passed link : Bool)
  | settleAlias (removed : Bool)
  | stopWaiting (interrupt : Bool) | stopDuringCleanup (interrupt : Bool)
  | stopDuringRemoval (interrupt : Bool)
  | cancel | discard | finishCommand
  deriving Repr, DecidableEq

def actions : List Action :=
  [.start false, .start true, .feed, .reserve false, .reserve true, .settle true, .settle false,
   .finishRun, .failLive, .observeFailure, .close, .beginSync, .finishSync true, .finishSync false,
   .beginRead, .finishRead true, .finishRead false, .compete, .stop false, .stop true,
   .beginInstall, .finishInstall true false, .finishInstall true true, .finishInstall false false,
   .settleAlias true, .settleAlias false, .stopWaiting false, .stopWaiting true,
   .stopDuringCleanup false, .stopDuringCleanup true,
   .stopDuringRemoval false, .stopDuringRemoval true, .cancel,
   .discard, .finishCommand]

def step (s : State) (a : Action) : Option State := do
  let p := s.output
  let b := s.budget
  let pub := ReportPublication.step p
  let stage := ReportStaging.step ReportStaging.exporting b
  match a with
  | .start limited =>
    let r := if limited then ReportPublication.incomplete else ReportPublication.complete
    return { s with output := ← pub (.start r false) }
  | .feed =>
    guard (p.phase == .writing && p.run == .running)
    return { s with budget := ← stage (.feed 1) }
  | .reserve low =>
    guard (p.phase == .writing && !s.footer)
    return { s with budget := ← stage (.reserve 1 (if low then ReportStaging.low else {})) }
  | .settle passed =>
    let footer := s.footer || (p.phase == .writing && p.ended && b.phase == .writing && passed)
    return { s with footer, budget := ← stage (.settle (if passed then 1 else 0) passed) }
  | .finishRun =>
    guard (b.pending == 0)
    return { s with output := ← pub .finishRun }
  | .failLive => return { s with output := ← pub .failLive }
  | .observeFailure =>
    guard (b.phase == .failed)
    return { s with output := ← pub (.failWrite (b.error != some .io)) }
  | .close =>
    guard (b.phase == .writing && s.footer && b.pending == 0)
    return { s with output := ← pub (.close true) }
  | .beginSync =>
    guard (p.phase == .sealed && s.operation == .idle)
    return { s with operation := .syncing }
  | .finishSync passed =>
    guard (s.operation == .syncing)
    let output ← if p.phase == .sealed then pub (.sync passed) else some p
    return { s with output, operation := .idle }
  | .beginRead =>
    guard (p.phase == .synced && s.operation == .idle)
    return { s with operation := .reading }
  | .finishRead accepted =>
    guard (s.operation == .reading)
    let output ← if p.phase == .synced then pub (.read { p.good with accepted }) else some p
    return { s with output, operation := .idle }
  | .compete => return { s with output := ← pub .compete }
  | .stop interrupt =>
    guard (s.operation != .installing)
    return { s with output := ← pub (.stop interrupt) }
  | .beginInstall =>
    guard (p.phase == .checked && s.operation == .idle && b.phase == .writing && b.pending == 0)
    return { s with operation := .installing }
  | .finishInstall passed link =>
    guard (s.operation == .installing)
    let installed := passed && p.destination == .vacant
    let output ← pub (.publish 1 passed)
    let budget ← if installed then stage .publish else some b
    return { s with
      output, budget, operation := .idle, alias := if installed && link then .owned else .absent }
  | .settleAlias removed =>
    guard (s.alias == .owned)
    return { s with alias := if removed then .absent else .retained }
  | .stopWaiting interrupt =>
    guard (s.operation == .installing && s.unconfirmed.isNone)
    return { s with unconfirmed := some (if interrupt || p.report.code == 130 then 130 else 2) }
  | .stopDuringCleanup interrupt =>
    guard (s.operation == .idle && s.unconfirmed.isNone && p.command.isNone)
    guard (s.alias == .owned || (p.result == .failed .occupied && p.destination == .existing 42 &&
      p.temporary && b.phase == .failed))
    return { s with unconfirmed := some (if interrupt || p.report.code == 130 then 130 else 2) }
  | .stopDuringRemoval interrupt =>
    guard (s.operation == .idle && s.unconfirmed.isNone && p.command.isNone)
    guard (!p.temporary && s.alias == .absent && b.staged == 0 && b.pending == 0)
    guard (p.result == .saved || (p.result == .failed .occupied && p.destination == .existing 42))
    return { s with unconfirmed := some (if interrupt || p.report.code == 130 then 130 else 2) }
  | .cancel =>
    guard (p.result != .pending && p.result != .saved)
    return { s with budget := ← stage .cancel }
  | .discard =>
    guard (p.temporary && s.operation == .idle && b.phase == .failed && b.pending == 0)
    let budget ← if b.staged == 0 then some b else stage .cleanup
    return { s with budget, output := ← pub .discard }
  | .finishCommand =>
    guard s.unconfirmed.isNone
    return { s with output := ← pub .finishCommand }

def safe (s : State) : Bool :=
  let p := s.output
  let b := s.budget
  let ready := b.staged > 0 && b.pending == 0
  ReportPublication.safe p && ReportStaging.safe ReportStaging.exporting b &&
    ((p.result == .saved) == (b.phase == .published)) &&
    ((b.staged == 0 && b.pending == 0) || p.temporary) &&
    (s.operation == .idle || (p.temporary && ready)) &&
    (s.operation != .installing || (p.phase == .checked && ready)) &&
    (![ReportPublication.Phase.sealed, .synced, .checked].contains p.phase || (s.footer && ready)) &&
    (s.unconfirmed.isNone || p.command.isNone) &&
    (s.alias == .absent || (p.result == .saved && b.staged == 0))

end HoiminOracle.ReportExport
