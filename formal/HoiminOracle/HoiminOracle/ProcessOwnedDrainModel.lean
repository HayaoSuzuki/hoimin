namespace HoiminOracle.ProcessOwnedDrain

inductive Stage | idle | queued | preparing | running | output | settled
  deriving DecidableEq

def active (stage : Stage) : Bool :=
  match stage with
  | .idle | .settled => false
  | _ => true

structure Request where
  stage : Stage
  waiting : Bool

def detach (request : Request) : Request := { request with waiting := false }

def drainReady (request : Request) (reapProof outputProof : Bool) : Bool :=
  !active request.stage && reapProof && outputProof

theorem detaching_preserves_drain_evidence (request : Request) (reapProof outputProof : Bool) :
    drainReady (detach request) reapProof outputProof = drainReady request reapProof outputProof := rfl

theorem active_request_prevents_drain (request : Request) (reapProof outputProof : Bool)
    (owned : active request.stage = true) : drainReady request reapProof outputProof = false := by
  simp [drainReady, owned]

theorem ready_requires_idle_or_settled (request : Request) (reapProof outputProof : Bool)
    (ready : drainReady request reapProof outputProof = true) :
    request.stage = .idle ∨ request.stage = .settled := by
  rcases request with ⟨stage, waiting⟩
  cases stage <;> simp [active, drainReady] at ready ⊢

example : drainReady (detach ⟨.preparing, true⟩) true true = false := by decide

end HoiminOracle.ProcessOwnedDrain
