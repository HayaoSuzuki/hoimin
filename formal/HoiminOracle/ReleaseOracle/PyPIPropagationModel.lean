namespace ReleaseOracle.PyPIPropagation

inductive Mode | inspect | verify
  deriving DecidableEq, Repr

inductive Failure | releaseMissing | wheelOrProvenanceMissing | otherHttp | invalidPublication
  deriving DecidableEq, Repr

inductive Reply | verified | failed (failure : Failure)
  deriving DecidableEq, Repr

inductive Result | verified | absent | failed (failure : Failure)
  deriving DecidableEq, Repr

inductive Phase
  | admitted
  | checking
  | waiting (wakeAfter : Nat) (failure : Failure)
  | finished (result : Result)
  deriving DecidableEq, Repr

structure Config where
  maxAttempts : Nat
  deadline : Nat
  interval : Nat
  maxInterval : Nat

structure State where
  mode : Mode
  phase : Phase
  attempts : Nat
  time : Nat
  deriving DecidableEq, Repr

inductive Event
  | start (time : Nat)
  | complete (time : Nat) (reply : Reply)
  | wake (time : Nat)
  deriving DecidableEq, Repr

def production : Config := ⟨61, 600, 10, 60⟩

/-- The first verification is admitted immediately. The model uses time
relative to the initial monotonic clock reading, in whole ticks. An admitted
request can be scheduled after the latest sampled clock. -/
def initial (mode : Mode) : State := ⟨mode, .admitted, 1, 0⟩

def delay (cfg : Config) (attempt time : Nat) : Nat :=
  min (min (cfg.interval * 2 ^ (attempt - 1)) cfg.maxInterval) (cfg.deadline - time)

def complete (cfg : Config) (state : State) (time : Nat) (reply : Reply) : Phase :=
  let missing := fun failure =>
    if state.mode = .verify ∧ state.attempts < cfg.maxAttempts ∧ time < cfg.deadline then
      .waiting (time + delay cfg state.attempts time) failure
    else .finished (.failed failure)
  match reply with
  | .verified => .finished .verified
  | .failed .releaseMissing =>
    if state.mode = .inspect then .finished .absent else missing .releaseMissing
  | .failed .wheelOrProvenanceMissing => missing .wheelOrProvenanceMissing
  | .failed .otherHttp => .finished (.failed .otherHttp)
  | .failed .invalidPublication => .finished (.failed .invalidPublication)

def step (cfg : Config) (state : State) (event : Event) : Option State :=
  match state.phase, event with
  | .admitted, .start time =>
    if state.time ≤ time then some { state with phase := .checking, time := time }
    else none
  | .checking, .complete time reply =>
    if state.time ≤ time then some { state with phase := complete cfg state time reply, time := time }
    else none
  | .waiting wakeAfter failure, .wake time =>
    if max state.time wakeAfter ≤ time then
      if time < cfg.deadline ∧ state.attempts < cfg.maxAttempts then
        some { state with phase := .admitted, attempts := state.attempts + 1, time := time }
      else some { state with phase := .finished (.failed failure), time := time }
    else none
  | _, _ => none

theorem sleep_fits_remaining_time (cfg : Config) (attempt time : Nat)
    (before : time ≤ cfg.deadline) :
    time + delay cfg attempt time ≤ cfg.deadline := by
  have cap := Nat.min_le_right
    (min (cfg.interval * 2 ^ (attempt - 1)) cfg.maxInterval) (cfg.deadline - time)
  unfold delay
  omega

private theorem complete_ne_admitted (cfg : Config) (state : State) (time : Nat) (reply : Reply) :
    complete cfg state time reply ≠ .admitted := by
  cases reply with
  | verified => simp [complete]
  | failed failure =>
    by_cases inspect : state.mode = .inspect <;>
      by_cases retry : state.mode = .verify ∧ state.attempts < cfg.maxAttempts ∧ time < cfg.deadline <;>
      cases failure <;> simp [complete, inspect, retry]

theorem new_attempt_admitted_before_deadline (cfg : Config) (state next : State) (event : Event)
    (stepped : step cfg state event = some next) (admitted : next.phase = .admitted) :
    next.time < cfg.deadline ∧ next.attempts = state.attempts + 1 ∧
      next.attempts ≤ cfg.maxAttempts := by
  cases phase : state.phase <;> cases event <;> simp [step, phase] at stepped
  case admitted.start =>
    obtain ⟨_, rfl⟩ := stepped
    contradiction
  case checking.complete time reply =>
    obtain ⟨_, rfl⟩ := stepped
    exact False.elim (complete_ne_admitted cfg state time reply admitted)
  case waiting.wake wakeAfter failure time =>
    by_cases before : time < cfg.deadline ∧ state.attempts < cfg.maxAttempts
    · simp [before] at stepped
      obtain ⟨_, rfl⟩ := stepped
      exact ⟨before.1, rfl, before.2⟩
    · simp [before] at stepped
      obtain ⟨_, rfl⟩ := stepped
      contradiction

theorem step_preserves_attempt_bound (cfg : Config) (state next : State) (event : Event)
    (bound : state.attempts ≤ cfg.maxAttempts)
    (stepped : step cfg state event = some next) : next.attempts ≤ cfg.maxAttempts := by
  by_cases admitted : next.phase = .admitted
  · exact (new_attempt_admitted_before_deadline cfg state next event stepped admitted).2.2
  cases phase : state.phase <;> cases event <;> simp [step, phase] at stepped
  case admitted.start =>
    obtain ⟨_, rfl⟩ := stepped
    exact bound
  case checking.complete =>
    obtain ⟨_, rfl⟩ := stepped
    exact bound
  case waiting.wake wakeAfter failure time =>
    by_cases before : time < cfg.deadline ∧ state.attempts < cfg.maxAttempts
    · simp [before] at stepped
      obtain ⟨_, rfl⟩ := stepped
      contradiction
    · simp [before] at stepped
      obtain ⟨_, rfl⟩ := stepped
      exact bound

inductive Reachable (cfg : Config) (mode : Mode) : State → Prop where
  | initial : Reachable cfg mode (initial mode)
  | later (event : Event) {state next : State} :
      Reachable cfg mode state → step cfg state event = some next → Reachable cfg mode next

theorem reachable_attempts_are_bounded (cfg : Config) (mode : Mode) (state : State)
    (positive : 0 < cfg.maxAttempts) (reachable : Reachable cfg mode state) :
    state.attempts ≤ cfg.maxAttempts := by
  induction reachable with
  | initial => exact positive
  | later event _ taken ih => exact step_preserves_attempt_bound cfg _ _ event ih taken

theorem only_metadata_absence_allows_inspect_upload (cfg : Config) (state : State)
    (time : Nat) (reply : Reply) (inspect : state.mode = .inspect) :
    complete cfg state time reply = .finished .absent ↔ reply = .failed .releaseMissing := by
  cases reply with
  | verified => simp [complete]
  | failed failure => cases failure <;> simp [complete, inspect]

theorem validation_failure_is_terminal (cfg : Config) (state : State) (time : Nat) :
    complete cfg state time (.failed .invalidPublication) = .finished (.failed .invalidPublication) :=
  rfl

theorem only_verify_retries_a_missing_response (cfg : Config) (state : State) (time wakeAfter : Nat)
    (reply : Reply) (failure : Failure)
    (waiting : complete cfg state time reply = .waiting wakeAfter failure) :
    state.mode = .verify ∧ state.attempts < cfg.maxAttempts ∧ time < cfg.deadline ∧
      reply = .failed failure ∧
      (failure = .releaseMissing ∨ failure = .wheelOrProvenanceMissing) := by
  cases reply with
  | verified => simp [complete] at waiting
  | failed reported =>
    by_cases inspect : state.mode = .inspect <;>
      by_cases retry : state.mode = .verify ∧ state.attempts < cfg.maxAttempts ∧ time < cfg.deadline <;>
      cases reported <;> simp [complete, inspect, retry] at waiting <;> simp_all

theorem success_can_finish_after_deadline (cfg : Config) (state : State) (time : Nat)
    (phase : state.phase = .checking) (clock : state.time ≤ time) :
    step cfg state (.complete time .verified) =
      some { state with phase := .finished .verified, time := time } := by
  simp [step, phase, clock, complete]

/-- The implementation samples after sleep. It makes no further clock read
between that admission and entering the next verification attempt. -/
theorem admitted_request_can_start_after_deadline (cfg : Config) (state : State) (time : Nat)
    (phase : state.phase = .admitted) (clock : state.time ≤ time) :
    step cfg state (.start time) = some { state with phase := .checking, time := time } := by
  simp [step, phase, clock]

theorem same_missing_failure_at_wake_deadline (cfg : Config) (state : State)
    (time wakeAfter : Nat) (failure : Failure) (phase : state.phase = .waiting wakeAfter failure)
    (ready : max state.time wakeAfter ≤ time) (expired : cfg.deadline ≤ time) :
    step cfg state (.wake time) = some { state with phase := .finished (.failed failure), time := time } := by
  simp [step, phase, ready, Nat.not_lt_of_ge expired]

end ReleaseOracle.PyPIPropagation
