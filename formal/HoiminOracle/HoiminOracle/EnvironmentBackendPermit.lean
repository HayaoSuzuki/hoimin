import HoiminOracle.EnvironmentBackendClose

namespace HoiminOracle.EnvironmentDisposal.Orphan.Backend.Permit

open Batch ProcessCloseCutoff

-- The blocking closure owns the permit from submission to destruction.
-- Cancellation forbids entry. Destruction can happen later, even after
-- another caller has acquired the shutdown owner and timed out.
inductive Phase where
  | free | queued | cancelled | running
  deriving DecidableEq, Repr

structure Ledger where
  phase : Phase := .free
  submissions : Nat := 0
  discards : Nat := 0
  attempts : Nat := 0
  done : Nat := 0
  deriving DecidableEq, Repr

inductive Op where
  | queue | cancel | discard | begin | finish | miss
  deriving DecidableEq, Repr

def step (p : Ledger) (op : Op) : Option Ledger :=
  match p.phase, op with
  | .free, .queue => some { p with phase := .queued, submissions := p.submissions + 1 }
  | .queued, .cancel => some { p with phase := .cancelled }
  | .cancelled, .discard => some { p with phase := .free, discards := p.discards + 1 }
  | .queued, .begin => some { p with phase := .running, attempts := p.attempts + 1 }
  | .running, .finish => some { p with phase := .free, done := p.done + 1 }
  | .running, .miss | .cancelled, .miss => some p
  | _, _ => none

def follow (p : Ledger) (ops : List Op) : Option Ledger := ops.foldlM step p

def Balanced (p : Ledger) : Prop :=
  p.submissions = p.discards + p.attempts +
    (if p.phase = .queued ∨ p.phase = .cancelled then 1 else 0) ∧
  p.attempts = p.done + (if p.phase = .running then 1 else 0)

variable {p q : Ledger} {op : Op} {ops : List Op}

theorem preserves (valid : Balanced p) (move : step p op = some q) : Balanced q := by
  cases phase : p.phase <;> cases op <;> simp [step, phase] at move <;>
    subst q <;> simp [Balanced, phase] at * <;> omega

theorem accounting (valid : Balanced p) (path : follow p ops = some q) : Balanced q := by
  induction ops generalizing p with
  | nil =>
    obtain rfl := Option.some.inj path
    exact valid
  | cons x xs ih =>
    obtain ⟨_, move, tail⟩ := Option.bind_eq_some_iff.mp path
    exact ih (preserves valid move) tail

-- A submitted job consumes exactly one permit until the closure is
-- discarded or a call finishes. An attempt count alone omits the queue.
theorem capacity (path : follow {} ops = some p) :
    p.submissions = p.discards + p.done + (if p.phase = .free then 0 else 1) ∧
    p.done ≤ p.attempts ∧ p.attempts ≤ p.done + 1 := by
  have bounds := accounting ⟨rfl, rfl⟩ path
  cases phase : p.phase <;> simp [Balanced, phase] at * <;> omega

theorem admit_iff (path : follow {} ops = some p) (now cutoff : Nat) :
    (tryClose (p.phase != .free) now cutoff).2 ↔
      p.submissions = p.discards + p.done ∧ now < cutoff := by
  have count := (capacity path).1
  cases phase : p.phase <;> by_cases late : cutoff ≤ now <;>
    simp [tryClose, phase, late] at count ⊢ <;> omega

private theorem idle (free : p.phase = .free) (path : follow p ops = some q)
    (first : .queue ∉ ops) : q = p := by
  cases ops with
  | nil => exact (Option.some.inj path).symm
  | cons x xs =>
    obtain ⟨_, head, _⟩ := Option.bind_eq_some_iff.mp path
    cases x <;> simp [step, free] at head first

-- Stop just before the next submission. No cancellation or timeout of
-- a successor can run the old job or give the permit back a second time.
theorem after_cancel (held : p.phase = .cancelled) (path : follow p ops = some q)
    (first : .queue ∉ ops) :
    q = if .discard ∈ ops then { p with phase := .free, discards := p.discards + 1 }
      else p := by
  induction ops generalizing p with
  | nil => simpa using (Option.some.inj path).symm
  | cons x xs ih =>
    obtain ⟨m, head, tail⟩ := Option.bind_eq_some_iff.mp path
    cases x <;> simp [step, held] at head <;> subst m
    · simpa using idle rfl tail (by simpa using first)
    · simpa using ih held tail (by simpa using first)

theorem retry_iff (held : p.phase = .cancelled) (path : follow p ops = some q)
    (first : .queue ∉ ops) (now cutoff : Nat) :
    (tryClose (q.phase != .free) now cutoff).2 ↔ .discard ∈ ops ∧ now < cutoff := by
  rw [after_cancel held path first]
  split <;> rename_i drop <;> by_cases late : cutoff ≤ now <;>
    simp [tryClose, drop, held, late] <;> omega

theorem missed (k : Nat) (held : p.phase = .cancelled) :
    follow p (List.replicate k .miss) = some p := by
  induction k with
  | zero => rfl
  | succ k ih =>
    rw [List.replicate_succ]
    change (step p .miss).bind (fun m => follow m _) = _
    simpa [step, held] using ih

-- Every missed waiter can leave the permit outstanding with no calls.
-- A later, funded retry becomes possible precisely at disposal.
theorem cancelled_queue (k : Nat) :
    let held : Ledger := { phase := .cancelled, submissions := 1 }
    follow {} (.queue :: .cancel :: List.replicate k .miss) = some held ∧
    step held .begin = none ∧ step held .queue = none ∧
    follow held [.discard, .queue, .begin, .finish] =
      some { submissions := 2, discards := 1, attempts := 1, done := 1 } :=
  ⟨missed k (p := { phase := .cancelled, submissions := 1 }) rfl, rfl, rfl, rfl⟩

-- Combine the two projections at the funded observation, without
-- assuming the worker actually began closing. Missing callbacks and
-- deferred commands can persist throughout the permit wait.
theorem waiting {n : Nat} {s t : Model n} {es : List (Event n)} {a : Attempt}
    (quiet : Batch.busy s.retry.pool = false) (route : Route s a.cutoff a.submit)
    (funded : a.submit < a.cutoff) (later : play s es = some t) (name : Fin n → String)
    (held : p.phase = .cancelled) (path : follow p ops = some q)
    (first : .queue ∉ ops) (now cutoff : Nat) :
    Command.submit true ∉ log es ∧ (∀ i, Command.launch i ∉ log es) ∧
    Report.collect name (raw t) = Report.collect name (raw s) ∧ q.attempts = p.attempts ∧
    ((tryClose (q.phase != .free) now cutoff).2 ↔ .discard ∈ ops ∧ now < cutoff) := by
  obtain ⟨noGrant, noStart, _, same⟩ := frozen (queued quiet route funded) later name
  refine ⟨noGrant, noStart, same, ?_, retry_iff held path first now cutoff⟩
  rw [after_cancel held path first]
  split <;> rfl

end HoiminOracle.EnvironmentDisposal.Orphan.Backend.Permit
