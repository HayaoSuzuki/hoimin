import HoiminOracle.BaselinePlan

namespace HoiminOracle.BaselineOutput.Delivery

open Loop

-- A line can be visible before its flush or acknowledgement. A fragment
-- is any proper nonempty prefix of the JSONL bytes, including the JSON
-- document without its terminating newline.
inductive Frame where
  | empty | fragment | line
  deriving DecidableEq, BEq

inductive Phase where
  | ready | queued | writing | partialLine | flushing | returned
  | failed (frame : Frame)
  | stopped (frame : Frame)
  deriving DecidableEq, BEq

def Phase.frame : Phase → Frame
  | .flushing | .returned => .line
  | .partialLine => .fragment
  | .failed f | .stopped f => f
  | _ => .empty

inductive Action where
  | pending | poll | start | fragment | line | flush | fail | cancel
  deriving DecidableEq, BEq

-- The blocking worker progresses independently of the stream future.
-- Failure at the queued stage represents a refused start.
def worker : Phase → Action → Phase
  | .queued, .start => .writing
  | .writing, .fragment => .partialLine
  | .writing, .line | .partialLine, .line => .flushing
  | .flushing, .flush => .returned
  | .queued, .fail | .writing, .fail => .failed .empty
  | .partialLine, .fail => .failed .fragment
  | .flushing, .fail => .failed .line
  | p, _ => p

structure State where
  done : List Operation := []
  todo : List Operation
  phase : Phase := .ready
  live : Bool := true

def initial (ops : List Operation) : State := { todo := ops }

def advance (s : State) (op : Operation) (rest : List Operation) : State :=
  { s with done := s.done ++ [op], todo := rest, phase := .ready }

-- Poll means that a read can return or that the join handle is checked.
-- A pending read, a delayed wakeup or a poll of a busy task cannot
-- advance the buffer. A returned write is acknowledged only on poll.
def poll (s : State) : State :=
  match s.todo with
  | [] => s
  | op :: rest =>
    match s.phase with
    | .ready =>
      match op with
      | .read [] => { s with phase := .stopped .empty }
      | .read (_ :: _) => advance s op rest
      | _ => { s with phase := .queued }
    | .returned => advance s op rest
    | .failed f => { s with phase := .stopped f }
    | _ => s

def step (s : State) (a : Action) : State :=
  match a with
  | .cancel => { s with live := false }
  | .poll => if s.live then poll s else s
  | _ => { s with phase := worker s.phase a }

def runActions (s : State) (actions : List Action) := actions.foldl step s

def sequence (s : State) := s.done ++ s.todo

-- This prefix includes accepted reads and fully written lines. It
-- excludes fragments and may lead the driver by one unjoined line.
def visible (s : State) : List Operation :=
  if s.phase.frame = .line then s.done ++ s.todo.take 1 else s.done

theorem pending_identity (s : State) : step s .pending = s := by
  obtain ⟨done, todo, phase, live⟩ := s
  cases phase <;> rfl

private theorem poll_progress (s : State) :
    sequence (poll s) = sequence s ∧ s.done <+: (poll s).done ∧ visible s <+: visible (poll s) := by
  unfold poll
  split
  · exact ⟨rfl, List.prefix_refl _, List.prefix_refl _⟩
  · split
    · split
      all_goals simp [sequence, advance, visible, Phase.frame, *]
    all_goals simp [sequence, advance, visible, Phase.frame, *]

private theorem step_progress (s : State) (a : Action) :
    sequence (step s a) = sequence s ∧ s.done <+: (step s a).done ∧
      visible s <+: visible (step s a) := by
  have h := poll_progress s
  cases a with
  | poll =>
    simp only [step]
    split
    · exact h
    · exact ⟨rfl, List.prefix_refl _, List.prefix_refl _⟩
  | _ =>
    refine ⟨rfl, List.prefix_refl _, ?_⟩
    cases ph : s.phase <;> simp [step, worker, visible, ph, Phase.frame]

theorem progress (s : State) (actions : List Action) :
    let t := runActions s actions
    sequence t = sequence s ∧ s.done <+: t.done ∧ visible s <+: visible t := by
  induction actions generalizing s with
  | nil => exact ⟨rfl, List.prefix_refl _, List.prefix_refl _⟩
  | cons a rest ih =>
    obtain ⟨eq, done, seen⟩ := ih (step s a)
    obtain ⟨first, one, two⟩ := step_progress s a
    exact ⟨eq.trans first, one.trans done, two.trans seen⟩

theorem visible_bounds (s : State) :
    s.done <+: visible s ∧ visible s <+: sequence s ∧
    (visible s).length ≤ s.done.length + 1 := by
  unfold visible sequence
  split
  · exact ⟨List.prefix_append .., by rw [List.prefix_append_right_inj]; exact List.take_prefix ..,
      by simp; omega⟩
  · exact ⟨List.prefix_refl _, List.prefix_append .., by simp⟩

def Coherent (s : State) : Prop :=
  match s.todo with
  | [] | .read _ :: _ => s.phase = .ready ∨ s.phase = .stopped .empty
  | _ => True

private theorem step_coherent (s : State) (a : Action) (ok : Coherent s) :
    Coherent (step s a) := by
  cases a with
  | poll =>
    simp only [step]
    split
    · unfold poll
      split
      · exact ok
      · split
        · split
          all_goals simp [advance, Coherent, *] <;> split <;> simp_all <;> grind [cases List]
        · simp [advance, Coherent]; split <;> simp
        · unfold Coherent at ok ⊢
          simp_all
          split <;> simp_all
        · exact ok
    · exact ok
  | cancel => exact ok
  | _ =>
    unfold Coherent at *
    simp only [step]
    split <;> simp_all [worker] <;> grind [worker]

theorem coherent (ops : List Operation) (actions : List Action) :
    Coherent (runActions (initial ops) actions) := by
  suffices ∀ s, Coherent s → Coherent (runActions s actions) by
    apply this
    simp only [Coherent, initial]
    split <;> simp
  induction actions with
  | nil => exact fun _ h => h
  | cons a rest ih => exact fun s h => ih _ (step_coherent s a h)

end HoiminOracle.BaselineOutput.Delivery
