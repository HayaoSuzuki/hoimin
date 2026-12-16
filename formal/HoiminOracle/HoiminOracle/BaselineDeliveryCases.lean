import HoiminOracle.BaselineCases
import HoiminOracle.BaselineCancellation
import HoiminOracle.DiskGuardModel

namespace HoiminOracle.BaselineOutput.Delivery

open Loop HoiminOracle.DiskGuard

inductive Gate where
  | read | queued | writing | fragment | flushing | returned
  deriving BEq, DecidableEq

inductive Mode where
  | resume | cancel | expire | abandon
  deriving BEq, DecidableEq

def reach : Gate → List Action
  | .read => [.pending]
  | .queued => [.poll]
  | .writing => [.poll, .start]
  | .fragment => [.poll, .start, .fragment]
  | .flushing => [.poll, .start, .line]
  | .returned => [.poll, .start, .line, .flush]

-- A cancelled wait leaves the driver available for recovery. Abandon
-- also drops the driver. Expiry restricts the deadline before release.
def admitted (mode : Mode) : Bool :=
  let s : ReportAdmissionState := {}
  let state := match mode with
    | .abandon => reportAdmissionStep s .abandon
    | .expire => reportAdmissionStep s (.restrict 0)
    | _ => s
  reportMayStart state

def release (gate : Gate) (mode : Mode) (fail : Bool) : List Action :=
  if fail then [.fail] else
  match gate with
  | .queued => if admitted mode then [.start, .line, .flush] else [.fail]
  | .writing | .fragment => [.line, .flush]
  | .flushing => [.flush]
  | .returned | .read => []

structure Snapshot where
  reads : Nat
  lines : Nat
  fragment : Bool
  deriving DecidableEq, BEq

def snapshot (s : State) : Snapshot :=
  let seen := visible s
  let reads := (seen.filterMap readChunk).length
  ⟨reads, seen.length - reads, s.phase.frame == .fragment⟩

structure Case where
  input : Nat
  gate : Gate
  target : Nat
  mode : Mode
  fail : Bool
  before : Snapshot
  after : Snapshot
  result : String
  recovery : Option Bool

def predict (index : Nat) (before : State) (rest : List Operation)
    (gate : Gate) (mode : Mode) (fail : Bool) : Case :=
  let paused := runActions before (reach gate)
  let settled := runActions paused
    ((if mode == .resume then [] else [.cancel]) ++ release gate mode fail)
  let final := if mode == .resume then runActions settled (.poll :: rest.flatMap finish)
    else settled
  let outcome := if mode != .resume then "cancelled" else
    match final.phase with
    | .stopped _ => if fail then "write" else "read"
    | _ => "ok"
  let recovery := if mode == .abandon then none else
    let emit := if fail || (gate == .queued && !admitted mode) then
        ReportIoResult.ioFailed else .succeeded
    let flush := if mode == .expire then none else some ReportIoResult.succeeded
    some (recoverReport emit flush == .flushed)
  let target := if gate == .read then (snapshot before).reads else (snapshot before).lines
  ⟨index, gate, target, mode, fail, snapshot paused, snapshot final, outcome, recovery⟩

private def sites (index : Nat) (before : State) : List Operation → List Case
  | [] => []
  | op :: rest =>
    let gates : List Gate := match op with
      | .read _ => [.read]
      | .header => [.queued, .writing, .fragment, .flushing, .returned]
      | .body _ => [.writing, .fragment, .flushing, .returned]
    let cases := gates.flatMap fun gate =>
      let failures := match gate with
        | .writing | .fragment | .flushing => [false, true]
        | _ => [false]
      failures.flatMap fun fail =>
        [.resume, .cancel, .expire, .abandon].map fun mode =>
          predict index before rest gate mode fail
    cases ++ sites index (runActions before (finish op)) rest

-- Reuse the byte corpus: empty and short files, split scalars, bad
-- continuations, incomplete suffixes, control characters and mixed reads.
def cases : List Case :=
  [0, 1, 178, 194, 227, 274, 338, 340].flatMap fun index =>
    inputs[index]?.toList.flatMap fun i =>
      let size := i.reads.flatten.length + i.missing
      (run 0 (UInt64.ofNat size) [] i.reads).toList.flatMap fun r =>
        sites index (initial (plan r)) (plan r)

theorem cancelled_line_is_unacknowledged :
    let paused := runActions (initial [.header, .read [65]]) (reach .fragment)
    let last := runActions paused [.cancel, .line, .flush, .poll, .poll]
    snapshot paused = ⟨0, 0, true⟩ ∧ snapshot last = ⟨0, 1, false⟩ ∧ last.done = [] := by
  decide +kernel

theorem revoked_queue_stays_empty :
    let paused := runActions (initial [.header]) (reach .queued)
    let last := runActions paused (.cancel :: release .queued .expire false)
    snapshot last = ⟨0, 0, false⟩ ∧ last.phase = .failed .empty := by
  decide +kernel

end HoiminOracle.BaselineOutput.Delivery
