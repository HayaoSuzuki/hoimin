import HoiminOracle.EnvironmentDisposalDelivery

/-! Resolve the machine's stop and the observations made during shutdown.
Delivery supplies the response. Resolution decides which exit status and
diagnostics survive finalization. -/

namespace HoiminOracle.EnvironmentDisposal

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
