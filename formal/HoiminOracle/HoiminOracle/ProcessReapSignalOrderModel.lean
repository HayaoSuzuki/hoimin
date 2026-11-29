namespace HoiminOracle.ProcessReapSignalOrder

inductive WaitResult where
  | pending | retryable | reaped | unwaitable
  deriving DecidableEq

def endsAuthority : WaitResult → Bool
  | .pending | .retryable => false
  | .reaped | .unwaitable => true

structure Authority where
  verified : Bool
  released : Bool
  deriving DecidableEq

def verify (before : Authority) : Authority :=
  { before with verified := !before.released }

def pollWait (before : Authority) (result : WaitResult) : Option Authority :=
  if before.verified then none
  else some { before with released := before.released || endsAuthority result }

def finishSignal (before : Authority) : Authority :=
  { before with verified := false }

theorem verify_requires_unreleased (before : Authority) :
    (verify before).verified = true → before.released = false := by
  simp [verify]

theorem verified_signal_excludes_wait (before : Authority) (result : WaitResult)
    (verified : before.verified = true) : pollWait before result = none := by
  simp [pollWait, verified]

theorem terminal_wait_revokes_before_next_verification (before : Authority) (result : WaitResult)
    (guardAvailable : before.verified = false) (terminal : endsAuthority result = true) :
    pollWait before result = some ⟨false, true⟩ ∧
    (verify ⟨false, true⟩).verified = false := by
  simp [pollWait, guardAvailable, terminal, verify]

theorem nonterminal_wait_preserves_authority (before : Authority) (result : WaitResult)
    (guardAvailable : before.verified = false) (nonterminal : endsAuthority result = false) :
    pollWait before result = some before := by
  cases before
  simp_all [pollWait]

theorem completed_signal_allows_reap (before : Authority) :
    pollWait (finishSignal before) .reaped = some ⟨false, true⟩ := by
  simp [pollWait, finishSignal, endsAuthority]

end HoiminOracle.ProcessReapSignalOrder
