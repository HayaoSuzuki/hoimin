import ReleaseOracle.PyPIPropagationModel

/- A single concurrency group for an index and release version. Inspection
completes before queueing. Filenames store immutable content identities and
the publisher stops after the first failed upload response. -/
namespace ReleaseOracle.PyPIPublication

structure Group where
  running : Option Nat
  pending : Option Nat
  deriving DecidableEq, Repr

def enqueue (group : Group) (job : Nat) : Option (Group × Option Nat) :=
  if group.running = some job ∨ group.pending = some job then none
  else some ({ group with pending := some job }, group.pending)

def acquire (group : Group) : Option Group :=
  match group.running, group.pending with
  | none, some job => some ⟨some job, none⟩
  | _, _ => none

def release (group : Group) (job : Nat) : Option Group :=
  if group.running = some job then some { group with running := none } else none

theorem enqueue_preserves_running_and_replaces_pending (group next : Group) (job : Nat)
    (cancelled : Option Nat) (queued : enqueue group job = some (next, cancelled)) :
    next.running = group.running ∧ next.pending = some job ∧ cancelled = group.pending := by
  unfold enqueue at queued
  split at queued
  · contradiction
  · have eq := Option.some.inj queued
    cases eq
    simp

theorem acquire_requires_idle_group (group next : Group) (entered : acquire group = some next) :
    group.running = none ∧ next.running = group.pending ∧ next.pending = none := by
  cases group with
  | mk running pending =>
    cases running <;> cases pending <;> simp [acquire] at entered
    cases entered
    simp

theorem release_keeps_pending (group next : Group) (job : Nat)
    (released : release group job = some next) :
    group.running = some job ∧ next.running = none ∧ next.pending = group.pending := by
  unfold release at released
  split at released
  · rename_i owns
    cases Option.some.inj released
    simp [owns]
  · contradiction

abbrev Files := Nat → Option Nat

inductive Reply
  | acknowledged
  | refused
  | committedWithoutReply
  deriving DecidableEq, Repr

structure Upload where
  filename : Nat
  digest : Nat
  reply : Reply
  deriving DecidableEq, Repr

inductive Result
  | completed
  | reused
  | duplicate
  | requestFailed
  deriving DecidableEq, Repr

def store (files : Files) (file : Upload) : Files :=
  fun name => if name = file.filename then some file.digest else files name

def send (files : Files) (file : Upload) : Files × Result :=
  if (files file.filename).isSome then (files, .duplicate)
  else match file.reply with
    | .acknowledged => (store files file, .completed)
    | .refused => (files, .requestFailed)
    | .committedWithoutReply => (store files file, .requestFailed)

def upload (files : Files) : List Upload → Files × Result
  | [] => (files, .completed)
  | file :: rest =>
    let (next, result) := send files file
    if result = .completed then upload next rest else (next, result)

inductive Decision | upload | reuse
  deriving DecidableEq, Repr

def decide (inspection : PyPIPropagation.Result) : Option Decision :=
  match inspection with
  | .absent => some .upload
  | .verified => some .reuse
  | .failed _ => none

def publish (files : Files) (decision : Decision) (plan : List Upload) : Files × Result :=
  match decision with
  | .upload => upload files plan
  | .reuse => (files, .reused)

private theorem store_preserves_other_file (files : Files) (file : Upload) (name digest : Nat)
    (fresh : files file.filename = none) (existing : files name = some digest) :
    store files file name = some digest := by
  have different : name ≠ file.filename := by
    intro same
    subst name
    simp [fresh] at existing
  simp [store, different, existing]

theorem send_preserves_existing_file (files : Files) (file : Upload) (name digest : Nat)
    (existing : files name = some digest) : (send files file).1 name = some digest := by
  cases same : files file.filename
  · cases reply : file.reply <;> simp [send, same, reply, existing]
    all_goals exact store_preserves_other_file files file name digest same existing
  · simp [send, same, existing]

theorem upload_preserves_existing_file (files : Files) (plan : List Upload) (name digest : Nat)
    (existing : files name = some digest) : (upload files plan).1 name = some digest := by
  induction plan generalizing files with
  | nil => exact existing
  | cons file rest ih =>
    have preserved := send_preserves_existing_file files file name digest existing
    simp only [upload]
    split
    · exact ih _ preserved
    · exact preserved

theorem stale_absence_refuses_duplicate_even_with_matching_digest (files : Files) (first : Upload)
    (remaining : List Upload) (alreadyPublished : files first.filename = some first.digest) :
    publish files .upload (first :: remaining) = (files, .duplicate) := by
  simp [publish, upload, send, alreadyPublished]

theorem prefix_survives_a_failed_later_request (files : Files) (first second : Upload)
    (fresh : files first.filename = none)
    (ack : first.reply = .acknowledged)
    (different : second.filename ≠ first.filename)
    (secondFresh : files second.filename = none) (refused : second.reply = .refused) :
    let result := upload files [first, second]
    result.1 first.filename = some first.digest ∧ result.2 = .requestFailed := by
  simp [upload, send, fresh, ack, refused, store, different, secondFresh]

theorem missing_reply_can_leave_all_files_stored (files : Files) (last : Upload)
    (fresh : files last.filename = none) (lost : last.reply = .committedWithoutReply) :
    let result := upload files [last]
    result.1 last.filename = some last.digest ∧ result.2 = .requestFailed := by
  simp [upload, send, fresh, lost, store]

/-- An unresolved request can finish once the publisher's slot is free.
Its final result affects the index without reviving the failed workflow. -/
def settleDetached (files : Files) (file : Upload) (acceptedByIndex : Bool) : Files :=
  if acceptedByIndex then (send files { file with reply := .acknowledged }).1 else files

theorem detached_result_preserves_existing_file (files : Files) (file : Upload)
    (acceptedByIndex : Bool) (name digest : Nat) (existing : files name = some digest) :
    settleDetached files file acceptedByIndex name = some digest := by
  cases acceptedByIndex
  · exact existing
  · exact send_preserves_existing_file files _ name digest existing

theorem detached_acceptance_can_make_the_next_submission_a_duplicate
    (files : Files) (file : Upload) (later : List Upload) (fresh : files file.filename = none) :
    let settled := settleDetached files file true
    settled file.filename = some file.digest ∧
      publish settled .upload (file :: later) = (settled, .duplicate) := by
  intro settled
  have stored : settled file.filename = some file.digest := by
    simp [settled, settleDetached, send, fresh, store]
  exact ⟨stored, stale_absence_refuses_duplicate_even_with_matching_digest settled file later stored⟩

theorem verified_inspection_reuses_existing_files (files : Files)
    (plan : List Upload) :
    decide .verified = some .reuse ∧ publish files .reuse plan = (files, .reused) :=
  ⟨rfl, rfl⟩

inductive Index | testPyPI | production
  deriving DecidableEq, Repr

inductive Stage
  | inspect (index : Index)
  | publish (index : Index) (decision : Decision)
  | verify (index : Index)
  | done
  | failed
  deriving DecidableEq, Repr

inductive PublisherExit
  | finished (result : Result)
  | jobFailed
  deriving DecidableEq, Repr

inductive Event
  | inspected (result : PyPIPropagation.Result)
  | publisherExited (exit : PublisherExit)
  | verified (result : PyPIPropagation.Result)
  deriving DecidableEq, Repr

def isProduction : Stage → Bool
  | .inspect .production | .publish .production _ | .verify .production => true
  | _ => false

/-- Only the upload action may fail and leave the dependent verification
    eligible to run. Skips from verified reuse also require post-verification. -/
def mayReconcile : Decision → PublisherExit → Bool
  | .upload, .finished .completed | .upload, .finished .duplicate
  | .upload, .finished .requestFailed | .reuse, .finished .reused => true
  | _, _ => false

def advance (productionRequested : Bool) (stage : Stage) (event : Event) : Option Stage :=
  match stage, event with
  | .inspect index, .inspected result =>
    some (match decide result with
      | none => .failed
      | some decision => .publish index decision)
  | .publish index decision, .publisherExited exit =>
    some (if mayReconcile decision exit then .verify index else .failed)
  | .verify index, .verified result =>
    some (if result = .verified then
      if index = .testPyPI ∧ productionRequested then .inspect .production else .done
    else .failed)
  | _, _ => none

theorem production_entry_requires_own_test_verification
    (enabled : Bool) (stage next : Stage) (event : Event)
    (before : isProduction stage = false) (after : isProduction next = true)
    (advanced : advance enabled stage event = some next) :
    stage = .verify .testPyPI ∧ event = .verified .verified ∧ enabled = true := by
  cases stage <;> cases event <;> simp [advance] at advanced
  case inspect.inspected index result =>
    subst next
    cases index <;> cases result <;> simp_all [decide, isProduction]
  case publish.publisherExited index decision result =>
    subst next
    cases index <;> by_cases permitted : mayReconcile decision result = true <;>
      simp_all [isProduction]
  case verify.verified index result =>
    subst next
    cases index <;> cases result <;> cases enabled <;> simp_all [isProduction]

theorem failed_publisher_job_blocks_verification (enabled : Bool) (index : Index)
    (decision : Decision) :
    advance enabled (.publish index decision) (.publisherExited .jobFailed) = some .failed := by
  cases decision <;> rfl

theorem failed_action_can_reconcile_but_cannot_admit_production (index : Index)
    (result : Result) (unsuccessful : result = .duplicate ∨ result = .requestFailed) :
    advance true (.publish index .upload) (.publisherExited (.finished result)) = some (.verify index) := by
  rcases unsuccessful with rfl | rfl <;> rfl

end ReleaseOracle.PyPIPublication
