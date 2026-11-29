namespace HoiminOracle.WindowsJobNotifications

inductive Notice where
  | memory | processes | other
  deriving DecidableEq

inductive Reply where
  | notice (event : Notice) | empty | readError
  deriving DecidableEq

inductive Outcome where
  | pending | original | outOfMemory | processLimit | readFailed
  deriving DecidableEq

structure Evidence where
  memory : Bool := false
  processes : Bool := false

def observe (evidence : Evidence) (event : Notice) : Evidence :=
  match event with
  | .memory => { evidence with memory := true }
  | .processes => { evidence with processes := true }
  | .other => evidence

def classify (evidence : Evidence) : Outcome :=
  if evidence.memory then .outOfMemory else
  if evidence.processes then .processLimit else .original

def read (evidence : Evidence) : List Reply → Outcome
  | [] => .pending
  | .notice event :: rest => read (observe evidence event) rest
  | .empty :: _ => classify evidence
  | .readError :: _ => .readFailed

theorem receive_failure_ends_the_scan (notices : List Notice) (suffix : List Reply)
    (evidence : Evidence) :
    read evidence (notices.map Reply.notice ++ .readError :: suffix) = .readFailed := by
  induction notices generalizing evidence with
  | nil => rfl
  | cons event rest ih =>
      simp [read, ih]

theorem completed_read_classifies_observed_notices (notices : List Notice)
    (suffix : List Reply) (evidence : Evidence) :
    read evidence (notices.map Reply.notice ++ .empty :: suffix) =
      if evidence.memory = true ∨ Notice.memory ∈ notices then .outOfMemory else
      if evidence.processes = true ∨ Notice.processes ∈ notices then .processLimit else
      .original := by
  induction notices generalizing evidence with
  | nil => simp [read, classify]
  | cons event rest ih =>
      cases event <;> simp [read, observe, ih]

example : read {} [.notice .processes, .notice .memory, .empty] = .outOfMemory := by decide
example : read {} [.notice .processes, .readError, .notice .memory] = .readFailed := by decide

end HoiminOracle.WindowsJobNotifications
