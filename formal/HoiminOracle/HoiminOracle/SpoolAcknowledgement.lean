import HoiminOracle.SpoolPartialCases

namespace HoiminOracle.SpoolPartialWrite.Ack

-- The flush has made all accepted bytes visible. The waiter still has
-- to submit completion, let the worker release the charge and join it.
inductive Phase
  | flushing | submitted | released | returned
  | abandoned | detached | settled
  deriving DecidableEq

inductive Event
  | submit | finish | join | cancel

def step : Phase → Event → Phase
  | .flushing, .submit => .submitted
  | .submitted, .finish => .released
  | .released, .join => .returned
  | .flushing, .cancel => .abandoned
  | .submitted, .cancel => .detached
  | .released, .cancel => .settled
  | .detached, .finish => .settled
  | state, _ => state

def run (events : List Event) : Phase := events.foldl step .flushing

def observe (i : Input) (p : Phase) : Expected :=
  let r := build i.capacity i.before
  let completed := commit i.capacity r i.data
  let released := match p with
    | .released | .returned | .settled => true
    | _ => false
  let joined := decide (p = .returned)
  ⟨completed.file, if joined then completed.file.length else r.file.length,
    if joined then some completed.position else none, pending i.capacity r i.data released⟩

def detached (i : Input) : Expected :=
  observe i (run [.submit, .cancel, .finish])

theorem before_submission (i : Input) (rest : List Event) :
    observe i (run (.cancel :: rest)) = predict i .flush := by
  induction rest with
  | nil => rfl
  | cons e rest ih => cases e <;> exact ih

theorem submitted_pending (i : Input) :
    observe i (run [.submit]) = predict i .flush ∧
    observe i (run [.submit, .cancel]) = predict i .flush := ⟨rfl, rfl⟩

theorem joined (i : Input) :
    observe i (run [.submit, .finish, .join]) = predict i .success := rfl

theorem cancellation_commutes_with_completion (i : Input) (rest : List Event) :
    observe i (run ([.submit, .finish, .cancel] ++ rest)) = detached i ∧
    observe i (run ([.submit, .cancel, .finish] ++ rest)) = detached i := by
  induction rest with
  | nil => exact ⟨rfl, rfl⟩
  | cons e rest ih => cases e <;> exact ih

theorem detached_accounting (i : Input) :
    let e := detached i
    let f := predict i .flush
    e.file = (predict i .success).file ∧ e.retained = f.retained ∧ e.next = none ∧
    e.pendingBytes = 0 ∧ e.file.length = e.retained + f.pendingBytes := by
  refine ⟨rfl, rfl, rfl, ?_, ?_⟩
  · change pending i.capacity (build i.capacity i.before) i.data true = 0
    simp [pending, SharedSpoolReservations.release]
  · exact successful_extent _ _ _ (build_valid i.capacity i.before)

end HoiminOracle.SpoolPartialWrite.Ack
