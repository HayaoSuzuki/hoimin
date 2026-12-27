import ReleaseOracle.GitHubReleasePublicationModel

namespace ReleaseOracle.ReleaseDispatch

structure Source where
  repositoryOK : Bool
  mainPush : Bool
  enabled : Bool
  cancelled : Bool
  publishOK : Bool
  tag : Nat
  releaseCommit : Nat
  manifestSha256 : Nat

def eligible (source : Source) : Bool :=
  source.repositoryOK && source.mainPush && source.enabled && !source.cancelled && source.publishOK

inductive Reply | refused | accepted | acceptedWithoutReply | unresolved
  deriving DecidableEq, Repr

inductive JobResult | skipped | failed | acknowledged
  deriving DecidableEq, Repr

structure Request where
  attempt : Nat
  tag : Nat
  releaseCommit : Nat
  manifestSha256 : Nat
  deriving DecidableEq, Repr

structure Run where
  id : Nat
  request : Request
  checkout : Nat
  deriving DecidableEq, Repr

structure State where
  main : Nat
  attempts : Nat := 0
  waiting : List Request := []
  runs : List Run := []
  deriving DecidableEq, Repr

def materialize (state : State) (request : Request) : State :=
  { state with runs := state.runs ++ [⟨state.runs.length + 1, request, state.main⟩] }

/-- The dispatch job consumes the process exit status. The service can have
already created a child run, or can still be processing the request. -/
def dispatch (state : State) (source : Source) (reply : Reply) : State × JobResult :=
  if eligible source then
    let submitted := { state with attempts := state.attempts + 1 }
    let request : Request := ⟨submitted.attempts, source.tag, source.releaseCommit, source.manifestSha256⟩
    match reply with
    | .refused => (submitted, .failed)
    | .accepted => (materialize submitted request, .acknowledged)
    | .acceptedWithoutReply => (materialize submitted request, .failed)
    | .unresolved => ({ submitted with waiting := submitted.waiting ++ [request] }, .failed)
  else (state, .skipped)

def settle (state : State) (attempt : Nat) (accepted : Bool) : State :=
  match state.waiting.find? (fun request => request.attempt == attempt) with
  | none => state
  | some request =>
    let settled := { state with waiting := state.waiting.filter (fun r => r.attempt != attempt) }
    if accepted then materialize settled request else settled

inductive Preparation | unresolvedRevision | commitMismatch | notReachable | admitted (commit : Nat)
  deriving DecidableEq, Repr

/-- The exact tag ref supplies a commit for the child checkout's ancestry check.
An automatic dispatch also pins the producer's release commit. -/
def prepare (checkout : Nat) (tagCommit expectedCommit : Option Nat)
    (ancestor : Nat → Nat → Bool) : Preparation :=
  match tagCommit with
  | none => .unresolvedRevision
  | some commit =>
    if expectedCommit = none ∨ expectedCommit = some commit then
      if ancestor commit checkout then .admitted commit else .notReachable
    else .commitMismatch

theorem automatic_dispatch_requires_published_release (release : GitHubReleasePublication.Release count)
    (publication : GitHubReleasePublication.Job count) (source : Source)
    (receipt : source.publishOK = (GitHubReleasePublication.run release publication).succeeded)
    (allowed : eligible source = true) :
    ∃ assets, (GitHubReleasePublication.run release publication).release = .published assets := by
  have published : source.publishOK = true := by
    simp [eligible] at allowed
    exact allowed.2
  exact GitHubReleasePublication.successful_run_is_published release publication (receipt ▸ published)

theorem failed_publish_blocks_automatic_dispatch (state : State) (source : Source) (reply : Reply)
    (failed : source.publishOK = false) :
    dispatch state source reply = (state, .skipped) := by
  simp [dispatch, eligible, failed]

theorem accepted_without_reply_then_retry_creates_two_runs (state : State) (source : Source)
    (allowed : eligible source = true) (head : Nat) :
    let first := (dispatch state source .acceptedWithoutReply).1
    let retry := dispatch { first with main := head } source .accepted
    (dispatch state source .acceptedWithoutReply).2 = .failed ∧ retry.2 = .acknowledged ∧
    retry.1.runs = state.runs ++ [
      ⟨state.runs.length + 1, ⟨state.attempts + 1, source.tag, source.releaseCommit, source.manifestSha256⟩, state.main⟩,
      ⟨state.runs.length + 2, ⟨state.attempts + 2, source.tag, source.releaseCommit, source.manifestSha256⟩, head⟩] := by
  simp [dispatch, materialize, allowed, List.append_assoc, Nat.add_assoc]

theorem settle_does_not_consume_a_later_dispatch (state : State) (source : Source)
    (allowed : eligible source = true) (unique : ∀ request ∈ state.waiting, request.attempt ≤ state.attempts)
    (head : Nat) :
    let pending := (dispatch state source .unresolved).1
    let retry := (dispatch { pending with main := head } source .accepted).1
    (settle retry (state.attempts + 1) true).runs = state.runs ++ [
      ⟨state.runs.length + 1, ⟨state.attempts + 2, source.tag, source.releaseCommit, source.manifestSha256⟩, head⟩,
      ⟨state.runs.length + 2, ⟨state.attempts + 1, source.tag, source.releaseCommit, source.manifestSha256⟩, head⟩] := by
  have noEarlier : state.waiting.find? (fun request => request.attempt == state.attempts + 1) = none := by
    apply List.find?_eq_none.mpr
    intro request member
    have bound := unique request member
    simp only [beq_iff_eq]
    intro equal
    omega
  simp [dispatch, settle, materialize, allowed, List.find?_append, noEarlier, List.append_assoc, Nat.add_assoc]

theorem admitted_commit_matches_tag_and_requested_revision (checkout : Nat) (tagCommit expectedCommit : Option Nat)
    (ancestor : Nat → Nat → Bool) (commit : Nat)
    (admitted : prepare checkout tagCommit expectedCommit ancestor = .admitted commit) :
    tagCommit = some commit ∧ (expectedCommit = none ∨ expectedCommit = some commit) ∧
      ancestor commit checkout = true := by
  cases tagCommit with
  | none => simp [prepare] at admitted
  | some revision =>
    by_cases matching : expectedCommit = none ∨ expectedCommit = some revision
    · by_cases reachable : ancestor revision checkout
      · simp [prepare, matching, reachable] at admitted
        subst revision
        simp [matching, reachable]
      · simp [prepare, matching, reachable] at admitted
    · simp [prepare, matching] at admitted

theorem automatic_preparation_matches_dispatch_commit (run : Run) (tagCommit : Option Nat)
    (ancestor : Nat → Nat → Bool) (commit : Nat)
    (admitted : prepare run.checkout tagCommit (some run.request.releaseCommit) ancestor = .admitted commit) :
    commit = run.request.releaseCommit ∧ ancestor commit run.checkout = true := by
  have evidence := admitted_commit_matches_tag_and_requested_revision _ _ _ _ _ admitted
  exact ⟨by simpa [eq_comm] using evidence.2.1, evidence.2.2⟩

theorem preparation_requires_a_tag (checkout : Nat) (expectedCommit : Option Nat)
    (ancestor : Nat → Nat → Bool) :
    prepare checkout none expectedCommit ancestor = .unresolvedRevision := rfl

end ReleaseOracle.ReleaseDispatch
