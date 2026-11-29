import HoiminOracle.SharedSpoolReservationsModel

namespace HoiminOracle.CandidateSpoolCapacity

open HoiminOracle.SharedSpoolReservations

structure Capacity where
  limit : Nat
  owned : Nat
  pending : Nat
  available : Nat
  floor : Nat
  pendingOnDestination : Nat

structure Spool where
  length : Nat
  count : Nat
  deriving DecidableEq

def lineBytes (payload : Nat) : Nat := payload + 1

def permits (capacity : Capacity) (payload : Nat) : Bool :=
  reserveOwned capacity.limit capacity.owned capacity.pending (lineBytes payload) &&
    reserveFilesystem capacity.available capacity.floor capacity.pendingOnDestination
      (lineBytes payload)

def appendRecord (spool : Spool) (capacity : Capacity) (sequence payload : Nat) : Spool :=
  if sequence == spool.count + 1 && permits capacity payload then
    ⟨spool.length + lineBytes payload, sequence⟩
  else spool

theorem admission_accounts_for_the_record_terminator (capacity : Capacity) (payload : Nat) :
    permits capacity payload = true ↔
      capacity.owned + capacity.pending + payload + 1 < capacity.limit ∧
        capacity.floor + capacity.pendingOnDestination + payload + 1 < capacity.available := by
  simp [permits, reserveOwned, reserveFilesystem, lineBytes, Nat.add_assoc]

theorem denied_append_preserves_extent_and_sequence (spool : Spool) (capacity : Capacity)
    (sequence payload : Nat) (denied : permits capacity payload = false) :
    appendRecord spool capacity sequence payload = spool := by
  simp [appendRecord, denied]

theorem written_append_has_one_contiguous_record (spool : Spool) (capacity : Capacity)
    (payload : Nat) (allowed : permits capacity payload = true) :
    appendRecord spool capacity (spool.count + 1) payload =
      ⟨spool.length + payload + 1, spool.count + 1⟩ := by
  simp [appendRecord, allowed, lineBytes, Nat.add_assoc]

example : permits ⟨1126, 613, 0, 1487, 1, 0⟩ 512 = false := by decide
example : permits ⟨1500, 100, 0, 514, 1, 0⟩ 512 = false := by decide
example : permits ⟨1500, 613, 0, 1487, 1, 0⟩ 512 = true := by decide

end HoiminOracle.CandidateSpoolCapacity
