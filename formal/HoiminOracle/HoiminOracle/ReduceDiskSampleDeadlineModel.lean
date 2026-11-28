namespace HoiminOracle.ReduceDiskSampleDeadline

inductive Reply
  | pending | capacityOk | capacityDenied
  deriving DecidableEq

inductive Outcome
  | waiting | admitted | diskStopped | expired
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

end HoiminOracle.ReduceDiskSampleDeadline
