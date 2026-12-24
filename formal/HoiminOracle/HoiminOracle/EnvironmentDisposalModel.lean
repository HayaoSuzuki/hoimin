import Std

namespace HoiminOracle.EnvironmentDisposal

-- One already-reserved ID after sealing worker admission. A registration
-- is revocable only on the dedicated pre-spawn deadline result.
inductive Termination where
  | exit (code : Int) | timeout | cancelled | outOfMemory | processLimit
  deriving Repr, DecidableEq

structure Outcome where
  termination : Termination
  complete : Bool
  deriving Repr, DecidableEq

inductive Issue where
  | deferred | awaitingReceipt | preSpawnFailure | missingReceipt
  | failed (code : Int) | unconfirmed (evidence : Outcome)
  deriving Repr, DecidableEq

inductive State where
  | owed | registered | rejected | running | lost | terminal (value : Outcome)
  deriving Repr, DecidableEq

def observe : State → Option Issue
  | .owed => some .deferred
  | .registered | .running => some .awaitingReceipt
  | .rejected => some .preSpawnFailure
  | .lost => some .missingReceipt
  | .terminal ⟨.exit n, true⟩ => if n == 0 then none else some (.failed n)
  | .terminal o => some (.unconfirmed o)

example : observe (.terminal ⟨.timeout, true⟩) =
    some (.unconfirmed ⟨.timeout, true⟩) := by decide

-- The empty issue set certifies a successful exit with complete output.
-- Every other terminal observation retains enough evidence to reconstruct it.
def recover : Option Issue → Option Outcome
  | none => some ⟨.exit 0, true⟩
  | some (.failed n) => some ⟨.exit n, true⟩
  | some (.unconfirmed o) => some o
  | _ => none

theorem lossless (o : Outcome) : recover (observe (.terminal o)) = some o := by
  rcases o with ⟨t, c⟩
  cases c <;> cases t <;> simp [observe, recover]
  split <;> simp_all

theorem distinct_evidence (a b : Outcome)
    (h : observe (.terminal a) = observe (.terminal b)) : a = b := by
  simpa only [lossless, Option.some.injEq] using congrArg recover h

theorem clean_iff (o : Outcome) :
    observe (.terminal o) = none ↔ o = ⟨.exit 0, true⟩ := by
  constructor
  · exact fun h => distinct_evidence o ⟨.exit 0, true⟩ h
  · rintro rfl
    rfl

inductive Input where
  | admit (quiet funded : Bool)
  | expiredBeforeSpawn | rejectBeforeSpawn | spawn
  | finish (value : Outcome) | loseReceipt | dropWaiter | observe
  deriving Repr, DecidableEq

def step : State → Input → State
  | .owed, .admit true true => .registered
  | .registered, .expiredBeforeSpawn => .owed
  | .registered, .rejectBeforeSpawn => .rejected
  | .registered, .spawn => .running
  | .running, .finish result => .terminal result
  | .running, .loseReceipt => .lost
  | s, _ => s

def run (s : State) (es : List Input) := es.foldl step s

def started : State → Nat
  | .running | .lost | .terminal _ => 1
  | _ => 0

def launches : State → List Input → Nat
  | _, [] => 0
  | s, e :: es => (if s = .registered ∧ e = .spawn then 1 else 0) + launches (step s e) es

theorem admission (quiet funded : Bool) :
    step .owed (.admit quiet funded) = .registered ↔ quiet ∧ funded := by
  cases quiet <;> cases funded <;> decide

theorem retry_requires_cutoff (e : Input) :
    step .registered e = .owed ↔ e = .expiredBeforeSpawn := by
  cases e <;> simp [step]

theorem waiter_independent (s : State) (es : List Input) :
    run s (.dropWaiter :: es) = run s es ∧ run s (.observe :: es) = run s es := by
  cases s <;> simp [run, step]

theorem stable (result : Outcome) (es : List Input) :
    run (.terminal result) es = .terminal result := by
  induction es with
  | nil => rfl
  | cons e es ih => exact ih

-- A missing receipt after launch supplies no termination evidence and
-- cannot restore a command. A registered pre-spawn cutoff can.
theorem lost_stable (es : List Input) : run .lost es = .lost := by
  induction es with
  | nil => rfl
  | cons e es ih => exact ih

-- A definitive supervisor rejection (e.g. empty argv) spends the
-- registration even though no child was launched.
theorem rejected_stable (es : List Input) : run .rejected es = .rejected := by
  induction es with
  | nil => rfl
  | cons e es ih => exact ih

theorem accounting (s : State) (es : List Input) :
    started s + launches s es = started (run s es) := by
  induction es generalizing s with
  | nil => simp [run, launches]
  | cons e es ih =>
    have balance : started s + (if s = .registered ∧ e = .spawn then 1 else 0) =
        started (step s e) := by
      cases s <;> cases e <;> simp [step, started]
      rename_i q f
      cases q <;> cases f <;> rfl
    change started s + launches s (e :: es) = started (run (step s e) es)
    rw [launches, ← Nat.add_assoc, balance, ih]

theorem at_most_once (es : List Input) : launches .owed es ≤ 1 := by
  have h := accounting .owed es
  cases h' : run .owed es <;> simp [h', started] at h <;> omega

-- The per-ID observation is preserved when peers publish results.
def publish (pool : Nat → State) (id : Nat) (e : Input) (i : Nat) :=
  if i = id then step (pool i) e else pool i

theorem peer_unchanged (pool : Nat → State) (i j : Nat) (e : Input) (h : i ≠ j) :
    publish pool j e i = pool i := by simp [publish, h]

theorem publications_commute (pool : Nat → State) (i j : Nat) (a b : Input) (h : i ≠ j) :
    publish (publish pool i a) j b = publish (publish pool j b) i a := by
  funext k
  by_cases hi : k = i
  · subst k
    simp [publish, h]
  · simp [publish, hi]

theorem retained_evidence (o : Outcome) (es : List Input) :
    recover (observe (run (.terminal o) es)) = some o := by
  rw [stable, lossless]

inductive Origin where
  | baseline | mutant
  deriving DecidableEq

inductive Hook where
  | create | reset | destroy
  deriving DecidableEq

inductive Purpose where
  | test (origin : Origin) | hook (phase : Hook)
  deriving DecidableEq

inductive Output where
  | complete | closeTimeout | failed
  deriving DecidableEq

-- None means that the caller receives a supervision error, without a
-- process receipt. This models a known termination and a separate pipe join.
def combine (p : Purpose) (t : Termination) : Output → Option Outcome
  | .complete => some ⟨t, true⟩
  | .failed => none
  | .closeTimeout => match p with
    | .test .baseline => none
    | .test .mutant | .hook _ => some ⟨t, false⟩

def purpose (_origin : Origin) (phase : Hook) : Purpose := .hook phase

example : combine (purpose .baseline .destroy) (.exit 75) .closeTimeout =
    some ⟨.exit 75, false⟩ := by decide

theorem origin_independent (a b : Origin) (phase : Hook) (t : Termination) (o : Output) :
    combine (purpose a phase) t o = combine (purpose b phase) t o := by rfl

theorem hook_lossless (a : Origin) (phase : Hook) (t : Termination) (c : Bool) :
    (combine (purpose a phase) t (if c then .complete else .closeTimeout)).bind
      (fun o => recover (observe (.terminal o))) = some ⟨t, c⟩ := by
  cases c <;> simp [combine, purpose, lossless]

theorem definite_error (a : Origin) (phase : Hook) (t : Termination) :
    combine (purpose a phase) t .failed = none := by rfl

-- One immutable batch, from its first dispatch until finalization.
-- The payload stands for the complete rendered list of IDs and outcomes.
inductive Delivery where
  | pending (payload : String)
  | awaiting (id : Nat) (payload : String)
  | acknowledged
  deriving DecidableEq

inductive Notice where
  | send (id : Nat)
  | ack (id : Nat)
  | noReceipt
  deriving DecidableEq

def accept : Delivery → Notice → Delivery
  | .pending p, .send i => .awaiting i p
  | .awaiting i p, .ack j => if i = j then .acknowledged else .awaiting i p
  | s, _ => s

def held : Delivery → Option String
  | .pending p | .awaiting _ p => some p
  | .acknowledged => none

theorem release_iff (s : Delivery) (e : Notice) :
    held (accept s e) ≠ held s ↔
      ∃ i p, s = .awaiting i p ∧ e = .ack i := by
  cases s <;> cases e <;> simp [accept, held]
  rename_i i p j
  by_cases h : i = j <;> simp [h, Ne.symm]

def startsWrite : Delivery → Notice → Nat
  | .pending _, .send _ => 1
  | _, _ => 0

def attempts : Delivery → List Notice → Nat
  | _, [] => 0
  | s, e :: es =>
    startsWrite s e +
      attempts (accept s e) es

def available : Delivery → Nat
  | .pending _ => 1
  | _ => 0

theorem attempt_balance (s : Delivery) (es : List Notice) :
    attempts s es + available (es.foldl accept s) = available s := by
  induction es generalizing s with
  | nil => simp [attempts]
  | cons e es ih =>
    rw [attempts, List.foldl_cons, Nat.add_assoc, ih]
    cases s <;> cases e <;> try rfl
    simp only [accept]
    split <;> rfl

theorem no_retry (p : String) (es : List Notice) :
    attempts (.pending p) es ≤ 1 := by
  have h := attempt_balance (.pending p) es
  simp [available] at h
  omega

theorem retain_until_matching (i : Nat) (p : String) (es : List Notice)
    (h : Notice.ack i ∉ es) : es.foldl accept (.awaiting i p) = .awaiting i p := by
  induction es with
  | nil => rfl
  | cons e es ih =>
    simp only [List.mem_cons, not_or] at h
    have he : accept (.awaiting i p) e = .awaiting i p := by
      cases e <;> simp_all [accept]
    rw [List.foldl_cons, he, ih h.2]

theorem acknowledged_stable (es : List Notice) :
    es.foldl accept .acknowledged = .acknowledged := by
  induction es with
  | nil => rfl
  | cons e es ih => cases e <;> exact ih

inductive Response where
  | success | writeError | flushError | dropped | unrelated
  deriving DecidableEq

def reply (i : Nat) : Response → Notice
  | .success => .ack i
  | .unrelated => .ack (i + 1)
  | _ => .noReceipt

inductive Route where
  | silent | inner | outer | retained
  deriving DecidableEq

-- The workspace receipt selects a path. It cannot settle an output attempt.
def route (pending receipt : Bool) (response : Response) : Route :=
  if !pending then .silent else
  let i := if receipt then 1 else 2
  let s := accept (accept (.pending "batch") (.send i)) (reply i response)
  if (held s).isSome then .retained else if receipt then .inner else .outer

theorem retained_iff (p r : Bool) (d : Response) :
    route p r d = .retained ↔ p ∧ d ≠ .success := by
  cases p <;> cases r <;> cases d <;> decide

theorem acknowledged_iff (r : Bool) (d : Response) :
    route true r d = (if r then .inner else .outer) ↔ d = .success := by
  cases r <;> cases d <;> decide

-- Two observations of one cause. Different failures remain independent.
def deferrals (inner outer : Bool) : Nat :=
  inner.toNat + (outer && !inner).toNat

theorem single_reason (a b : Bool) :
    deferrals a b = (a || b).toNat := by cases a <;> cases b <;> decide

-- Only accepted machine stops are recorded. The shutdown clock alone
-- cannot tell whether a late interruption was accepted.
inductive Cause where
  | success | incomplete | baseline | infrastructure | cancelled
  deriving DecidableEq

inductive Save where
  | unchanged | failure | cutoff | interrupted
  deriving DecidableEq

structure Resolution where
  cause : Cause
  details : List String := []
  deriving DecidableEq

inductive Evidence where
  | archive (save : Save)
  | failure (detail : String)
  | disposal (path : Route) (payload : String)

def record (s : Resolution) : Evidence → Resolution
  | .archive .interrupted => { s with cause := .cancelled }
  | .archive .cutoff => match s.cause with
    | .cancelled | .infrastructure => s
    | _ => { s with cause := .incomplete }
  | .archive .unchanged | .disposal .silent _ => s
  | e =>
    let details := match e with
      | .failure msg | .disposal .retained msg => s.details ++ [msg]
      | _ => s.details
    ⟨if s.cause == .cancelled then .cancelled else .infrastructure, details⟩

def status : Cause → Nat
  | .success => 0
  | .infrastructure => 2
  | .baseline => 3
  | .incomplete => 4
  | .cancelled => 130

def detail : Evidence → List String
  | .failure msg | .disposal .retained msg => [msg]
  | _ => []

theorem preserve_details (s : Resolution) (es : List Evidence) :
    (es.foldl record s).details = s.details ++ es.flatMap detail := by
  induction es generalizing s with
  | nil => simp
  | cons e es ih =>
    have h : (record s e).details = s.details ++ detail e := by
      cases s with
      | mk c ds =>
        cases e with
        | archive a => cases a <;> cases c <;> simp [record, detail]
        | disposal r p => cases r <;> simp [record, detail]
        | failure => rfl
    rw [List.foldl_cons, ih, h, List.flatMap_cons, List.append_assoc]

theorem cancellation_sticky (ds : List String) (es : List Evidence) :
    (es.foldl record ⟨.cancelled, ds⟩).cause = .cancelled := by
  induction es generalizing ds with
  | nil => rfl
  | cons e es ih =>
    rw [List.foldl_cons]
    cases e with
    | archive a => cases a <;> exact ih _
    | disposal r p => cases r <;> exact ih _
    | failure => exact ih _

theorem archive_independent (a b : Save) (ds : List String) (es : List Evidence) :
    ((Evidence.archive a :: es).foldl record ⟨.cancelled, ds⟩).cause =
    ((Evidence.archive b :: es).foldl record ⟨.cancelled, ds⟩).cause := by
  rw [cancellation_sticky, cancellation_sticky]

theorem archive_cancel (s : Resolution) (es : List Evidence) :
    status (es.foldl record (record s (.archive .interrupted))).cause = 130 := by
  change status (es.foldl record ⟨.cancelled, s.details⟩).cause = 130
  rw [cancellation_sticky]
  rfl

theorem failure_sticky (s : Resolution) (es : List Evidence)
    (h : s.cause = .cancelled ∨ s.cause = .infrastructure) :
    (es.foldl record s).cause = .cancelled ∨ (es.foldl record s).cause = .infrastructure := by
  induction es generalizing s with
  | nil => exact h
  | cons e es ih =>
    rw [List.foldl_cons]
    apply ih
    rcases s with ⟨c, ds⟩
    change c = _ ∨ c = _ at h
    rcases h with rfl | rfl <;> cases e with
    | archive a => cases a <;> simp [record]
    | disposal r p => cases r <;> simp [record]
    | failure => simp [record]

-- The shell reaches the normal workspace path here. A failed write or
-- flush loses the live summary, so a requested archive cannot be saved.
def scenario (cancel archive failed : Bool) (reply : Response) : Resolution :=
  let path := route failed true reply
  let save := if !archive then Save.unchanged else if cancel then .interrupted
              else if path == .retained then .failure else .unchanged
  let initial : Resolution := ⟨if cancel then .cancelled else .success, []⟩
  record (record initial (.archive save)) (.disposal path "id")

theorem cancelled_scenario (a f : Bool) (r : Response) :
    status (scenario true a f r).cause = 130 := by
  cases a <;> cases f <;> cases r <;> decide

theorem retains_id (c a f : Bool) (r : Response) :
    (scenario c a f r).details = ["id"] ↔ f ∧ r ≠ .success := by
  cases c <;> cases a <;> cases f <;> cases r <;> decide

-- The process status and the library's error are separate observations.
def library (s : Resolution) : Except (List String) Nat :=
  if s.details.isEmpty then .ok (status s.cause) else .error s.details

theorem independent_projections (msg : String) (ds : List String) :
    let s : Resolution := ⟨.cancelled, msg :: ds⟩
    status s.cause = 130 ∧ library s = .error (msg :: ds) := by
  constructor <;> rfl

-- A completed delivery root can coexist with an unpaid outer close.
-- Only a previous report suppresses the reason.
def observeClose (reported _removed outer : Bool) : Nat :=
  deferrals reported outer

theorem removal_independent (removed outer : Bool) :
    observeClose false removed outer = outer.toNat := by
  cases outer <;> rfl

-- A failure before the inner loop returns used to replace its policy.
inductive Boundary where
  | delivered | body | newline | flush | barrier | cleanup | abandoned
  deriving DecidableEq

def legacyHandoff (s : Resolution) (b : Boundary) : Resolution :=
  if b == .delivered then s else ⟨.infrastructure, ["delivery"]⟩

example : status (legacyHandoff ⟨.cancelled, []⟩ .flush).cause = 2 := by decide

-- The machine supplies the accepted interruption before output dispatch.
-- An ignored request (e.g. after cleanup starts) supplies no such evidence.
def beforeDelivery (accepted destroyFailed : Bool) : Resolution :=
  ⟨if accepted then .cancelled else if destroyFailed then .infrastructure else .success, []⟩

def handoff (s : Resolution) (b : Boundary) : Resolution :=
  if b == .delivered then s else record s (.failure "delivery")

theorem accepted_survives_handoff (f : Bool) (b : Boundary) (es : List Evidence) :
    status (es.foldl record (handoff (beforeDelivery true f) b)).cause = 130 := by
  unfold handoff
  split
  · exact congrArg status (cancellation_sticky [] es)
  · exact congrArg status (cancellation_sticky ["delivery"] es)

theorem handoff_keeps_errors (s : Resolution) (b : Boundary) (es : List Evidence) :
    (es.foldl record (handoff s b)).details =
      s.details ++ (if b == .delivered then [] else ["delivery"]) ++ es.flatMap detail := by
  rw [preserve_details]
  unfold handoff
  split <;> simp_all [record]

theorem no_spurious_cancel (f : Bool) (b : Boundary) :
    (handoff (beforeDelivery false f) b).cause ≠ .cancelled := by
  cases f <;> cases b <;> decide

-- The first visit consumes the request before the asynchronous operation.
-- Later observations can add a reason, but cannot start another removal.
inductive Visit where
  | absent | permitted | unsafeRoot
  deriving DecidableEq

def claims : Bool → List Visit → Nat
  | _, [] => 0
  | taken, .absent :: vs => claims taken vs
  | taken, v :: vs => (if !taken && v == .permitted then 1 else 0) + claims true vs

theorem no_second_removal (vs : List Visit) : claims true vs = 0 := by
  induction vs with
  | nil => rfl
  | cons v vs ih => cases v <;> simp [claims, ih]

theorem first_visit_owns_removal (vs : List Visit) :
    claims false vs = if vs.find? (· != .absent) == some .permitted then 1 else 0 := by
  induction vs with
  | nil => rfl
  | cons v vs ih =>
    cases v
    · exact ih
    · change 1 + claims true vs = 1
      rw [no_second_removal]
    · change 0 + claims true vs = 0
      rw [no_second_removal]

def admitted (receipt : Option Outcome) : Bool :=
  match receipt with
  | some o => (observe (.terminal o)).isNone
  | none => false

-- Negative control for a setup path that accepts incomplete output.
def exitOnly (t : Termination) : Bool := t == .exit 0

example : exitOnly (.exit 0) ≠ admitted (some ⟨.exit 0, false⟩) := by decide

theorem admission_exact (r : Option Outcome) :
    admitted r = true ↔ r = some ⟨.exit 0, true⟩ := by
  cases r with
  | none => simp [admitted]
  | some o => simp [admitted, clean_iff]

theorem hook_acceptance (a : Origin) (h : Hook) (t : Termination) (o : Output) :
    admitted (combine (purpose a h) t o) = true ↔ t = .exit 0 ∧ o = .complete := by
  rw [admission_exact]
  cases o <;> simp [combine, purpose]

def preparation (reused : Bool) : Hook := if reused then .reset else .create

def phaseName : Hook → String
  | .create => "create"
  | .reset => "reset"
  | .destroy => "destroy"

def diagnostic (h : Hook) (r : Option Outcome) : Option String :=
  if admitted r then none else some ("environment." ++ phaseName h)

theorem failed_preparation (reused : Bool) (r : Option Outcome) (h : admitted r = false) :
    diagnostic (preparation reused) r =
      some (if reused then "environment.reset" else "environment.create") := by
  cases reused <;> simp [diagnostic, preparation, phaseName, h]

-- The shell used one writable status for the machine and the observers.
def overwrite (c : Cause) (s : Resolution) : Resolution := { s with cause := c }

example : status (overwrite .success (record ⟨.success, []⟩ (.failure "close"))).cause = 0 := by decide

-- Accumulate observer evidence independently of the machine snapshot.
-- In observer evidence, incomplete denotes an archive cutoff.
def project (machine : Cause) (other : Resolution) : Resolution :=
  let verdict := match machine, other.cause with
    | .cancelled, _ | _, .cancelled => Cause.cancelled
    | .infrastructure, _ | _, .infrastructure => .infrastructure
    | _, .success => machine
    | _, c => c
  {other with cause := verdict}

theorem projection_step (machine : Cause) (s : Resolution) (e : Evidence) :
    project machine (record s e) = record (project machine s) e := by
  rcases s with ⟨c, ds⟩
  cases e with
  | archive a => cases a <;> cases c <;> cases machine <;> rfl
  | failure => cases c <;> cases machine <;> rfl
  | disposal r p => cases r <;> cases c <;> cases machine <;> rfl

theorem projection_history (machine : Cause) (s : Resolution) (es : List Evidence) :
    project machine (es.foldl record s) = es.foldl record (project machine s) := by
  induction es generalizing s with
  | nil => rfl
  | cons e es ih => rw [List.foldl_cons, ih, projection_step, List.foldl_cons]

theorem independent_observation (machine : Cause) (es : List Evidence) :
    project machine (es.foldl record ⟨.success, []⟩) = es.foldl record ⟨machine, []⟩ := by
  rw [projection_history]
  cases machine <;> rfl

end HoiminOracle.EnvironmentDisposal
