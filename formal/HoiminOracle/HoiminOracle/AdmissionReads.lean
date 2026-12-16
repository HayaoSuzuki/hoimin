import HoiminOracle.TimedAdmission

namespace HoiminOracle.AdmissionReads

open TimedAdmission (Phase)

-- Checkpoints are immediately before the indicated read, lock or call.
-- Signals arriving before a lock can change its flag. A later caller
-- waits until the process releases that lock.
inductive Point where
  | entryToken | entryClock | externalLock | tokenLock | finalClock | spawn
  deriving DecidableEq, BEq, Repr

def Point.index : Point → Nat
  | .entryToken => 1
  | .entryClock => 2
  | .externalLock => 3
  | .tokenLock => 4
  | .finalClock => 5
  | .spawn => 6

def points : List Point :=
  [.entryToken, .entryClock, .externalLock, .tokenLock, .finalClock, .spawn]

-- Zero means that no request is made. A positive number names the
-- checkpoint at which the corresponding caller first requests the lock.
structure Requests where
  external : Nat
  token : Nat
  deriving DecidableEq, BEq, Repr

def requested (arrival through : Nat) : Bool := decide (0 < arrival ∧ arrival ≤ through)

def published (r : Requests) (p : Point) : Bool :=
  requested r.external (min p.index Point.externalLock.index)

def stopped (r : Requests) (p : Point) : Bool :=
  requested r.token (min p.index Point.tokenLock.index)

abbrev Clock := Point → Nat

def monotone (clock : Clock) : Prop :=
  ∀ p q : Point, p.index ≤ q.index → clock p ≤ clock q

def checkEntry (r : Requests) (clock : Clock) (deadline : Nat) : Phase :=
  if stopped r .entryToken then .entryCancelled
  else if deadline ≤ clock .entryClock then .entryExpired else .setup

def checkSpawn (r : Requests) (clock : Clock) (deadline : Nat) : Point :=
  if published r .externalLock then .externalLock
  else if stopped r .tokenLock then .tokenLock
  else if deadline ≤ clock .finalClock then .finalClock else .spawn

def last (r : Requests) (clock : Clock) (deadline : Nat) : Point :=
  match checkEntry r clock deadline with
  | .entryCancelled => .entryToken
  | .entryExpired => .entryClock
  | _ => checkSpawn r clock deadline

def Point.result : Point → Phase
  | .entryToken => .entryCancelled
  | .entryClock => .entryExpired
  | .externalLock | .tokenLock => .cancelled
  | .finalClock => .expired
  | .spawn => .attempted

-- The old model only consults the presence of publication for admission.
def snapshot (r : Requests) (clock : Clock) (p : Point) : TimedAdmission.State :=
  { now := clock p, stopped := stopped r p,
    published := if published r p then some (clock p) else none,
    task := fun _ => .setup }

variable {r : Requests} {clock : Clock} {deadline : Nat}

theorem entry_exact :
    checkEntry r clock deadline = TimedAdmission.entry (snapshot r clock .entryClock) deadline ↔
      r.token ≠ Point.entryClock.index := by
  simp [checkEntry, TimedAdmission.entry, snapshot, stopped, requested, Point.index]
  grind

-- For a token set at a known time, assume a read at that very time
-- observes the new flag. A signal later than the second sample also
-- covers the case where the token stays live throughout entry.
def timedEntry (first second signal deadline : Nat) : Phase :=
  checkEntry ⟨0, if signal ≤ first then 1 else if signal ≤ second then 2 else 0⟩
    (fun p => if p = .entryToken then first else second) deadline

def atomicEntry (now signal deadline : Nat) : Phase :=
  TimedAdmission.entry
    { now, stopped := decide (signal ≤ now), task := fun _ => .queued } deadline

-- If the token changes within the interval, comparing against the
-- second sample alone is too strong. A candidate point may be earlier.
theorem entry_linearizable (first second signal deadline : Nat) (ordered : first ≤ second) :
    (∃ now, first ≤ now ∧ now ≤ second ∧
      atomicEntry now signal deadline = timedEntry first second signal deadline) ↔
      ¬ (first < signal ∧ signal ≤ deadline ∧ deadline ≤ second) := by
  have observed : timedEntry first second signal deadline =
      if signal ≤ first then .entryCancelled
      else if deadline ≤ second then .entryExpired else .setup := by
    by_cases before : signal ≤ first <;> by_cases later : signal ≤ second <;>
      simp [timedEntry, checkEntry, stopped, requested, Point.index, before, later]
  rw [observed]
  constructor
  · rintro ⟨now, left, right, eq⟩
    simp [atomicEntry, TimedAdmission.entry] at eq
    grind
  · intro possible
    by_cases before : signal ≤ first
    · exact ⟨first, Nat.le_refl first, ordered, by simp [atomicEntry, TimedAdmission.entry, before]⟩
    by_cases expired : deadline ≤ second
    · refine ⟨max first deadline, by omega, by omega, ?_⟩
      have active : ¬signal ≤ max first deadline := by omega
      simp [atomicEntry, TimedAdmission.entry, before, expired, active, Nat.le_max_right]
    · exact ⟨first, Nat.le_refl first, ordered, by
        simp [atomicEntry, TimedAdmission.entry, before, expired, show ¬deadline ≤ first by omega]⟩

-- A token can be set between the two reads. When it precedes expiry
-- yet the clock read is late, no instantaneous entry decision suffices.
theorem no_atomic_entry (first : Nat) (signal : Nat) (second : Nat)
    (early : first < signal) (before : signal < deadline) (late : deadline ≤ second) :
    let actual := checkEntry ⟨0, if signal ≤ first then 1 else 2⟩ (fun p => if p = .entryToken then first else second) deadline
    actual = .entryExpired ∧ ∀ now : Nat, ∀ s : TimedAdmission.State,
      s.now = now → s.stopped = decide (signal ≤ now) → TimedAdmission.entry s deadline ≠ actual := by
  simp [checkEntry, stopped, requested, Point.index, late, Nat.not_le.mpr early, TimedAdmission.entry]
  grind

theorem locked :
    published r .externalLock = published r .finalClock ∧
    stopped r .tokenLock = stopped r .finalClock ∧
    published r .finalClock = published r .spawn ∧
    stopped r .finalClock = stopped r .spawn := by
  exact ⟨rfl, rfl, rfl, rfl⟩

-- Unlike the entry reads, the spawn check agrees with a single
-- observation at the final clock read (or its hypothetical value if
-- a prior flag short-circuits the check).
theorem spawn_exact :
    (checkSpawn r clock deadline).result =
      TimedAdmission.admission (snapshot r clock .finalClock) deadline := by
  obtain ⟨ext, tok, _, _⟩ := locked (r := r)
  unfold checkSpawn
  rw [ext, tok]
  cases g : published r .finalClock <;> cases t : stopped r .finalClock <;>
    simp [snapshot, TimedAdmission.admission, g, t, Point.result]
  by_cases expired : deadline ≤ clock .finalClock <;> simp [expired]

theorem attempt_iff (ordered : monotone clock) :
    last r clock deadline = .spawn ↔
      published r .spawn = false ∧ stopped r .spawn = false ∧ clock .finalClock < deadline := by
  have times := ordered .entryClock .finalClock (by decide)
  have token : stopped r .entryToken = true → stopped r .spawn = true := by
    simp [stopped, requested, Point.index]
    omega
  have ext : published r .externalLock = published r .spawn := rfl
  have tok : stopped r .tokenLock = stopped r .spawn := rfl
  unfold last checkEntry checkSpawn
  rw [ext, tok]
  grind

theorem delayed_call :
    last ⟨0, 0⟩ Point.index 6 = .spawn ∧ Point.spawn.index ≥ 6 := by decide +kernel

end HoiminOracle.AdmissionReads
