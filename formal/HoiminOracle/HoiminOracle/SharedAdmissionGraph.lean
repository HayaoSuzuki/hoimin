import HoiminOracle.SharedAdmissionProjection

namespace HoiminOracle.SharedAdmission.Graph

-- A two-worker view. Time has just two observable classes, since
-- these workers share a single absolute deadline.
structure Frame where
  first : Cursor
  second : Cursor
  owner : Owner
  external : Signal
  token : Signal
  expired : Bool
  deriving Repr, DecidableEq, BEq

def frame (d : Nat) (s : State) : Frame :=
  ⟨s.task 0, s.task 1, s.owner, s.external, s.token, decide (d ≤ s.now)⟩

def Frame.restore (f : Frame) : State :=
  { task := fun i => if i = 0 then f.first else if i = 1 then f.second else .next .entryToken
    owner := f.owner, external := f.external, token := f.token
    now := if f.expired then 1 else 0 }

inductive Op where
  | expire | askExternal | askToken | publishExternal | publishToken | first | second
  deriving Repr, DecidableEq, BEq

def ops : List Op :=
  [.expire, .askExternal, .askToken, .publishExternal, .publishToken, .first, .second]

def active : Cursor → Bool
  | .next _ => true
  | .done _ => false

def poll (i : Nat) : Cursor → Option Action
  | .next p => some (.read i p)
  | .done _ => none

-- New requests and time changes stop after both outcomes. Pending
-- cancellation callers can still return and must do so before a sink.
def event (f : Frame) (op : Op) : Option Action :=
  let busy := active f.first || active f.second
  match op with
  | .expire => if busy && !f.expired then some (.advance 1) else none
  | .askExternal => if busy then some (.request .external) else none
  | .askToken => if busy then some (.request .token) else none
  | .publishExternal => some (.publish .external)
  | .publishToken => some (.publish .token)
  | .first => poll 0 f.first
  | .second => poll 1 f.second

def move (f : Frame) (op : Op) : Option Frame :=
  (event f op).bind fun a => (step 1 f.restore a).map (frame 1)

theorem restored (f : Frame) : frame 1 f.restore = f := by
  cases f with
  | mk a b owner ext tok exp => cases exp <;> rfl

-- For an operation other than clock advance, using any representative
-- with the same frame yields exactly the same result, including refusal.
theorem read_eq (d : Nat) (s : State) (i : Nat) (id : i = 0 ∨ i = 1)
    (p : AdmissionReads.Point) :
    (read 1 (frame d s).restore i p).map (frame 1) =
      (read d s i p).map (frame d) := by
  have cursor : (frame d s).restore.task i = s.task i := by rcases id with rfl | rfl <;> rfl
  unfold read
  rw [cursor]
  by_cases expired : d ≤ s.now <;> rcases id with rfl | rfl <;> cases p <;>
    simp [Frame.restore, frame, put, expired, apply_ite (Option.map _)]

theorem equivalent (d : Nat) (s : State) (op : Op) (clock : op ≠ .expire) :
    move (frame d s) op = (event (frame d s) op).bind fun a =>
      (step d s a).map (frame d) := by
  cases op with
  | expire => contradiction
  | first =>
    cases c : s.task 0 <;> simp [move, event, poll, show (frame d s).first = s.task 0 from rfl,
      c, step, read_eq d s 0 (Or.inl rfl)]
  | second =>
    cases c : s.task 1 <;> simp [move, event, poll, show (frame d s).second = s.task 1 from rfl,
      c, step, read_eq d s 1 (Or.inr rfl)]
  | _ =>
    by_cases expired : d ≤ s.now <;>
      simp [move, event, frame, Frame.restore, step, expired] <;>
        split <;> simp [frame, expired, apply_ite (Option.map _)]

theorem advance (d : Nat) (s : State) (n : Nat)
    (busy : active (s.task 0) || active (s.task 1)) :
    let t := { s with now := s.now + n }
    frame d t = frame d s ∨ move (frame d s) .expire = some (frame d t) := by
  by_cases early : d ≤ s.now
  · left
    simp [frame, early, show d ≤ s.now + n by omega]
  by_cases late : d ≤ s.now + n
  · right
    simp [move, event, frame, Frame.restore, early, late, step, busy]
  · left
    simp [frame, early, late]

end HoiminOracle.SharedAdmission.Graph
