import HoiminOracle.GitHubReleasePublicationModel

namespace HoiminOracle.ReleaseDispatch

structure Source where
  repositoryOK : Bool
  mainPush : Bool
  enabled : Bool
  cancelled : Bool
  publishOK : Bool
  tag : Nat

def eligible (source : Source) : Bool :=
  source.repositoryOK && source.mainPush && source.enabled && !source.cancelled && source.publishOK

inductive Reply | refused | accepted | acceptedWithoutReply | unresolved
  deriving DecidableEq, Repr

inductive JobResult | skipped | failed | acknowledged
  deriving DecidableEq, Repr

structure Request where
  attempt : Nat
  tag : Nat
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
    let request : Request := ⟨submitted.attempts, source.tag⟩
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

inductive Preparation | unresolvedRevision | notReachable | admitted (commit : Nat)
  deriving DecidableEq, Repr

/-- In the tag and branch namespaces, an unqualified name prefers the tag.
With no matching tag the same-name branch remains eligible for resolution. -/
def resolve (tag branch : Option Nat) : Option Nat := tag.orElse (fun _ => branch)

/-- A child keeps the captured checkout on job reruns. Fetching current tags
and branches supplies a separate revision for the `--is-ancestor` check. -/
def prepare (run : Run) (revision : Option Nat) (ancestor : Nat → Nat → Bool) : Preparation :=
  match revision with
  | none => .unresolvedRevision
  | some commit => if ancestor commit run.checkout then .admitted commit else .notReachable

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
      ⟨state.runs.length + 1, ⟨state.attempts + 1, source.tag⟩, state.main⟩,
      ⟨state.runs.length + 2, ⟨state.attempts + 2, source.tag⟩, head⟩] := by
  simp [dispatch, materialize, allowed, List.append_assoc, Nat.add_assoc]

theorem settle_does_not_consume_a_later_dispatch (state : State) (source : Source)
    (allowed : eligible source = true) (unique : ∀ request ∈ state.waiting, request.attempt ≤ state.attempts)
    (head : Nat) :
    let pending := (dispatch state source .unresolved).1
    let retry := (dispatch { pending with main := head } source .accepted).1
    (settle retry (state.attempts + 1) true).runs = state.runs ++ [
      ⟨state.runs.length + 1, ⟨state.attempts + 2, source.tag⟩, head⟩,
      ⟨state.runs.length + 2, ⟨state.attempts + 1, source.tag⟩, head⟩] := by
  have noEarlier : state.waiting.find? (fun request => request.attempt == state.attempts + 1) = none := by
    apply List.find?_eq_none.mpr
    intro request member
    have bound := unique request member
    simp only [beq_iff_eq]
    intro equal
    omega
  simp [dispatch, settle, materialize, allowed, List.find?_append, noEarlier, List.append_assoc, Nat.add_assoc]

theorem admitted_commit_is_ancestor_of_captured_checkout (run : Run) (resolved : Option Nat)
    (ancestor : Nat → Nat → Bool) (commit : Nat)
    (admitted : prepare run resolved ancestor = .admitted commit) :
    resolved = some commit ∧ ancestor commit run.checkout = true := by
  cases resolved with
  | none => simp [prepare] at admitted
  | some revision =>
    by_cases reachable : ancestor revision run.checkout
    · simp [prepare, reachable] at admitted
      subst revision
      simp [reachable]
    · simp [prepare, reachable] at admitted

theorem tag_takes_priority (tagCommit : Nat) (branch : Option Nat) :
    resolve (some tagCommit) branch = some tagCommit := rfl

theorem branch_can_supply_revision_without_tag (run : Run) (branchCommit : Nat)
    (ancestor : Nat → Nat → Bool) (reachable : ancestor branchCommit run.checkout = true) :
    prepare run (resolve none (some branchCommit)) ancestor = .admitted branchCommit := by
  simp [prepare, resolve, reachable]

end HoiminOracle.ReleaseDispatch
