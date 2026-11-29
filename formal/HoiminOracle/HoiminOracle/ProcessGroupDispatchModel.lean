namespace HoiminOracle.ProcessGroupDispatch

structure Authority where
  released : Bool
  deriving DecidableEq

structure Dispatch where
  authority : Authority
  sent : Bool
  deriving DecidableEq

def release (_ : Authority) : Authority :=
  ⟨true⟩

def execute (before : Authority) (ownsAtSignal : Bool) : Dispatch :=
  ⟨⟨before.released || !ownsAtSignal⟩, !before.released && ownsAtSignal⟩

theorem sent_requires_current_ownership (before : Authority) (ownsAtSignal : Bool)
    (sent : (execute before ownsAtSignal).sent = true) :
    before.released = false ∧ ownsAtSignal = true := by
  simp [execute, Bool.and_eq_true] at sent
  exact sent

theorem lost_child_observation_revokes_authority (before : Authority) :
    (execute before false).authority = ⟨true⟩ ∧ (execute before false).sent = false := by
  simp [execute]

theorem release_is_sticky (before : Authority) (ownsAtSignal : Bool) :
    (execute (release before) ownsAtSignal).authority = release before ∧
    (execute (release before) ownsAtSignal).sent = false := by
  simp [execute, release]

end HoiminOracle.ProcessGroupDispatch
