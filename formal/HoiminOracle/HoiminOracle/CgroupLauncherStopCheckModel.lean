namespace HoiminOracle.CgroupLauncherStopCheck

inductive Mode | wait | recheck
  deriving DecidableEq, BEq

inductive Observation | stopped | running | interrupted | lost
  deriving DecidableEq, BEq

inductive Outcome | pending | confirmed | running | lost | timedOut
  deriving DecidableEq

def check (mode : Mode) : List Observation → Nat → Outcome
  | [], _ => .pending
  | .stopped :: _, _ => .confirmed
  | .lost :: _, _ => .lost
  | observation :: later, retries =>
    if observation == .running && mode == .recheck then .running
    else match retries with
      | 0 => .timedOut
      | remaining + 1 => check mode later remaining

theorem interrupted_check_restarts_observation (mode : Mode) (later : List Observation) (retries : Nat) :
    check mode (.interrupted :: later) (retries + 1) = check mode later retries := rfl

theorem interruption_does_not_renew_the_budget (mode : Mode) (retries : Nat) :
    check mode (List.replicate (retries + 1) .interrupted) retries = .timedOut := by
  induction retries with
  | zero => rfl
  | succ n ih => exact ih

theorem recheck_rejects_a_running_child (later : List Observation) (retries : Nat) :
    check .recheck (.running :: later) retries = .running := rfl

theorem lost_child_is_terminal (mode : Mode) (later : List Observation) (retries : Nat) :
    check mode (.lost :: later) retries = .lost := rfl

end HoiminOracle.CgroupLauncherStopCheck
