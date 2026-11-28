namespace HoiminOracle.ReduceDiskSampleDeadline

inductive Reply
  | pending | capacityOk | capacityDenied
  deriving DecidableEq

inductive Outcome
  | waiting | admitted | diskStopped | expired | cancelled
  deriving DecidableEq

def waitForSample (now deadline : Nat) (reply : Reply) : Outcome :=
  if deadline ≤ now then .expired else
    match reply with
    | .pending => .waiting
    | .capacityOk => .admitted
    | .capacityDenied => .diskStopped

theorem expires_without_a_response (now deadline : Nat) (reply : Reply) (expired : deadline ≤ now) :
    waitForSample now deadline reply = .expired := by
  simp [waitForSample, expired]

theorem admitted_requires_fresh_capacity_before_cutoff (now deadline : Nat) (reply : Reply) :
    waitForSample now deadline reply = .admitted ↔ now < deadline ∧ reply = .capacityOk := by
  by_cases expired : deadline ≤ now <;> cases reply <;>
    simp [waitForSample, expired] <;> omega

private def waitWithoutDeadline (reply : Reply) : Outcome := waitForSample 0 1 reply

example : waitWithoutDeadline .pending ≠ waitForSample 10 10 .pending := by decide
example : waitWithoutDeadline .capacityOk ≠ waitForSample 10 10 .capacityOk := by decide

def waitWithInterrupt (now deadline : Nat) (reply : Reply) (interrupted : Bool) : Outcome :=
  if deadline ≤ now then .expired
  else if interrupted then .cancelled
  else waitForSample now deadline reply

theorem deadline_precedes_interrupt_and_reply (now deadline : Nat) (reply : Reply)
    (interrupted : Bool) (expired : deadline ≤ now) :
    waitWithInterrupt now deadline reply interrupted = .expired := by
  simp [waitWithInterrupt, expired]

theorem earlier_interrupt_precedes_reply (now deadline : Nat) (reply : Reply)
    (early : now < deadline) : waitWithInterrupt now deadline reply true = .cancelled := by
  simp [waitWithInterrupt, Nat.not_le_of_gt early]

example : waitForSample 9 10 .pending ≠ waitWithInterrupt 9 10 .pending true := by decide

def waitWithPublishedStop (now deadline : Nat) (reply : Reply) (interrupted published : Bool) : Outcome :=
  if deadline ≤ now then .expired
  else if interrupted then .cancelled
  else if published then .diskStopped
  else waitForSample now deadline reply

theorem published_stop_requires_no_sample_reply (now deadline : Nat) (reply : Reply)
    (early : now < deadline) : waitWithPublishedStop now deadline reply false true = .diskStopped := by
  simp [waitWithPublishedStop, Nat.not_le_of_gt early]

theorem deadline_and_interrupt_still_precede_published_stop (now deadline : Nat) (reply : Reply)
    (interrupted : Bool) (prior : deadline ≤ now ∨ interrupted = true) :
    waitWithPublishedStop now deadline reply interrupted true = waitWithInterrupt now deadline reply interrupted := by
  rcases prior with expired | cancelled
  · simp [waitWithPublishedStop, waitWithInterrupt, expired]
  · simp [waitWithPublishedStop, waitWithInterrupt, cancelled]

example : waitWithInterrupt 9 10 .pending false ≠ waitWithPublishedStop 9 10 .pending false true := by
  decide

end HoiminOracle.ReduceDiskSampleDeadline
