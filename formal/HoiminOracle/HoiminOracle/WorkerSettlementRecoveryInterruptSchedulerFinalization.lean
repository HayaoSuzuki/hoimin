import HoiminOracle.WorkerSettlementRecoveryInterruptAdmissionBound
import HoiminOracle.DiskGuardModel

namespace HoiminOracle.WorkerSettlement.Recovery.Interrupt.Scheduler.Finalization

open HoiminOracle.DiskGuard (DeliveryEvidence deliveryErrors deliverSession)

-- The execution root and the delivery root are separate. A deferred
-- execution cleanup contributes a terminal error before the final report
-- is attempted. A confirmed failure is reported in the summary instead.
def acknowledge (issue : Option Issue) (delivery : DeliveryEvidence) : Bool :=
  issue != some .deferred && (deliveryErrors delivery).isEmpty

def successful : DeliveryEvidence := ⟨true, true, true, true⟩

theorem prerequisites (issue : Option Issue) (delivery : DeliveryEvidence) :
    acknowledge issue delivery = true ↔
      issue ≠ some .deferred ∧ delivery.capacity ∧ delivery.write ∧
        delivery.flush ∧ delivery.cleanup := by
  rcases delivery with ⟨c, w, f, d⟩
  cases c <;> cases w <;> cases f <;> cases d <;>
    simp [acknowledge, deliveryErrors, HoiminOracle.DiskGuard.deliveryErrorOrder]

-- All events up to the report request. Assume successful diagnostic output.
def prefixReplies : Option Issue → List Input
  | none => [.ack]
  | some .failed => [.fail, .ack]
  | some .deferred => [.defer, .ack]

def remaining (session : Bool) : List Input :=
  if session then [.ack, .ack] else [.ack]

def submitted (session broken : Bool) (issue : Option Issue) (delivery : DeliveryEvidence) :=
  prefixReplies issue ++
    if !broken && acknowledge issue delivery then remaining session else []

def pendingReplies (session broken : Bool) (issue : Option Issue) (delivery : DeliveryEvidence) :=
  if !broken && !acknowledge issue delivery then remaining session else []

theorem projection (session broken : Bool) (issue : Option Issue) (delivery : DeliveryEvidence) :
    let sent := submitted session broken issue delivery
    let missing := pendingReplies session broken issue delivery
    let last := if !broken && !acknowledge issue delivery then Mode.report issue else .done
    Recovery.run session (.cleanup broken) sent = some last ∧
    Recovery.run session (.cleanup broken) (sent ++ missing) = some .done ∧
    missing.length = rank session last := by
  intro pre missing last
  unfold pre missing last submitted pendingReplies
  cases acknowledge issue delivery <;> cases session <;> cases broken <;>
    rcases issue with _ | (_ | _) <;> exact ⟨rfl, rfl, rfl⟩

-- Successful delivery alone is insufficient to close the SQLite session.
theorem deferred :
    (deliverSession successful false true).finishRequested = true ∧
    acknowledge (some .deferred) successful = false ∧
    submitted true false (some .deferred) successful = [.defer, .ack] ∧
    pendingReplies true false (some .deferred) successful = [.ack, .ack] ∧
    submitted true false (some .failed) successful = [.fail, .ack, .ack, .ack] :=
  ⟨rfl, rfl, rfl, rfl, rfl⟩

-- The plan-wide bound is also attainable when the CLI withholds the
-- acknowledgement on deferral. Use a confirmed cleanup failure instead.
theorem peak (session : Bool) (n : Nat) :
    let es := Admission.worst n
    let tail := submitted session false (some .failed) successful
    Admission.dispatch none false (Admission.start n) (Admission.polls n) =
      some ({ stage := .cleanup false, disk := true }, es) ∧
    Recovery.run session (.cleanup false) tail = some .done ∧
    replies es + tail.length = n + (if session then 5 else 4) + 1 := by
  refine ⟨(Admission.witness n).1, by cases session <;> rfl, ?_⟩
  rw [(Admission.witness n).2]
  cases session <;> simp [submitted, prefixReplies, remaining, acknowledge, successful,
    deliveryErrors, HoiminOracle.DiskGuard.deliveryErrorOrder] <;> omega

end HoiminOracle.WorkerSettlement.Recovery.Interrupt.Scheduler.Finalization
