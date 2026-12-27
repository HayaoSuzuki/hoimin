/- Models the two refs in the release reservation's atomic push. The model
tracks lightweight tag targets and separates ref advertisement from the
atomic application of the emitted commands. -/
namespace ReleaseOracle.ReleaseTagPush

structure Remote where
  frontier : Option Nat
  tag : Nat → Option Nat

structure Request where
  observedFrontier : Option Nat
  commit : Nat
  version : Nat
  deriving DecidableEq, Repr

def install (remote : Remote) (request : Request) : Remote :=
  ⟨some request.commit, fun version =>
    if version = request.version then some request.commit else remote.tag version⟩

/-- The state update, when needed, checks its lease. Stable tags are immutable.
A rejected atomic push applies neither ref update. -/
def push (remote : Remote) (request : Request) : Option Remote :=
  if remote.frontier = some request.commit ∨ remote.frontier = request.observedFrontier then
    if (remote.tag request.version).isNone ∨ remote.tag request.version = some request.commit then
      some (install remote request)
    else none
  else none

theorem stale_frontier_blocks_different_target (remote : Remote) (request : Request)
    (different : remote.frontier ≠ some request.commit)
    (stale : remote.frontier ≠ request.observedFrontier) :
    push remote request = none := by
  simp [push, different, stale]

theorem conflicting_version_blocks_both_updates (remote : Remote) (request : Request)
    (owner : Nat) (occupied : remote.tag request.version = some owner)
    (different : owner ≠ request.commit) : push remote request = none := by
  simp [push, occupied, different]

theorem accepted_push_preserves_old_tag (remote after : Remote) (request : Request)
    (accepted : push remote request = some after)
    (version owner : Nat) (existing : remote.tag version = some owner) :
    after.tag version = some owner := by
  unfold push at accepted
  split at accepted
  · split at accepted
    · have installed := Option.some.inj accepted
      subst after
      by_cases same : version = request.version
      · subst version
        have ownerMatches : owner = request.commit := by
          simpa [existing] using
            ‹(remote.tag request.version).isNone = true ∨
              remote.tag request.version = some request.commit›
        simp [install, ownerMatches]
      · simp [install, same, existing]
    · contradiction
  · contradiction

theorem same_target_allows_new_tag_at_stale_lease (remote : Remote) (request : Request)
    (targetReached : remote.frontier = some request.commit)
    (unused : remote.tag request.version = none) :
    push remote request = some (install remote request) := by
  simp [push, targetReached, unused]

theorem already_installed_is_idempotent (remote : Remote) (request : Request)
    (targetReached : remote.frontier = some request.commit)
    (tagInstalled : remote.tag request.version = some request.commit) :
    push remote request = some remote := by
  have same : install remote request = remote := by
    cases remote with
    | mk frontier tag =>
      simp only [install, Remote.mk.injEq]
      refine ⟨targetReached.symm, ?_⟩
      funext version
      by_cases selected : version = request.version
      · subst version
        simpa using tagInstalled.symm
      · simp [selected]
  simp [push, targetReached, tagInstalled, same]

/-- Two requests can arrive with the same old lease and target, but with
different versions. After the first reservation, the shared state update
is a no-op for the second request. -/
theorem distinct_floors_can_install_two_tags (remote : Remote) (first second : Request)
    (firstLease : remote.frontier = first.observedFrontier)
    (sameTarget : first.commit = second.commit)
    (differentVersion : first.version ≠ second.version)
    (freeFirst : remote.tag first.version = none)
    (freeSecond : remote.tag second.version = none) :
    push remote first = some (install remote first) ∧
      push (install remote first) second = some (install (install remote first) second) ∧
      (install (install remote first) second).tag first.version = some first.commit ∧
      (install (install remote first) second).tag second.version = some first.commit := by
  refine ⟨by simp [push, firstLease, freeFirst], ?_, ?_, ?_⟩
  · apply same_target_allows_new_tag_at_stale_lease
    · simp [install, sameTarget]
    · simp [install, Ne.symm differentVersion, freeSecond]
  · simp [install, differentVersion]
  · simp [install, sameTarget]

/-- An older reservation can pick a higher manifest floor. The next request
for the newer commit then advances the version. A stale, earlier request
for that same newer commit can still create its previously unoccupied tag. -/
theorem intervening_release_can_leave_two_tags :
    let initial : Remote := ⟨none, fun _ => none⟩
    let stale : Request := ⟨none, 2, 1⟩
    let older : Request := ⟨none, 1, 2⟩
    let fresh : Request := ⟨some 1, 2, 3⟩
    let first := install initial older
    let second := install first fresh
    let final := install second stale
    push initial older = some first ∧ push first fresh = some second ∧
      push second stale = some final ∧ final.tag 1 = some 2 ∧ final.tag 3 = some 2 := by
  exact ⟨rfl, rfl, rfl, rfl, rfl⟩

structure Commands where
  request : Request
  updateFrontier : Bool
  createTag : Bool
  deriving DecidableEq, Repr

/-- A ref at its requested target is omitted. A sent state update retains the
lease checked against the advertisement, and tag creation expects no old tag. -/
def select (advertised : Remote) (request : Request) : Option Commands :=
  if advertised.frontier = some request.commit ∨ advertised.frontier = request.observedFrontier then
    if (advertised.tag request.version).isNone ∨ advertised.tag request.version = some request.commit then
      some ⟨request, advertised.frontier != some request.commit,
        (advertised.tag request.version).isNone⟩
    else none
  else none

def applyCommands (current : Remote) (commands : Commands) : Remote :=
  ⟨if commands.updateFrontier then some commands.request.commit else current.frontier,
    fun version => if commands.createTag ∧ version = commands.request.version
      then some commands.request.commit else current.tag version⟩

/-- The server tests the old value of each sent command against the refs at
application. Either every command applies or the push leaves the refs alone. -/
def receive (current : Remote) (commands : Commands) : Option Remote :=
  if (commands.updateFrontier → current.frontier = commands.request.observedFrontier) ∧
      (commands.createTag → current.tag commands.request.version = none) then
    some (applyCommands current commands)
  else none

def pushBetween (advertised current : Remote) (request : Request) : Option Remote :=
  (select advertised request).bind (receive current)

theorem sent_frontier_rejects_a_changed_old_value (current : Remote) (commands : Commands)
    (sent : commands.updateFrontier = true)
    (changed : current.frontier ≠ commands.request.observedFrontier) :
    receive current commands = none := by
  simp [receive, sent, changed]

theorem sent_tag_rejects_any_intervening_creation (current : Remote) (commands : Commands)
    (owner : Nat) (sent : commands.createTag = true)
    (occupied : current.tag commands.request.version = some owner) :
    receive current commands = none := by
  simp [receive, sent, occupied]

theorem successful_retry_rejects_late_frontier_update (before after : Remote)
    (original retry : Commands) (applied : receive before retry = some after)
    (originalSent : original.updateFrontier = true) (retrySent : retry.updateFrontier = true)
    (sameCommit : retry.request.commit = original.request.commit)
    (differentLease : original.request.observedFrontier ≠ some original.request.commit) :
    receive after original = none := by
  apply sent_frontier_rejects_a_changed_old_value after original originalSent
  unfold receive at applied
  split at applied
  · have installed := Option.some.inj applied
    subst after
    simpa [applyCommands, retrySent, sameCommit] using Ne.symm differentLease
  · contradiction

theorem omitted_frontier_keeps_its_current_value (current result : Remote) (commands : Commands)
    (omitted : commands.updateFrontier = false)
    (accepted : receive current commands = some result) :
    result.frontier = current.frontier := by
  unfold receive at accepted
  split at accepted
  · have eq := Option.some.inj accepted
    subst result
    simp [applyCommands, omitted]
  · contradiction

theorem accepted_commands_preserve_existing_tags (current result : Remote) (commands : Commands)
    (accepted : receive current commands = some result)
    (version owner : Nat) (existing : current.tag version = some owner) :
    result.tag version = some owner := by
  unfold receive at accepted
  split at accepted
  · rename_i allowed
    have eq := Option.some.inj accepted
    subst result
    by_cases same : version = commands.request.version
    · subst version
      cases create : commands.createTag
      · simp [applyCommands, existing, create]
      · have free := allowed.2 create
        simp [existing] at free
    · simp [applyCommands, same, existing]
  · contradiction

private theorem commands_match_install (advertised : Remote) (request : Request)
    (allowed : (advertised.tag request.version).isNone ∨ advertised.tag request.version = some request.commit) :
    applyCommands advertised ⟨request, advertised.frontier != some request.commit,
      (advertised.tag request.version).isNone⟩ = install advertised request := by
  cases advertised with
  | mk frontier tag =>
    change Remote.mk _ _ = Remote.mk _ _
    simp only [Remote.mk.injEq]
    constructor
    · by_cases same : frontier = some request.commit <;> simp [same]
    · funext version
      by_cases selected : version = request.version
      · subst version
        cases allowed with
        | inl absent => simp [absent]
        | inr existing =>
          change tag request.version = some request.commit at existing
          simp [existing]
      · simp [selected]

theorem no_interference_agrees_with_atomic_push (remote : Remote) (request : Request) :
    pushBetween remote remote request = push remote request := by
  unfold pushBetween select push
  split
  · rename_i frontier
    split
    · rename_i tag
      simp only [Option.bind, receive]
      have permitted : ((remote.frontier != some request.commit) = true →
          remote.frontier = request.observedFrontier) ∧
          ((remote.tag request.version).isNone = true → remote.tag request.version = none) := by
        constructor
        · intro differs
          rcases frontier with same | lease
          · simp [same] at differs
          · exact lease
        · cases remote.tag request.version <;> simp
      simpa only [ite_eq_left permitted, Option.some.injEq] using commands_match_install remote request tag
    · rfl
  · rfl

/-- The lookup already selects the highest stable tag for the requested
commit. A failed lookup supplies no evidence of whether the push applied. -/
inductive TagLookup where
  | found (version : Nat) | missing | unavailable
  deriving DecidableEq, Repr

inductive Recovery where
  | reserved (version : Nat) | retry | exhausted | readFailed
  deriving DecidableEq, Repr

def recoverUncertainPush (remaining : Nat) : TagLookup → Recovery
  | .found version => .reserved version
  | .missing => if remaining = 0 then .exhausted else .retry
  | .unavailable => .readFailed

theorem observed_tag_recovers_uncertain_push (remaining version : Nat) :
    recoverUncertainPush remaining (.found version) = .reserved version := rfl

theorem retry_requires_missing_tag_and_budget (remaining : Nat) (lookup : TagLookup) :
    recoverUncertainPush remaining lookup = .retry ↔ lookup = .missing ∧ remaining > 0 := by
  cases lookup <;> cases remaining <;> simp [recoverUncertainPush]

theorem exhausted_budget_only_accepts_observed_tag (lookup : TagLookup) (version : Nat) :
    recoverUncertainPush 0 lookup = .reserved version ↔ lookup = .found version := by
  cases lookup <;> simp [recoverUncertainPush]

theorem unavailable_lookup_disallows_retry (remaining : Nat) :
    recoverUncertainPush remaining .unavailable = .readFailed := rfl

structure Listing where
  frontier : Option Nat
  tags : List (Nat × Nat)

def maxTag (tags : List (Nat × Nat)) : Option (Nat × Nat) :=
  tags.foldl (fun best tag => if (best.map Prod.fst).any (· ≥ tag.1) then best else some tag) none

def frontierIsTagged (listing : Listing) : Bool :=
  listing.frontier.all fun commit => listing.tags.any (·.2 == commit)

inductive Proposal where
  | reuse (version : Nat) | superseded | reread | push (version : Nat)
  deriving DecidableEq, Repr

def propose (listing : Listing) (commit floor : Nat) (checkFrontier := true) : Proposal :=
  match maxTag (listing.tags.filter (·.2 == commit)) with
  | some (version, _) => .reuse version
  | none =>
    let latest := maxTag listing.tags
    if listing.frontier.any (· > commit) || latest.any (·.2 > commit) then .superseded
    else if checkFrontier && !frontierIsTagged listing then .reread
    else .push ((latest.map (fun tag => max floor (tag.1 + 1))).getD floor)

theorem proposed_version_requires_tagged_frontier (listing : Listing) (commit floor version : Nat)
    (proposed : propose listing commit floor = .push version) : frontierIsTagged listing = true := by
  cases tagged : frontierIsTagged listing with
  | true => rfl
  | false =>
    simp [propose, tagged] at proposed
    split at proposed
    · contradiction
    · split at proposed <;> contradiction

theorem proposed_version_exceeds_visible_maximum (listing : Listing) (commit floor version previous owner : Nat)
    (latest : maxTag listing.tags = some (previous, owner))
    (proposed : propose listing commit floor = .push version) : previous < version := by
  simp [propose, latest] at proposed
  split at proposed
  · contradiction
  · split at proposed
    · contradiction
    · split at proposed
      · contradiction
      · simp at proposed
        omega

end ReleaseOracle.ReleaseTagPush
