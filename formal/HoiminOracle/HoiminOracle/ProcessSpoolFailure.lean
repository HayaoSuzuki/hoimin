import HoiminOracle.ProcessOutputProofs
import HoiminOracle.SharedSpoolReservationsModel

namespace HoiminOracle.ProcessOutput.Spool

-- The first sink error has been published. The pipe tasks can still be
-- running, and the collector cannot return success after this observation.
inductive Published
  | write
  | refused (reason : AdmissionRefusal)
  deriving DecidableEq

def Published.diagnostic : Published → JoinDiagnostic
  | .write => .spool
  | .refused reason => .admission reason

inductive Finish
  | returned | joinFailed | expired
  deriving DecidableEq

structure History where
  published : Published
  stdout : OutputOutcome
  stderr : OutputOutcome
  finish : Finish
  processFailed : Bool
  deriving DecidableEq

def History.drain (h : History) : Drain :=
  ⟨h.stdout, h.stderr, if h.finish = .expired then .closeTimedOut else .failed⟩

def History.selected (h : History) : Option JoinDiagnostic :=
  match h.drain.code with
  | .clean => none
  | .timeout => some .closeTimeout
  | .failed .collector =>
    some (if h.finish = .joinFailed then .join else h.published.diagnostic)
  | .failed _ => some .pipe

def History.merged (h : History) : List JoinDiagnostic :=
  preserveObservedSpool (some h.published.diagnostic) h.selected

-- The process result can suppress ordinary I/O errors. A refusal keeps
-- its diagnostics and appends the process failure, if present.
def History.final (h : History) : List JoinDiagnostic :=
  if h.processFailed then
    match h.merged with
    | .admission _ :: _ => h.merged ++ [.process]
    | _ => [.process]
  else h.merged

def History.pipeFailed (h : History) : Bool := h.stdout == .failed || h.stderr == .failed

theorem selection (h : History) :
    h.selected = some (if h.pipeFailed then .pipe else
      match h.finish with
      | .returned => h.published.diagnostic
      | .joinFailed => .join
      | .expired => .closeTimeout) := by
  rcases h with ⟨p, a, b, f, proc⟩
  cases a <;> cases b <;> cases f <;> rfl

theorem merged_once (h : History) :
    h.merged.count h.published.diagnostic = 1 ∧ h.merged.length ≤ 2 := by
  unfold History.merged
  rw [selection]
  cases h.published with
  | write => cases h.pipeFailed <;> cases h.finish <;> decide +kernel
  | refused reason =>
    cases reason <;> cases h.pipeFailed <;> cases h.finish <;> decide +kernel

theorem refusal_agrees_with_admission (h : History) (reason : AdmissionRefusal)
    (published : h.published = .refused reason) :
    h.final = mutantJoinDiagnostics (some reason) h.selected h.processFailed := by
  unfold History.final History.merged
  rw [published]
  cases h.processFailed <;> simp [Published.diagnostic, preserveObservedSpool,
    mutantJoinDiagnostics, preferRecordedRefusal]

theorem published_survives (h : History) :
    h.final.count h.published.diagnostic =
      if h.published = .write ∧ h.processFailed = true then 0 else 1 := by
  unfold History.final History.merged
  rw [selection]
  cases h.published with
  | write =>
    cases h.processFailed <;> cases h.pipeFailed <;> cases h.finish <;> decide +kernel
  | refused reason =>
    cases reason <;> cases h.processFailed <;> cases h.pipeFailed <;> cases h.finish <;>
      decide +kernel

theorem always_fatal (h : History) :
    h.final ≠ [] ∧ h.final ≠ [.closeTimeout] := by
  unfold History.final History.merged
  rw [selection]
  cases h.published with
  | write =>
    cases h.processFailed <;> cases h.pipeFailed <;> cases h.finish <;> decide +kernel
  | refused reason =>
    cases reason <;> cases h.processFailed <;> cases h.pipeFailed <;> cases h.finish <;>
      decide +kernel

-- A pipe failure can hide any collector result. A simultaneous process
-- failure can also hide all ordinary output diagnostics.
def decode (errors : List JoinDiagnostic) : Option Bool :=
  if .pipe ∈ errors ∨ errors = [.process] then none
  else some (decide (.closeTimeout ∉ errors))

private theorem decode_exact (h : History) :
    decode h.final =
      if h.pipeFailed || (decide (h.published = .write) && h.processFailed) then none
      else some h.drain.joined := by
  unfold History.final History.merged
  rw [selection]
  simp only [History.drain, Drain.joined]
  cases h.published with
  | write =>
    cases h.processFailed <;> cases h.pipeFailed <;> cases h.finish <;> decide +kernel
  | refused reason =>
    cases reason <;> cases h.processFailed <;> cases h.pipeFailed <;> cases h.finish <;>
      decide +kernel

private theorem hidden_finish (h : History) (f : Finish) (hidden : decode h.final = none) :
    { h with finish := f }.final = h.final := by
  rw [decode_exact] at hidden
  unfold History.final History.merged
  rw [selection, selection]
  simp only [show ({ h with finish := f } : History).pipeFailed = h.pipeFailed from rfl]
  cases pipe : h.pipeFailed <;> cases pub : h.published <;>
    cases proc : h.processFailed <;> simp_all
  cases f <;> cases h.finish <;> rfl

theorem join_known_iff (h : History) :
    (∀ e : History, e.final = h.final → e.drain.joined = h.drain.joined) ↔
      .pipe ∉ h.final ∧ h.final ≠ [.process] := by
  constructor
  · intro known
    rw [← not_or]
    intro missing
    have hidden : decode h.final = none := ite_eq_left missing
    have yes := known _ (hidden_finish h .returned hidden)
    have no := known _ (hidden_finish h .expired hidden)
    exact Bool.false_ne_true (no.trans yes.symm)
  · intro visible
    have unique (e : History) (same : e.final = h.final) :
        decode h.final = some e.drain.joined := by
      have present : decode h.final ≠ none := by simp [decode, visible.1, visible.2]
      rw [← same, decode_exact] at present ⊢
      split <;> simp_all
    intro e same
    exact Option.some.inj ((unique e same).symm.trans (unique h rfl))

-- An absent prediction means that both answers have witnesses.
def possible (prediction : Option Bool) (value : Bool) : Prop :=
  prediction = none ∨ prediction = some value

theorem single_witness (h : History) (b : Bool) :
    possible (decode h.final) b ↔ ∃ e : History, e.final = h.final ∧ e.drain.joined = b := by
  constructor
  · rintro (hidden | visible)
    · cases b with
      | false => exact ⟨_, hidden_finish h .expired hidden, rfl⟩
      | true => exact ⟨_, hidden_finish h .returned hidden, rfl⟩
    · rw [decode_exact] at visible
      split at visible
      · contradiction
      exact ⟨h, rfl, Option.some.inj visible⟩
  · rintro ⟨e, same, rfl⟩
    rw [← same, decode_exact]
    split
    · exact Or.inl rfl
    exact Or.inr rfl

def combine : Option Bool → Option Bool → Option Bool
  | some false, _ | _, some false => some false
  | some true, some true => some true
  | _, _ => none

private theorem combine_witness (a b : Option Bool) (v : Bool) :
    possible (combine a b) v ↔
      ∃ x y : Bool, possible a x ∧ possible b y ∧ (x && y) = v := by
  unfold possible
  rcases a with _ | (_ | _) <;> rcases b with _ | (_ | _) <;>
    cases v <;> simp [Bool.exists_bool, combine]

def predict (observations : List (List JoinDiagnostic)) : Option Bool :=
  observations.foldr (fun errors later => combine (decode errors) later) (some true)

def allJoined (hs : List History) := hs.all fun h => h.drain.joined

theorem sequence_witness (hs : List History) (v : Bool) :
    possible (predict (hs.map History.final)) v ↔
      ∃ es : List History, es.map History.final = hs.map History.final ∧ allJoined es = v := by
  induction hs generalizing v with
  | nil => simp [possible, predict, allJoined, eq_comm]
  | cons h hs ih =>
    change possible (combine (decode h.final) (predict (hs.map History.final))) v ↔ _
    rw [combine_witness]
    constructor
    · rintro ⟨x, y, hx, hy, rfl⟩
      obtain ⟨e, same, joined⟩ := (single_witness h x).mp hx
      obtain ⟨es, rest, ready⟩ := (ih y).mp hy
      exact ⟨e :: es, by simp [same, rest], by rw [← joined, ← ready]; rfl⟩
    · rintro ⟨es, same, ready⟩
      cases es with
      | nil => contradiction
      | cons e es =>
        simp only [List.map_cons, List.cons.injEq] at same
        exact ⟨_, _, (single_witness h _).mpr ⟨e, same.1, rfl⟩,
          (ih _).mpr ⟨es, same.2, rfl⟩, ready⟩

open HoiminOracle.SharedSpoolReservations

-- One growing write after a fresh owned-byte sample. Both capacity
-- checks succeed only on the path to an unconfirmed write.
structure Growth where
  limit : Nat
  floor : Nat
  available : Nat
  bytes : Nat

structure Failure where
  published : Published
  cancelled : Bool
  accounting : Accounting

def Growth.fail (g : Growth) (s : Accounting) : Failure :=
  if !reserveOwned g.limit s.upperOwned 0 g.bytes then
    ⟨.refused .ownedLimit, true, s⟩
  else if !reserveFilesystem g.available g.floor s.pendingOnDestination g.bytes then
    ⟨.refused .filesystemReserve, true, s⟩
  else
    let charged : Accounting := ⟨s.upperOwned + g.bytes, s.pendingOwned + g.bytes,
      s.pendingOnDestination + g.bytes⟩
    ⟨.write, false, reconcileAbandonment charged g.bytes g.bytes true .writeMayBeInFlight⟩

theorem charge_and_cancel (g : Growth) (s : Accounting) :
    let result := g.fail s
    let growth := if result.published = .write then g.bytes else 0
    result.cancelled = decide (result.published ≠ .write) ∧
    result.accounting = ⟨s.upperOwned + growth, s.pendingOwned + growth,
      s.pendingOnDestination + growth⟩ := by
  simp only [Growth.fail]
  split
  · simp
  · split <;> simp [reconcileAbandonment]

def afterFailures (s : Accounting) (gs : List Growth) : Accounting :=
  gs.foldl (fun current g => (g.fail current).accounting) s

theorem failed_writes_preserve_prior_charges (gs : List Growth) (s : Accounting) :
    ∃ extra, afterFailures s gs = ⟨s.upperOwned + extra, s.pendingOwned + extra,
      s.pendingOnDestination + extra⟩ := by
  induction gs generalizing s with
  | nil => exact ⟨0, rfl⟩
  | cons g rest ih =>
    obtain ⟨extra, eq⟩ := ih (g.fail s).accounting
    refine ⟨(if (g.fail s).published = .write then g.bytes else 0) + extra, ?_⟩
    change afterFailures (g.fail s).accounting rest = _
    rw [eq, (charge_and_cancel g s).2]
    simp [Nat.add_assoc]

def fixture (p : Published) (available : Nat) : Growth :=
  ⟨if p = .refused .ownedLimit then 2 else 4,
    if p = .refused .filesystemReserve then 2^64 - 1 else 1, available, 2⟩

theorem fixture_outcome (p : Published) (available : Nat) (room : 3 < available)
    (bounded : available < 2^64) :
    ((fixture p available).fail ⟨0, 0, 0⟩).published = p := by
  cases p with
  | write => simp [Growth.fail, fixture, reserveOwned, reserveFilesystem, room]
  | refused reason =>
    cases reason with
    | ownedLimit => rfl
    | filesystemReserve =>
      have full : reserveFilesystem available (2^64 - 1) 0 2 = false := by
        simp [reserveFilesystem]
        omega
      simp [Growth.fail, fixture, full, reserveOwned]

def fixtureFailure (p : Published) : Failure := (fixture p 4).fail ⟨0, 0, 0⟩

-- The probe at the owned limit returns the planned total. A second
-- one-byte request at zero available space reports pending growth on
-- this destination. Neither probe can itself add a charge.
theorem probes (p : Published) :
    let g := fixture p 4
    let s := (fixtureFailure p).accounting
    reserveOwned g.limit 0 s.pendingOwned g.limit = false ∧
    reserveOwned g.limit 0 s.pendingOwned 1 = true ∧
    reserveFilesystem 0 g.floor s.pendingOnDestination 1 = false ∧
    s.pendingOnDestination = s.pendingOwned := by
  cases p with
  | write => decide +kernel
  | refused reason => cases reason <;> decide +kernel

-- In this closed first-write experiment every execution has published
-- a failure. The process can hide the write error but never a refusal.
def chargeFromFinal (errors : List JoinDiagnostic) (bytes : Nat) : Nat :=
  match errors with
  | .admission _ :: _ => 0
  | _ => bytes

theorem charge_from_diagnostics (h : History) (g : Growth) (s : Accounting)
    (same : (g.fail s).published = h.published) :
    (g.fail s).accounting.pendingOwned = s.pendingOwned + chargeFromFinal h.final g.bytes := by
  rw [(charge_and_cancel g s).2, same]
  suffices (if h.published = .write then g.bytes else 0) = chargeFromFinal h.final g.bytes by
    simp only [this]
  unfold History.final History.merged
  rw [selection]
  cases h.published with
  | write => cases h.processFailed <;> cases h.pipeFailed <;> cases h.finish <;> rfl
  | refused reason => cases h.processFailed <;> rfl

-- The admission hook sees the refusal before the outer collector
-- handles the same error. Record the value available at the first wake.
inductive Action
  | record (p : Published)
  | cancel

structure Notice where
  first : Option Published := none
  wake : Option (Option Published) := none
  deriving DecidableEq

def Notice.step (s : Notice) : Action → Notice
  | .record p => { s with first := s.first.or (some p) }
  | .cancel => { s with wake := s.wake.or (some s.first) }

def publication : Published → List Action
  | .write => [.record .write]
  | .refused r => [.record (.refused r), .cancel, .record (.refused r)]

def notice (p : Published) := (publication p).foldl Notice.step {}

theorem at_notification (p : Published) :
    notice p = ⟨some p, if p = .write then none else some (some p)⟩ := by
  cases p <;> rfl

theorem first_record_persists (events : List Action) (p : Published) (s : Notice)
    (first : s.first = some p) :
    (events.foldl Notice.step s).first = some p := by
  induction events generalizing s with
  | nil => exact first
  | cons a rest ih =>
    apply ih
    cases a <;> simp [Notice.step, first]

theorem refusal_notice_persists (r : AdmissionRefusal) (later : List Action) :
    later.foldl Notice.step (notice (.refused r)) = notice (.refused r) := by
  induction later with
  | nil => rfl
  | cons a rest ih => cases a <;> exact ih

-- Both orders leave the same final error. Waking first loses it at
-- the instant the cancellation waiter can observe the failure.
def reversedNotice (r : AdmissionRefusal) :=
  [Action.cancel, .record (.refused r), .record (.refused r)].foldl Notice.step {}

theorem reversal_visible_only_at_wake (r : AdmissionRefusal) :
    (reversedNotice r).first = (notice (.refused r)).first ∧
    (reversedNotice r).wake.isSome = (notice (.refused r)).wake.isSome ∧
    (reversedNotice r).wake ≠ (notice (.refused r)).wake := by
  exact ⟨rfl, rfl, by intro eq; cases eq⟩

theorem wake_after_capacity_refusal (g : Growth) (s : Accounting) :
    let result := g.fail s
    (notice result.published).wake =
      if result.cancelled then some (some result.published) else none := by
  simp only [at_notification, (charge_and_cancel g s).1]
  split <;> simp_all

def histories : List History :=
  [Published.write, .refused .ownedLimit, .refused .filesystemReserve].flatMap fun p =>
    outputOutcomes.flatMap fun a => outputOutcomes.flatMap fun b =>
      [Finish.returned, .joinFailed, .expired].flatMap fun f =>
        [false, true].map fun proc => ⟨p, a, b, f, proc⟩

def sensitivity : Bool :=
  let write : History := ⟨.write, .complete, .complete, .expired, false⟩
  let limit := { write with published := .refused .ownedLimit, stdout := .failed, processFailed := true }
  let duplicate := { write with finish := .returned }
  let masked := { write with processFailed := true }
  let lost := preserveObservedSpool none write.selected
  let reversed := limit.merged.reverse ++ [.process]
  let repeated := duplicate.merged ++ [duplicate.published.diagnostic]
  let leaked := masked.merged ++ [.process]
  let guessed := some (decide (.closeTimeout ∉ limit.final))
  let cleared := release (fixtureFailure .write).accounting.pendingOwned 2 .flushed
  decide (write.merged ≠ lost) && decide (limit.final ≠ reversed) &&
    decide (duplicate.merged ≠ repeated) && decide (masked.final ≠ leaked) &&
    decide (decode limit.final ≠ guessed) &&
    decide (cleared ≠ chargeFromFinal duplicate.final 2) &&
    decide ((reversedNotice .ownedLimit).wake ≠ (notice limit.published).wake)

theorem sensitivity_passes : sensitivity = true := by decide +kernel

end HoiminOracle.ProcessOutput.Spool
