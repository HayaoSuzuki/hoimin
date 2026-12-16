import HoiminOracle.AdmissionReadLocks

namespace HoiminOracle.SharedAdmission

open AdmissionReads (Point)

-- Workers represent distinct queued effects. Only an effect named
-- by a read can advance, so there is no bound on the identifier space.
inductive Cursor where
  | next (point : Point)
  | done (point : Point)
  deriving DecidableEq, BEq, Repr

inductive Owner where
  | free
  | external (id : Nat)
  | both (id : Nat)
  deriving DecidableEq, BEq, Repr

def Owner.inner : Owner → Bool
  | .both _ => true
  | _ => false

inductive Signal where
  | live | waiting | set
  deriving DecidableEq, BEq, Repr

inductive Channel where
  | external | token
  deriving DecidableEq, BEq, Repr

inductive Action where
  | advance (ticks : Nat)
  | request (channel : Channel)
  | publish (channel : Channel)
  | read (id : Nat) (point : Point)
  deriving DecidableEq, BEq, Repr

structure State where
  now : Nat := 0
  external : Signal := .live
  token : Signal := .live
  owner : Owner := .free
  task : Nat → Cursor := fun _ => .next .entryToken

def put (s : State) (id : Nat) (cursor : Cursor) (owner : Owner) : State :=
  { s with owner, task := fun i => if i = id then cursor else s.task i }

def read (d : Nat) (s : State) (i : Nat) (p : Point) : Option State :=
  if s.task i ≠ .next p then none else
  match p with
  | .entryToken =>
    some (put s i (if s.token = .set then .done p else .next .entryClock) s.owner)
  | .entryClock =>
    some (put s i (if d ≤ s.now then .done p else .next .externalLock) s.owner)
  | .externalLock =>
    if s.owner ≠ .free then none
    else if s.external = .set then some (put s i (.done p) .free)
    else some (put s i (.next .tokenLock) (.external i))
  | .tokenLock =>
    if s.owner ≠ .external i then none
    else if s.token = .set then some (put s i (.done p) .free)
    else some (put s i (.next .finalClock) (.both i))
  | .finalClock =>
    if s.owner ≠ .both i then none
    else if d ≤ s.now then some (put s i (.done p) .free)
    else some (put s i (.next .spawn) (.both i))
  | .spawn =>
    if s.owner ≠ .both i then none else some (put s i (.done p) .free)

-- A caller that requested a held mutex may publish only after release.
-- A waiting caller has no priority over another worker taking the lock.
def step (d : Nat) (s : State) : Action → Option State
  | .advance ticks => some { s with now := s.now + ticks }
  | .request .external =>
    if s.external = .live then some { s with external := .waiting } else none
  | .request .token =>
    if s.token = .live then some { s with token := .waiting } else none
  | .publish .external =>
    if s.external = .waiting ∧ s.owner = .free then some { s with external := .set } else none
  | .publish .token =>
    if s.token = .waiting ∧ s.owner.inner = false then some { s with token := .set } else none
  | .read i p => read d s i p

def run (d : Nat) (s : State) : List Action → Option State
  | [] => some s
  | a :: rest => (step d s a).bind fun t => run d t rest

def State.valid (s : State) : Prop :=
  ∀ i, (s.task i = .next .tokenLock ↔ s.owner = .external i) ∧
    (s.task i = .next .finalClock ∨ s.task i = .next .spawn ↔ s.owner = .both i) ∧
    (s.owner = .external i → s.external ≠ .set) ∧
    (s.owner = .both i → s.external ≠ .set ∧ s.token ≠ .set)

def State.closed (s : State) (d : Nat) : Prop :=
  s.now ≥ d ∨ s.external = .set ∨ s.token = .set

end HoiminOracle.SharedAdmission
