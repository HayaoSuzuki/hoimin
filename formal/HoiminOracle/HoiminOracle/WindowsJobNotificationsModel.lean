namespace HoiminOracle.WindowsJobNotifications

inductive Notice where
  | memory | processes | other
  deriving DecidableEq

inductive Reply where
  | notice (event : Notice) | empty | readError
  deriving DecidableEq

inductive Outcome where
  | pending | original | outOfMemory | processLimit | readFailed
  deriving DecidableEq

structure Evidence where
  memory : Bool := false
  processes : Bool := false

def observe (evidence : Evidence) (event : Notice) : Evidence :=
  match event with
  | .memory => { evidence with memory := true }
  | .processes => { evidence with processes := true }
  | .other => evidence

def classify (evidence : Evidence) : Outcome :=
  if evidence.memory then .outOfMemory else
  if evidence.processes then .processLimit else .original

def read (evidence : Evidence) : List Reply → Outcome
  | [] => .pending
  | .notice event :: rest => read (observe evidence event) rest
  | .empty :: _ => classify evidence
  | .readError :: _ => .readFailed

theorem receive_failure_ends_the_scan (notices : List Notice) (suffix : List Reply)
    (evidence : Evidence) :
    read evidence (notices.map Reply.notice ++ .readError :: suffix) = .readFailed := by
  induction notices generalizing evidence with
  | nil => rfl
  | cons event rest ih =>
      simp [read, ih]

theorem completed_read_classifies_observed_notices (notices : List Notice)
    (suffix : List Reply) (evidence : Evidence) :
    read evidence (notices.map Reply.notice ++ .empty :: suffix) =
      if evidence.memory = true ∨ Notice.memory ∈ notices then .outOfMemory else
      if evidence.processes = true ∨ Notice.processes ∈ notices then .processLimit else
      .original := by
  induction notices generalizing evidence with
  | nil => simp [read, classify]
  | cons event rest ih =>
      cases event <;> simp [read, observe, ih]

example : read {} [.notice .processes, .notice .memory, .empty] = .outOfMemory := by decide
example : read {} [.notice .processes, .readError, .notice .memory] = .readFailed := by decide

inductive DrainScope where
  | registry | admission | root
  deriving DecidableEq

inductive DrainOutcome where
  | pending | complete | deferred | timedOut | readFailed
  deriving DecidableEq

structure Batch (Packet : Type) where
  outcome : DrainOutcome
  reads : Nat
  handled : List Packet

def onLimit : DrainScope → DrainOutcome
  | .registry => .deferred
  | .admission | .root => .timedOut

def drain (scope : DrainScope) : Nat → List (Except Unit (Option Packet)) → Batch Packet
  | 0, _ => ⟨onLimit scope, 0, []⟩
  | _ + 1, [] => ⟨.pending, 0, []⟩
  | _ + 1, .error _ :: _ => ⟨.readFailed, 1, []⟩
  | _ + 1, .ok none :: _ => ⟨.complete, 1, []⟩
  | budget + 1, .ok (some packet) :: rest =>
      let next := drain scope budget rest
      ⟨next.outcome, next.reads + 1, packet :: next.handled⟩

theorem drain_reads_fit_budget (scope : DrainScope) (budget : Nat)
    (packets : List (Except Unit (Option Packet))) : (drain scope budget packets).reads ≤ budget := by
  induction budget generalizing packets with
  | zero => simp [drain]
  | succ budget ih =>
      cases packets with
      | nil => simp [drain]
      | cons head rest =>
          cases head with
          | error error => simp [drain]
          | ok packet => cases packet <;> simp [drain, ih]

theorem occupied_queue_only_processes_budgeted_prefix (scope : DrainScope) (admitted : List Packet)
    (remaining : List (Except Unit (Option Packet))) :
    drain scope admitted.length (admitted.map (fun packet => .ok (some packet)) ++ remaining) =
      ⟨onLimit scope, admitted.length, admitted⟩ := by
  induction admitted with
  | nil => rfl
  | cons packet rest ih => simp [drain, ih]

theorem empty_queue_at_last_poll_completes (scope : DrainScope) (admitted : List Packet)
    (remaining : List (Except Unit (Option Packet))) :
    drain scope (admitted.length + 1)
        (admitted.map (fun packet => .ok (some packet)) ++ .ok none :: remaining) =
      ⟨.complete, admitted.length + 1, admitted⟩ := by
  induction admitted with
  | nil => rfl
  | cons packet rest ih => simp [drain, ih]

theorem read_error_at_last_poll_is_preserved (scope : DrainScope) (admitted : List Packet)
    (remaining : List (Except Unit (Option Packet))) :
    drain scope (admitted.length + 1)
        (admitted.map (fun packet => .ok (some packet)) ++ .error () :: remaining) =
      ⟨.readFailed, admitted.length + 1, admitted⟩ := by
  induction admitted with
  | nil => rfl
  | cons packet rest ih => simp [drain, ih]

inductive RegistryExit where
  | registered | recorded | drainFailed | recordedThenFailed
  deriving DecidableEq

def RegistryExit.hasEvidence : RegistryExit → Bool
  | .recorded | .recordedThenFailed => true
  | .registered | .drainFailed => false

def RegistryExit.failed : RegistryExit → Bool
  | .drainFailed | .recordedThenFailed => true
  | .registered | .recorded => false

inductive RootWait where
  | unsignaled | signaled | failed
  deriving DecidableEq

inductive BarrierOutcome where
  | probe | wait | confirmed | beforeDrainError | missingHandle | waitError | afterDrainError
  | timedOut
  deriving DecidableEq

def beginRootWait (before : RegistryExit) (haveHandle : Bool) : BarrierOutcome :=
  if before.hasEvidence then .confirmed
  else if before.failed then if haveHandle then .probe else .beforeDrainError
  else if haveHandle then .wait else .missingHandle

structure BarrierResult where
  outcome : BarrierOutcome
  retained : Bool
  deriving DecidableEq

def finishInitialProbe (probe : RootWait) : BarrierResult :=
  ⟨if probe = .signaled then .confirmed else .beforeDrainError, true⟩

def finishRootWait (wait : RootWait) (after : RegistryExit) : BarrierResult :=
  let outcome := if after.hasEvidence || decide (wait = .signaled) then .confirmed
    else if wait = .failed then .waitError
    else if after.failed then .afterDrainError else .timedOut
  ⟨outcome, !after.hasEvidence⟩

theorem recorded_exit_needs_no_handle_wait (before : RegistryExit) (haveHandle : Bool) :
    beginRootWait before haveHandle = .confirmed ↔ before.hasEvidence = true := by
  cases before <;> cases haveHandle <;> decide

theorem a_wait_starts_only_with_a_registered_handle (before : RegistryExit) (haveHandle : Bool) :
    beginRootWait before haveHandle = .wait ↔ before = .registered ∧ haveHandle = true := by
  cases before <;> cases haveHandle <;> decide

theorem an_initial_drain_failure_probes_only_an_owned_handle (before : RegistryExit)
    (haveHandle : Bool) :
    beginRootWait before haveHandle = .probe ↔ before = .drainFailed ∧ haveHandle = true := by
  cases before <;> cases haveHandle <;> decide

theorem an_initial_failure_with_no_handle_keeps_the_drain_error :
    beginRootWait .drainFailed false = .beforeDrainError := rfl

theorem an_initial_probe_recovers_only_on_a_signal (probe : RootWait) :
    (finishInitialProbe probe).outcome = .confirmed ↔ probe = .signaled := by
  cases probe <;> decide

theorem an_unsuccessful_initial_probe_keeps_the_drain_error (probe : RootWait)
    (unconfirmed : probe ≠ .signaled) :
    finishInitialProbe probe = ⟨.beforeDrainError, true⟩ := by
  simp [finishInitialProbe, unconfirmed]

theorem an_initial_probe_keeps_the_registration (probe : RootWait) :
    (finishInitialProbe probe).retained = true := rfl

theorem either_exit_observation_satisfies_the_barrier (wait : RootWait) (after : RegistryExit) :
    (finishRootWait wait after).outcome = .confirmed ↔
      after.hasEvidence = true ∨ wait = .signaled := by
  cases wait <;> cases after <;> decide

theorem only_recorded_exit_releases_the_registration (wait : RootWait) (after : RegistryExit) :
    (finishRootWait wait after).retained = false ↔ after.hasEvidence = true := by
  cases wait <;> cases after <;> decide

theorem an_unresolved_wait_error_keeps_its_diagnostic (after : RegistryExit)
    (unrecorded : after.hasEvidence = false) :
    (finishRootWait .failed after).outcome = .waitError := by
  simp [finishRootWait, unrecorded]

example : finishRootWait .failed .recorded = ⟨.confirmed, false⟩ := rfl
example : finishRootWait .signaled .drainFailed = ⟨.confirmed, true⟩ := rfl

inductive AccountingReply where
  | failed | written (bytes active : Nat)
  deriving DecidableEq

inductive AccountingResult where
  | queryFailed | invalidLength | observed (active : Nat)
  deriving DecidableEq

def decodeAccounting (fieldEnd capacity : Nat) : AccountingReply → AccountingResult
  | .failed => .queryFailed
  | .written bytes active =>
      if fieldEnd ≤ bytes ∧ bytes ≤ capacity then .observed active else .invalidLength

theorem accounting_count_requires_complete_reply (fieldEnd capacity active : Nat)
    (reply : AccountingReply) :
    decodeAccounting fieldEnd capacity reply = .observed active ↔
      ∃ bytes, reply = .written bytes active ∧ fieldEnd ≤ bytes ∧ bytes ≤ capacity := by
  cases reply with
  | failed => simp [decodeAccounting]
  | written bytes count =>
      by_cases covers : fieldEnd ≤ bytes ∧ bytes ≤ capacity
      · constructor
        · intro observed
          have same : count = active := by simpa [decodeAccounting, covers] using observed
          subst count
          exact ⟨bytes, rfl, covers⟩
        · rintro ⟨returned, same, _⟩
          cases same
          simp [decodeAccounting, covers]
      · constructor
        · simp [decodeAccounting, covers]
        · rintro ⟨returned, same, fits⟩
          cases same
          exact (covers fits).elim

inductive AccountingConsumer where
  | registry | cleanup
  deriving DecidableEq

def releaseRoots (consumer : AccountingConsumer) (result : AccountingResult) : Prop :=
  consumer = .registry ∧ result = .observed 0

def quiescent (consumer : AccountingConsumer) (result : AccountingResult) : Prop :=
  consumer = .cleanup ∧ result = .observed 0

theorem empty_effects_require_valid_zero (fieldEnd capacity : Nat) (consumer : AccountingConsumer)
    (reply : AccountingReply) :
    releaseRoots consumer (decodeAccounting fieldEnd capacity reply) ∨
      quiescent consumer (decodeAccounting fieldEnd capacity reply) ↔
      ∃ bytes, reply = .written bytes 0 ∧ fieldEnd ≤ bytes ∧ bytes ≤ capacity := by
  cases consumer <;>
    simp [releaseRoots, quiescent, accounting_count_requires_complete_reply]

theorem failed_query_preserves_failure (fieldEnd capacity : Nat) :
    decodeAccounting fieldEnd capacity .failed = .queryFailed := rfl

inductive RunClosePhase where
  | open | pendingTermination | terminationRequested
  deriving DecidableEq

def admitsProcesses (phase : RunClosePhase) : Prop :=
  phase = .open

def beginRunClose : RunClosePhase → Option RunClosePhase
  | .terminationRequested => none
  | .open | .pendingTermination => some .pendingTermination

def finishRunClose (succeeded : Bool) : RunClosePhase :=
  if succeeded then .terminationRequested else .pendingTermination

def closeRun (phase : RunClosePhase) (succeeded : Bool) : RunClosePhase × Bool :=
  match beginRunClose phase with
  | none => (phase, false)
  | some _ => (finishRunClose succeeded, true)

theorem termination_request_starts_with_admission_sealed (phase intermediate : RunClosePhase)
    (request : beginRunClose phase = some intermediate) :
    intermediate = .pendingTermination ∧ ¬ admitsProcesses intermediate := by
  cases phase <;> simp [beginRunClose] at request <;>
    subst intermediate <;> simp [admitsProcesses]

theorem no_close_result_reopens_admission (phase : RunClosePhase) (succeeded : Bool) :
    ¬ admitsProcesses (closeRun phase succeeded).1 := by
  cases phase <;> cases succeeded <;>
    simp [admitsProcesses, closeRun, beginRunClose, finishRunClose]

theorem a_failed_close_can_retry_without_reopening (phase : RunClosePhase)
    (pending : phase ≠ .terminationRequested) (retrySucceeded : Bool) :
    closeRun phase false = (.pendingTermination, true) ∧
      closeRun (closeRun phase false).1 retrySucceeded = (finishRunClose retrySucceeded, true) := by
  cases phase <;> simp_all [closeRun, beginRunClose, finishRunClose]

theorem an_acknowledged_close_never_sends_another_request (succeeded : Bool) :
    closeRun .terminationRequested succeeded = (.terminationRequested, false) := rfl

inductive RootJobError where
  | requestFailed | accountingFailed
  deriving DecidableEq

structure RootJobResult where
  requested : Bool
  sentRequest : Bool
  queried : Bool
  quiescence : Except RootJobError Bool

def rootJobQuiescence : Except Unit Nat → Except RootJobError Bool
  | .error _ => .error .accountingFailed
  | .ok active => .ok (active == 0)

def refreshRootJob (requested : Bool) (accounting : Except Unit Nat) : RootJobResult :=
  ⟨requested, false, true, rootJobQuiescence accounting⟩

def terminateRootJob (requested accepted : Bool) (accounting : Except Unit Nat) : RootJobResult :=
  if requested then refreshRootJob true accounting
  else if accepted then { refreshRootJob true accounting with sentRequest := true }
  else ⟨false, true, false, .error .requestFailed⟩

theorem root_job_request_failure_skips_accounting (accounting : Except Unit Nat) :
    terminateRootJob false false accounting = ⟨false, true, false, .error .requestFailed⟩ := rfl

theorem root_job_acknowledgement_survives_accounting (requested accepted : Bool)
    (accounting : Except Unit Nat) :
    (terminateRootJob requested accepted accounting).requested = (requested || accepted) := by
  cases requested <;> cases accepted <;> rfl

theorem root_job_accepted_request_is_never_resent (accepted : Bool)
    (accounting : Except Unit Nat) :
    terminateRootJob true accepted accounting = refreshRootJob true accounting := rfl

theorem root_job_refresh_requires_zero (requested : Bool) (accounting : Except Unit Nat) :
    (refreshRootJob requested accounting).quiescence = .ok true ↔ accounting = .ok 0 := by
  cases accounting with
  | error error => cases error <;> simp [refreshRootJob, rootJobQuiescence]
  | ok count => cases count <;> simp [refreshRootJob, rootJobQuiescence]

theorem root_job_termination_requires_zero (requested accepted : Bool)
    (accounting : Except Unit Nat) :
    (terminateRootJob requested accepted accounting).quiescence = .ok true ↔
      (requested = true ∨ accepted = true) ∧ accounting = .ok 0 := by
  have observed := root_job_refresh_requires_zero true accounting
  change (rootJobQuiescence accounting = .ok true ↔ accounting = .ok 0) at observed
  cases requested <;> cases accepted <;>
    simp [terminateRootJob, refreshRootJob, observed]

def AccountingResult.toRootJobCount : AccountingResult → Except Unit Nat
  | .observed active => .ok active
  | .queryFailed | .invalidLength => .error ()

theorem root_job_termination_requires_complete_zero (requested accepted : Bool)
    (fieldEnd capacity : Nat) (reply : AccountingReply) :
    (terminateRootJob requested accepted
      (decodeAccounting fieldEnd capacity reply).toRootJobCount).quiescence = .ok true ↔
      (requested = true ∨ accepted = true) ∧
        ∃ bytes, reply = .written bytes 0 ∧ fieldEnd ≤ bytes ∧ bytes ≤ capacity := by
  have zero (result : AccountingResult) :
      result.toRootJobCount = .ok 0 ↔ result = .observed 0 := by
    cases result <;> simp [AccountingResult.toRootJobCount]
  simp only [root_job_termination_requires_zero, zero, accounting_count_requires_complete_reply]

example : (terminateRootJob false true (.error ())).quiescence = .error .accountingFailed := rfl

namespace ExitRegistry

structure Registration where
  id : Nat
  pid : Nat
  notified : Bool
  deriving DecidableEq

structure ProbeResult where
  retained : Option Registration
  failed : Bool

def confirm (root : Registration) : Except Unit Bool → ProbeResult
  | .ok true => ⟨none, false⟩
  | .ok false => ⟨some { root with notified := true }, false⟩
  | .error _ => ⟨some { root with notified := true }, true⟩

structure RegistryResult where
  roots : List Registration
  failed : Bool

def checkFirst (selects : Registration → Bool) (wait : Registration → Except Unit Bool) :
    List Registration → RegistryResult
  | [] => ⟨[], false⟩
  | root :: rest =>
      if selects root then
        let result := confirm root (wait root)
        ⟨result.retained.toList ++ rest, result.failed⟩
      else
        let result := checkFirst selects wait rest
        ⟨root :: result.roots, result.failed⟩

def recordExit (pid : Nat) :=
  checkFirst (fun root => root.pid == pid)

def recheck (id : Nat) :=
  checkFirst (fun root => root.id == id && root.notified)

def recordEmpty (confirmed : Bool) (roots : List Registration) : List Registration :=
  if confirmed then [] else roots

theorem a_pid_packet_requires_its_own_signaled_handle (root : Registration)
    (wait : Except Unit Bool) :
    (confirm root wait).retained = none ↔ wait = .ok true := by
  cases wait with
  | error error => cases error <;> simp [confirm]
  | ok signaled => cases signaled <;> simp [confirm]

theorem a_probe_failure_preserves_the_pending_generation (root : Registration) :
    confirm root (.error ()) = ⟨some { root with notified := true }, true⟩ := rfl

theorem only_the_first_matching_generation_is_checked
    (selects : Registration → Bool) (wait : Registration → Except Unit Bool)
    (before after : List Registration) (root : Registration)
    (earlier : ∀ entry ∈ before, selects entry = false) (found : selects root = true) :
    checkFirst selects wait (before ++ root :: after) =
      ⟨before ++ (confirm root (wait root)).retained.toList ++ after,
        (confirm root (wait root)).failed⟩ := by
  induction before with
  | nil => simp [checkFirst, found]
  | cons entry rest ih =>
      have unmatched : selects entry = false := earlier entry (by simp)
      have remaining : ∀ other ∈ rest, selects other = false := by
        intro other member
        exact earlier other (by simp [member])
      simp [checkFirst, unmatched, ih remaining]

theorem an_early_packet_is_rechecked_by_registration_id (root : Registration) :
    let pending := (recordExit root.pid (fun _ => .ok false) [root]).roots
    (recheck root.id (fun _ => .ok true) pending).roots = [] := by
  simp [recordExit, recheck, checkFirst, confirm]

theorem unconfirmed_zero_preserves_every_registration (roots : List Registration) :
    recordEmpty false roots = roots := rfl

end ExitRegistry

namespace RegistrySweep

inductive Probe where
  | running | signaled | failed
  deriving DecidableEq

def Probe.keep : Probe → Bool
  | .running | .failed => true
  | .signaled => false

structure Batch where
  retained : List Probe
  pending : List Probe
  checked : Nat

def checkBatch : Nat → List Probe → Batch
  | 0, roots => ⟨[], roots, 0⟩
  | _ + 1, [] => ⟨[], [], 0⟩
  | budget + 1, root :: rest =>
      let result := checkBatch budget rest
      ⟨if root.keep then root :: result.retained else result.retained,
        result.pending, result.checked + 1⟩

theorem batch_checks_only_the_budgeted_prefix (budget : Nat) (roots : List Probe) :
    checkBatch budget roots =
      ⟨(roots.take budget).filter Probe.keep, roots.drop budget, min budget roots.length⟩ := by
  induction budget generalizing roots with
  | zero => simp [checkBatch]
  | succ budget ih =>
      cases roots with
      | nil => simp [checkBatch]
      | cons head rest =>
          cases head <;> simp [checkBatch, List.filter_cons, Probe.keep, ih, Nat.succ_min_succ]

theorem batch_preserves_failed_probes (budget : Nat) (roots : List Probe) :
    (checkBatch budget roots).retained.count .failed = (roots.take budget).count .failed := by
  rw [batch_checks_only_the_budgeted_prefix]
  induction roots.take budget with
  | nil => rfl
  | cons head rest ih => cases head <;> simp [List.filter_cons, Probe.keep, ih]

theorem a_positive_batch_advances_a_pending_round (budget : Nat) (roots : List Probe)
    (positive : 0 < budget) (nonempty : roots ≠ []) :
    (checkBatch budget roots).pending.length < roots.length := by
  rw [batch_checks_only_the_budgeted_prefix]
  simp only [List.length_drop]
  have lengthPositive : 0 < roots.length := by cases roots <;> simp_all
  omega

structure Round where
  visited : List Probe
  pending : List Probe
  appended : List Probe

def beginRound (round : Round) : Round :=
  if round.pending.isEmpty then ⟨[], round.visited ++ round.appended, []⟩ else round

def checkRound (round : Round) (budget : Nat) : Round :=
  if budget = 0 then round
  else
    let current := beginRound round
    let result := checkBatch budget current.pending
    ⟨current.visited ++ result.retained, result.pending, current.appended⟩

theorem new_registrations_do_not_extend_a_pending_round (round : Round)
    (budget : Nat) (newRoots : List Probe) (openRound : round.pending.isEmpty = false) :
    (checkRound { round with appended := round.appended ++ newRoots } budget).pending =
      (checkRound round budget).pending := by
  by_cases zero : budget = 0 <;> simp [checkRound, beginRound, openRound, zero]

def cursorAfterRemoval (cursor removed : Nat) : Nat :=
  cursor - if removed < cursor then 1 else 0

theorem removal_preserves_sweep_boundary_order (next boundary size removed : Nat)
    (ordered : next ≤ boundary) (inBounds : boundary ≤ size) (present : removed < size) :
    cursorAfterRemoval next removed ≤ cursorAfterRemoval boundary removed ∧
      cursorAfterRemoval boundary removed ≤ size - 1 := by
  unfold cursorAfterRemoval
  split <;> split <;> omega

end RegistrySweep

end HoiminOracle.WindowsJobNotifications
