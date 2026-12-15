import HoiminOracle.CompletionCursor

namespace HoiminOracle.Completion

inductive Work | budget | reset | output | cleanup (reservations : List Nat)
  deriving DecidableEq, Repr

inductive Reply | success (work : Work) | failure
  deriving DecidableEq, Repr

inductive Command | issue (work : Work) | complete (id : Nat) (reply : Reply) | retire
  deriving DecidableEq, Repr

inductive Result
  | issued | overflow | ok | wrong | mismatch | duplicate | retired | unknown | notPending | retiredAll
  deriving DecidableEq, Repr

def limit : Nat := 2^64 - 1

-- The cleanup implementation compares two duplicate-free sets. This
-- characterization uses only membership and uniqueness, without sorting.
def matchesReservations (expected received : List Nat) : Bool :=
  decide expected.Nodup && decide received.Nodup &&
    expected.all (fun x => received.contains x) && received.all (fun x => expected.contains x)

theorem reservations_iff (a b : List Nat) :
    matchesReservations a b = true ↔ a.Nodup ∧ a.Perm b := by
  simp only [matchesReservations, Bool.and_eq_true, decide_eq_true_eq, List.all_eq_true,
    List.contains_iff_mem]
  constructor
  · rintro ⟨⟨⟨ha, hb⟩, ab⟩, ba⟩
    refine ⟨ha, List.perm_iff_count.mpr ?_⟩
    intro n
    have a1 := List.nodup_iff_count.mp ha n
    have b1 := List.nodup_iff_count.mp hb n
    have same : 0 < a.count n ↔ 0 < b.count n := by
      rw [List.count_pos_iff, List.count_pos_iff]
      exact ⟨ab n, ba n⟩
    omega
  · rintro ⟨ha, perm⟩
    exact ⟨⟨⟨ha, perm.nodup_iff.mp ha⟩, fun _ => perm.mem_iff.mp⟩, fun _ => perm.mem_iff.mpr⟩

def validate : Work → Reply → Result
  | _, .failure => .ok
  | .cleanup a, .success (.cleanup b) => if matchesReservations a b then .ok else .mismatch
  | w, .success r => if w = r then .ok else .wrong

inductive Slot | unknown | pending (work : Work) | done | retired
  deriving DecidableEq, Repr

def Slot.retire : Slot → Slot
  | .pending _ => .retired
  | s => s

-- The journal never forgets a slot. ID zero is always a duplicate.
structure Journal where
  next : Nat
  slot : Nat → Slot

def Journal.seed (first : Nat) : Journal := ⟨first, fun n => if n < first then .done else .unknown⟩

def Journal.start : Journal := seed 1

def Journal.issue (j : Journal) (w : Work) : Journal :=
  ⟨j.next + 1, fun n => if n = j.next then .pending w else j.slot n⟩

def Journal.finish (j : Journal) (id : Nat) : Journal :=
  ⟨j.next, fun n => if n = id then .done else j.slot n⟩

def Journal.retire (j : Journal) : Journal := ⟨j.next, fun n => (j.slot n).retire⟩

def Journal.classify (j : Journal) (id : Nat) (reply : Reply) : Result :=
  match j.slot id with
  | .unknown => .unknown
  | .retired => .retired
  | .done => .duplicate
  | .pending w => validate w reply

-- A successful issue combines allocation and registration. The transient
-- state between these calls is not a point where callbacks may be delivered.
structure Ledger where
  next : Nat
  cursor : Cursor
  pending : Nat → Option Work
  retired : Nat → Bool

def Ledger.seed (first : Nat) : Ledger :=
  ⟨first, ⟨first - 1, fun _ => false⟩, fun _ => none, fun _ => false⟩

def Ledger.start : Ledger := seed 1

def Ledger.issue (s : Ledger) (w : Work) : Ledger :=
  { s with next := s.next + 1, pending := fun n => if n = s.next then some w else s.pending n }

def Ledger.finish (s : Ledger) (id : Nat) : Ledger :=
  { s with
    cursor := s.cursor.insert s.next id
    pending := fun n => if n = id then none else s.pending n }

def Ledger.retire (s : Ledger) : Ledger :=
  ⟨s.next, ⟨s.next - 1, fun _ => false⟩, fun _ => none,
    fun n => s.retired n || (s.pending n).isSome⟩

def Ledger.classify (s : Ledger) (id : Nat) (reply : Reply) : Result :=
  if s.retired id then .retired
  else if id ≤ s.cursor.floor || s.cursor.gaps id then .duplicate
  else match s.pending id with
    | some w => validate w reply
    | none => if id ≥ s.next then .unknown else .notPending

def Journal.step (j : Journal) : Command → Journal × Result
  | .issue w => if j.next = limit then (j, .overflow) else (j.issue w, .issued)
  | .complete id r =>
    let result := j.classify id r
    (if result = .ok then j.finish id else j, result)
  | .retire => (j.retire, .retiredAll)

def Ledger.step (s : Ledger) : Command → Ledger × Result
  | .issue w => if s.next < limit then (s.issue w, .issued) else (s, .overflow)
  | .complete id r =>
    let result := s.classify id r
    (if result = .ok then s.finish id else s, result)
  | .retire => (s.retire, .retiredAll)

end HoiminOracle.Completion
