namespace HoiminOracle.GitRootReap

inductive State | waiting | lost | reaped
  deriving DecidableEq

inductive Reply | transient | noChild | reaped
  deriving DecidableEq

def step (state : State) (reply : Reply) : State :=
  match state with
  | .lost => .lost
  | .reaped => .reaped
  | .waiting =>
    match reply with
    | .transient => .waiting
    | .noChild => .lost
    | .reaped => .reaped

def observe (state : State) (replies : List Reply) : State :=
  replies.foldl step state

def active (state : State) : Bool := decide (state = .waiting)

def proved (state : State) : Bool := decide (state = .reaped)

theorem ownership_loss_is_terminal (later : List Reply) :
    observe (step .waiting .noChild) later = .lost := by
  change later.foldl step .lost = .lost
  induction later with
  | nil => rfl
  | cons _ _ ih => exact ih

theorem loss_releases_the_task_and_supplies_no_reap_proof (later : List Reply) :
    active (observe (step .waiting .noChild) later) = false ∧
    proved (observe (step .waiting .noChild) later) = false := by
  rw [ownership_loss_is_terminal]
  decide

theorem transient_failure_keeps_the_child_under_wait : active (step .waiting .transient) = true :=
  rfl

end HoiminOracle.GitRootReap
