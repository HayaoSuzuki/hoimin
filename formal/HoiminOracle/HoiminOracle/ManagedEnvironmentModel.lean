import Std

namespace HoiminOracle.ManagedEnvironment

inductive Slot where
  | unused | creating | resetting | ready | running | dirty | retired | destroying | done | leaked
  deriving DecidableEq, Repr, Inhabited

inductive Event where
  | create | reset | seeded | failed | launch | pass | kill | timeout | reaped
  | outOfMemory | processLimit | destroy | removed | leak
  deriving DecidableEq, Repr, Inhabited

-- Project the global gate onto one handle. Closed blocks new work. Drained
-- additionally certifies quiescence of ALL peers. A stopped child can no
-- longer use its resource. No recovery after a failed or interrupted hook.
inductive Gate where
  | accepting | closed | drained
  deriving DecidableEq, Repr

def step (g : Gate) (s : Slot) (e : Event) : Option Slot :=
  match g, s, e with
  | .accepting, .unused, .create => some .creating
  | .accepting, .dirty, .reset => some .resetting
  | .accepting, .creating, .seeded | .accepting, .resetting, .seeded => some .ready
  | _, .creating, .failed | _, .resetting, .failed => some .retired
  | .accepting, .ready, .launch => some .running
  | _, .running, .pass | _, .running, .kill | _, .running, .timeout
  | _, .running, .outOfMemory | _, .running, .processLimit => some .dirty
  | .closed, .creating, .reaped | .closed, .resetting, .reaped
  | .closed, .ready, .reaped | .closed, .running, .reaped => some .retired
  | .drained, .dirty, .destroy | .drained, .retired, .destroy => some .destroying
  | .drained, .destroying, .removed => some .done
  | .drained, .destroying, .leak => some .leaked
  | _, _, _ => none

theorem admission (g : Gate) (s : Slot) :
    step g s .launch = some .running ↔ g = .accepting ∧ s = .ready := by
  cases g <;> cases s <;> decide

theorem ready_requires_seed (g : Gate) (s : Slot) (e : Event)
    (h : step g s e = some .ready) :
    e = .seeded ∧ (s = .creating ∨ s = .resetting) := by
  cases e <;> simp [step] at h <;> split at h <;> simp_all

theorem only_test_kills (g : Gate) (s d : Slot) (h : step g s .kill = some d) :
    s = .running ∧ d = .dirty := by
  cases s <;> simp [step] at h <;> exact ⟨rfl, h.symm⟩

def Event.returned : Event → Bool
  | .pass | .kill | .timeout | .outOfMemory | .processLimit => true
  | _ => false

theorem dirty_iff (g : Gate) (s : Slot) (e : Event) :
    step g s e = some .dirty ↔ s = .running ∧ e.returned := by
  cases e <;> simp [step, Event.returned] <;> grind

theorem destroy_after_drain (g : Gate) (s : Slot)
    (h : (step g s .destroy).isSome) : g = .drained ∧ (s = .retired ∨ s = .dirty) := by
  cases g <;> cases s <;> simp_all [step]

def quarantine (s : Slot) : Bool := [.retired, .destroying, .done, .leaked].contains s

theorem closed_under_steps {g : Gate} {s d : Slot} {e : Event}
    (q : quarantine s) (h : step g s e = some d) : quarantine d := by
  cases s <;> simp [quarantine] at q <;> simp [step] at h <;> split at h <;> simp_all [quarantine]

-- Only count accepted events. Allow arbitrary gate observations here to
-- make the local safety claim independent of the order of peer completions.
inductive Trace : Slot → List Event → Slot → Prop where
  | nil (s : Slot) : Trace s [] s
  | cons {s d t : Slot} {g : Gate} {e : Event} {es : List Event} :
      step g s e = some d → Trace d es t → Trace s (e :: es) t

theorem no_readmission {s t : Slot} {es : List Event}
    (h : Trace s es t) (q : quarantine s) : Event.launch ∉ es ∧ quarantine t := by
  induction h with
  | nil => exact ⟨by simp, q⟩
  | @cons s d t g e es head _ ih =>
    obtain ⟨rest, final⟩ := ih (closed_under_steps q head)
    have ne : e ≠ .launch := by
      intro he
      subst e
      cases s <;> simp_all [quarantine, step]
    exact ⟨by simp [Ne.symm ne, rest], final⟩

def allocated (s : Slot) : Nat := if s == .unused then 0 else 1
def destroyed (s : Slot) : Nat := if [.destroying, .done, .leaked].contains s then 1 else 0

theorem accounting {s t : Slot} {es : List Event} (h : Trace s es t) :
    allocated s + es.count .create = allocated t ∧
    destroyed s + es.count .destroy = destroyed t := by
  induction h with
  | nil => simp
  | @cons s d t g e es head _ ih =>
    have balance : allocated s + (if e == .create then 1 else 0) = allocated d ∧
        destroyed s + (if e == .destroy then 1 else 0) = destroyed d := by
      unfold step at head
      split at head <;> simp at head <;> subst d <;> decide
    simp only [List.count_cons]
    omega

theorem bounds {t : Slot} {es : List Event} (h : Trace .unused es t) :
    es.count .destroy ≤ es.count .create ∧ es.count .create ≤ 1 := by
  have a := accounting h
  cases t <;> simp [allocated, destroyed] at a <;> omega

-- Digests represent the canonical sorted, deduplicated manifest. A missing
-- lookup also represents a malformed definition or unreadable input.
structure Binding where
  name : String
  project : String
  inputs : List (String × String)
  deriving DecidableEq, Repr

inductive Selection where
  | plain | managed (binding : Binding)
  deriving DecidableEq, Repr

abbrev ReadProject := String → Option (String × List (String × String))

def selectEnvironment (read : ReadProject) : Option String → Option Selection
  | none => some .plain
  | some name => (read name).map fun (project, inputs) => .managed ⟨name, project, inputs⟩

def verifyEnvironment (read : ReadProject) (plan : Selection) : Bool :=
  let name := match plan with | .plain => none | .managed b => some b.name
  decide (selectEnvironment read name = some plan)

theorem plain_independent (read : ReadProject) :
    selectEnvironment read none = some .plain ∧ verifyEnvironment read .plain := by
  simp [verifyEnvironment, selectEnvironment]

theorem unknown_rejected (read : ReadProject) (name : String) (h : read name = none) :
    selectEnvironment read (some name) = none := by simp [selectEnvironment, h]

theorem verify_iff_bound (read : ReadProject) (b : Binding) :
    verifyEnvironment read (.managed b) ↔ read b.name = some (b.project, b.inputs) := by
  cases h : read b.name with
  | none => simp [verifyEnvironment, selectEnvironment, h]
  | some pair =>
    obtain ⟨project, inputs⟩ := pair
    cases b
    simp [verifyEnvironment, selectEnvironment, h]

theorem reject_changed_input (read : ReadProject) (b : Binding) (project : String)
    (inputs : List (String × String)) (h : read b.name = some (project, inputs))
    (file : String × String) (declared : file ∈ b.inputs) (missing : file ∉ inputs) :
    ¬verifyEnvironment read (.managed b) := by
  rw [verify_iff_bound, h]
  intro eq
  have same : inputs = b.inputs := congrArg Prod.snd (Option.some.inj eq)
  exact missing (same.symm ▸ declared)

-- Sealing precedes evidence collection. A retry can strengthen evidence
-- without reopening admission. Slot accounting above covers repeated drains.
def closeGate (g : Gate) : Gate := if g = .drained then .drained else .closed

def certify (g : Gate) (active : Nat) (reaped output : Bool) : Gate :=
  if g = .closed ∧ active = 0 ∧ reaped ∧ output then .drained else g

theorem certificate (n : Nat) (r o : Bool) :
    certify .closed n r o = .drained ↔ n = 0 ∧ r ∧ o := by
  simp [certify]

theorem no_reopen (g : Gate) (n : Nat) (r o : Bool) (s : Slot) :
    step (certify (closeGate g) n r o) s .launch ≠ some .running := by
  rw [Ne, admission]
  cases g <;> simp [certify, closeGate] <;> split <;> simp

-- A test's cwd and worker root coincide. A hook must keep the worker
-- identity even though its code runs in the original project.
structure CommandView where
  cwd : String
  root : String
  mutant : Option String
  deriving DecidableEq

def commandView (project worker : String) (mutant : Option String) (hook : Bool) : CommandView :=
  if hook then ⟨project, worker, none⟩ else ⟨worker, worker, mutant⟩

theorem same_worker (p w : String) (m : Option String) :
    (commandView p w m true).root = (commandView p w m false).root ∧
    (commandView p w m true).mutant = none ∧
    (commandView p w m false).mutant = m := by
  simp [commandView]

theorem distinct_directories (p w : String) (m : Option String) (h : p ≠ w) :
    (commandView p w m true).cwd ≠ (commandView p w m true).root := h

-- One normalized path, including the parsed project when it is also an input.
-- A digest names the bytes actually read. Unobserved edits are out of scope.
def consistent (first : Nat) (later : List Nat) : Bool :=
  later.all (· == first)

theorem consistent_iff (first : Nat) (later : List Nat) :
    consistent first later = true ↔ ∀ digest ∈ later, digest = first := by
  simp [consistent]

theorem conflict_persists (first other : Nat) (prefixReads suffixReads : List Nat)
    (changed : other ≠ first) :
    consistent first (prefixReads ++ other :: suffixReads) = false := by
  simp [consistent, List.all_append, changed]

end HoiminOracle.ManagedEnvironment
