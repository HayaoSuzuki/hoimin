namespace HoiminOracle.TopBudgetProjection.Restoration

inductive Stop | cancel | deadline | failReset
  deriving Repr, DecidableEq

inductive Event | reset | output | wrongWorker | wrongKind | stop (reason : Stop) | failOutput
  deriving Repr, DecidableEq

inductive Reply | accepted | duplicate | late | workerMismatch | kindMismatch
  deriving Repr, DecidableEq

-- The bit records a successful baseline output acknowledgement. A failure
-- of the still pending output completes its ID and retires the reset.
inductive State
  | restoring (emitted : Bool)
  | released (emitted : Bool)
  | stopped (reason : Stop) (emitted : Bool)
  | outputFailed
  deriving Repr, DecidableEq

inductive Phase | restoring | analyzing | observing | verifying | reportingFailure
  deriving Repr, DecidableEq

def State.phase (ordered : Bool) : State → Phase
  | .restoring _ => .restoring
  | .released _ => if ordered then .observing else .analyzing
  | .stopped .failReset _ | .outputFailed => .reportingFailure
  | .stopped _ _ => .verifying

def step (s : State) (e : Event) : Option (State × Reply) :=
  match s, e with
  | .restoring b, .reset => some (.released b, .accepted)
  | .restoring _, .wrongWorker => some (s, .workerMismatch)
  | .restoring _, .wrongKind => some (s, .kindMismatch)
  | .restoring b, .stop r => some (.stopped r b, .accepted)
  | .restoring false, .failOutput => some (.outputFailed, .accepted)
  | .restoring false, .output => some (.restoring true, .accepted)
  | .released false, .output => some (.released true, .accepted)
  | .stopped _ false, .output => some (s, .late)
  | _, .output => some (s, .duplicate)
  | .released _, .reset | .released _, .wrongWorker | .released _, .wrongKind
  | .stopped .failReset _, .reset | .stopped .failReset _, .wrongWorker
  | .stopped .failReset _, .wrongKind => some (s, .duplicate)
  | _, .reset | _, .wrongWorker | _, .wrongKind => some (s, .late)
  | _, _ => none

-- Ignore output acknowledgements and rejected inputs when counting the
-- decisions that can release or interrupt work.
def record (events : List Event) (e : Event) (reply : Reply) : List Event :=
  if reply == .accepted && e != .output then events ++ [e] else events

def State.decisions : State → List Event
  | .restoring _ => []
  | .released _ => [.reset]
  | .stopped r _ => [.stop r]
  | .outputFailed => [.failOutput]

inductive Reached : State → List Event → Prop
  | start : Reached (.restoring false) []
  | next {s events e t reply} : Reached s events → step s e = some (t, reply) →
      Reached t (record events e reply)

private theorem record_step {s t : State} {e : Event} {reply : Reply}
    (ran : step s e = some (t, reply)) : record s.decisions e reply = t.decisions := by
  unfold step at ran
  split at ran <;> cases ran <;> rfl

theorem Reached.invariant {s : State} {events : List Event}
    (path : Reached s events) : events = s.decisions := by
  induction path with
  | start => rfl
  | next _ ran ih => rw [ih, record_step ran]

theorem handoff_iff {s : State} {events : List Event}
    (path : Reached s events) (ordered : Bool) :
    (s.phase ordered = (if ordered then .observing else .analyzing)) ↔ events = [.reset] := by
  rw [path.invariant]
  cases s with
  | stopped r _ => cases r <;> cases ordered <;> simp [State.phase, State.decisions]
  | _ => cases ordered <;> simp [State.phase, State.decisions]

theorem output_commutes :
    step (.restoring false) .output = some (.restoring true, .accepted) ∧
    step (.restoring true) .reset = some (.released true, .accepted) ∧
    step (.restoring false) .reset = some (.released false, .accepted) ∧
    step (.released false) .output = some (.released true, .accepted) := by decide

theorem rejected_unchanged {s t : State} {e : Event} {reply : Reply}
    (ran : step s e = some (t, reply)) (refused : reply ≠ .accepted) : t = s := by
  unfold step at ran
  split at ran <;> cases ran <;> first | rfl | contradiction

end HoiminOracle.TopBudgetProjection.Restoration
