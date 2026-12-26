import HoiminOracle.DatabaseIsolationModel

namespace HoiminOracle.DatabaseIsolation.Session

-- The preallocated fixture restores worker zero before opening the
-- testing phase. Each worker writes its index plus one (zero is seed).
inductive Stage where
  | preparing | baseline | testing | stopping | cleaned | leaked
  deriving DecidableEq, Repr

inductive Result where
  | pass | detected | expired
  deriving DecidableEq, Repr

inductive Command where
  | provision (ok : Bool)
  | start (worker : Nat)
  | finish (worker : Nat) (result : Result)
  | restore (worker : Nat) (ok : Bool)
  | stop | drain (worker : Nat) | dispose (ok : Bool)
  deriving DecidableEq, Repr

structure State where
  stage : Stage := .preparing
  cells : Pool := fun _ => initial
  expired : Nat → Bool := fun _ => false
  failed : Bool := false
  kills : Nat := 0

def reading (c : Cell) : Bool :=
  match c.phase with
  | .reading _ => true
  | _ => false

def quiet (n : Nat) (p : Pool) : Bool :=
  (List.range n).all fun i => !reading (p i)

def admitted (s : State) (w : Nat) : Bool :=
  s.stage == .testing || (s.stage == .baseline && w == 0)

-- A shutdown receipt can retire a reader, but cannot score a test
-- or erase a write. Failed reset only applies to a dirty cell.
def allowed (n : Nat) (s : State) : Command → Bool
  | .provision _ => s.stage == .preparing
  | .start w | .finish w _ => w < n && admitted s w
  | .restore w _ => w < n && admitted s w && (s.cells w).phase == .dirty
  | .stop => s.stage == .baseline || s.stage == .testing
  | .drain w => w < n && s.stage == .stopping && reading (s.cells w)
  | .dispose _ => s.stage == .stopping && quiet n s.cells

def write (p : Pool) (w : Nat) (e : Event) : Option Pool :=
  (DatabaseIsolation.next (p w) e).map (replace p w)

def applyCells (p : Pool) : Command → Option Pool
  | .start w => write p w (.start (w + 1))
  | .finish w r => write p w (if r == .expired then .timeout else .finish)
  | .restore w ok => write p w (if ok then .restore else .fail)
  | .drain w => write p w .cancel
  | _ => some p

def record (s : State) (c : Command) (p : Pool) : State :=
  let t := { s with cells := p }
  match c with
  | .provision ok => { t with stage := if ok then .baseline else .stopping, failed := !ok }
  | .finish w r =>
    { t with
      stage := if s.stage == .baseline && r != .pass then .stopping else s.stage
      kills := s.kills + if s.stage == .testing && r == .detected then 1 else 0
      expired := fun i => if i == w then r == .expired else s.expired i }
  | .restore w ok =>
    { t with stage := if ok then .testing else .stopping, failed := !ok
             expired := fun i => i != w && s.expired i }
  | .stop => { t with stage := .stopping }
  | .dispose ok => { t with stage := if ok then .cleaned else .leaked }
  | _ => t

def step (n : Nat) (s : State) (c : Command) : Option State :=
  if allowed n s c then (applyCells s.cells c).map (record s c) else none

inductive Reached (n : Nat) : State → Prop where
  | init : Reached n {}
  | advance {s t : State} {c : Command} :
      Reached n s → step n s c = some t → Reached n t

variable {n i w : Nat} {s t : State} {p q : Pool} {c : Command}

theorem transition (h : step n s c = some t) :
    allowed n s c ∧ applyCells s.cells c = some t.cells ∧ t = record s c t.cells := by
  simp [step] at h
  obtain ⟨ok, q, applied, rfl⟩ := h
  cases c <;> exact ⟨ok, applied, rfl⟩

-- The cell model allows arbitrary command labels. The stand-alone
-- fixture uses a fixed label per worker, even after a timeout.
def Private (p : Pool) : Prop :=
  Reachable p ∧ ∀ i k, (p i).phase = .reading k → k = i + 1

private theorem written {e : Event} (valid : Private p) (h : write p w e = some q)
    (owner : ∀ k, e = .start k → k = w + 1) : Private q := by
  obtain ⟨d, move, rfl⟩ := Option.map_eq_some_iff.mp h
  refine ⟨.advance valid.1 move, fun i k read => ?_⟩
  by_cases eq : i = w
  · subst i
    simp [replace] at read
    cases e <;> simp [DatabaseIsolation.next] at move
    all_goals try split at move
    all_goals try simp at move
    all_goals try obtain ⟨_, rfl⟩ := move
    all_goals try subst d
    all_goals simp [initial] at read
    exact read.symm.trans (owner _ rfl)
  · exact valid.2 i k (by simpa [replace, eq] using read)

private theorem preserved (valid : Private p) (h : applyCells p c = some q) : Private q := by
  cases c <;> simp only [applyCells] at h
  all_goals first
    | exact Option.some.inj h ▸ valid
    | apply written valid h
  all_goals
    intro k eq
    first | exact (Event.start.inj eq).symm | contradiction | split at eq <;> contradiction

theorem projection (h : Reached n s) : Private s.cells := by
  induction h with
  | init => exact ⟨.init, by simp [initial]⟩
  | advance _ move ih => exact preserved ih (transition move).2.1

theorem fresh (h : Reached n s) (ready : (s.cells i).phase = .ready) :
    (s.cells i).row = 0 := by
  simpa [Valid, ready] using isolation (projection h).1 i

theorem privateReads (h : Reached n s) (active : reading (s.cells i)) :
    (s.cells i).row = i + 1 := by
  unfold reading at active
  split at active
  · rename_i k eq
    simpa [Valid, eq, (projection h).2 i k eq] using isolation (projection h).1 i
  · contradiction

-- Match the sticky contamination flag. A rejected action has no observation.
def contaminated (s : State) : Command → Bool
  | .start i => (s.cells i).row != 0
  | .finish i _ => (s.cells i).row != i + 1
  | _ => false

theorem clean (h : Reached n s) (move : step n s c = some t) : contaminated s c = false := by
  have applied := (transition move).2.1
  cases c <;> try rfl
  case start w =>
    obtain ⟨d, changed, _⟩ := Option.map_eq_some_iff.mp applied
    simp [DatabaseIsolation.next] at changed
    simp [contaminated, fresh h changed.1]
  case finish w r =>
    have active : reading (s.cells w) := by
      obtain ⟨d, changed, _⟩ := Option.map_eq_some_iff.mp applied
      cases r <;> cases eq : (s.cells w).phase <;>
        simp [DatabaseIsolation.next, eq, reading] at changed ⊢
    simp [contaminated, privateReads h active]

-- A provisioning or reset failure implies admission has closed. Other
-- workers keep their seed throughout the baseline, and release requires
-- every reader in the configured range to have stopped.
def Control (n : Nat) (s : State) : Prop :=
  match s.stage with
  | .preparing | .baseline => s.failed = false ∧ s.kills = 0 ∧ ∀ i, i ≠ 0 → s.cells i = initial
  | .testing => s.failed = false
  | .stopping => True
  | .cleaned | .leaked => quiet n s.cells

private theorem peers {e : Event} (valid : Control n s) (base : s.stage = .baseline)
    (h : write s.cells 0 e = some p) : ∀ i, i ≠ 0 → p i = initial := by
  simp [Control, base] at valid
  obtain ⟨d, _, rfl⟩ := Option.map_eq_some_iff.mp h
  intro i away
  simpa [replace, away] using valid.2.2 i away

private theorem control_step (valid : Control n s) (move : step n s c = some t) :
    Control n t := by
  simp [step] at move
  obtain ⟨ok, p, applied, rfl⟩ := move
  cases c with
  | provision success =>
    simp [allowed] at ok
    simp [applyCells] at applied
    subst p
    cases success <;> simp [Control, record, ok] at valid ⊢
    exact valid.2
  | start w =>
    simp [allowed, admitted] at ok
    rcases ok.2 with testing | ⟨base, rfl⟩
    · simpa [Control, record, testing] using valid
    · have same := peers valid base (e := .start 1) applied
      simp [Control, record, base] at valid ⊢
      exact ⟨valid.1, valid.2.1, same⟩
  | finish w r =>
    simp [allowed, admitted] at ok
    rcases ok.2 with testing | ⟨base, rfl⟩
    · simpa [Control, record, testing] using valid
    · have same := peers valid base (e := if r == .expired then .timeout else .finish) applied
      cases r <;> simp [Control, record, base] at valid ⊢
      exact ⟨valid.1, valid.2.1, same⟩
  | restore w success => cases success <;> simp [Control, record]
  | stop => trivial
  | drain w =>
    simp [allowed] at ok
    simp [Control, record, ok.1.2]
  | dispose success =>
    simp [allowed] at ok
    simp [applyCells] at applied
    subst p
    cases success <;> exact ok.2

theorem control (h : Reached n s) : Control n s := by
  induction h with
  | init => exact ⟨rfl, rfl, fun _ _ => rfl⟩
  | advance _ move ih => exact control_step ih move

end HoiminOracle.DatabaseIsolation.Session
