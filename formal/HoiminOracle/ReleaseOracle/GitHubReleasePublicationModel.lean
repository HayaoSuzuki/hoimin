/- The publishing job starts after local asset verification for one reserved
tag. Uploads read the local paths later. Jobs for that tag run serially and
the modeled remote release has no other writer. -/
namespace ReleaseOracle.GitHubReleasePublication

structure ReleaseRow where
  tag : Option String
  identity : Option (Nat × Bool)
  deriving DecidableEq

inductive ReleaseLookup
  | malformed | absent | found (identity : Nat × Bool)
  deriving DecidableEq

def matchingRows (tag : String) (pages : List (List ReleaseRow)) : List ReleaseRow :=
  pages.flatten.filter (fun row => row.tag == some tag)

/-- An identity combines the numeric release ID and its draft status from
    the same row. An invalid or repeated row cannot authorize creation. -/
def identifyRelease (tag : String) (pages : List (List ReleaseRow)) : ReleaseLookup :=
  if pages = [] then .malformed
  else if pages.flatten.any (fun row => row.tag.isNone) then .malformed
  else match matchingRows tag pages with
    | [] => .absent
    | [row] =>
      match row.identity with
      | some (id, draft) => if id > 0 then .found (id, draft) else .malformed
      | none => .malformed
    | _ => .malformed

theorem absence_requires_complete_listing_without_target (tag : String) (pages : List (List ReleaseRow))
    (absent : identifyRelease tag pages = .absent) :
    pages ≠ [] ∧ pages.flatten.any (fun row => row.tag.isNone) = false ∧ matchingRows tag pages = [] := by
  by_cases noPages : pages = []
  · simp [identifyRelease, noPages] at absent
  by_cases malformed : pages.flatten.any (fun row => row.tag.isNone)
  · simp [identifyRelease, noPages, malformed] at absent
  · cases candidates : matchingRows tag pages with
    | nil => exact ⟨noPages, by simpa using malformed, rfl⟩
    | cons first rest =>
      cases rest with
      | nil =>
        cases observed : first.identity with
        | none => simp [identifyRelease, noPages, malformed, candidates, observed] at absent
        | some identity =>
          obtain ⟨id, draft⟩ := identity
          by_cases positive : id > 0 <;>
            simp [identifyRelease, noPages, malformed, candidates, observed, positive] at absent
      | cons second rest => simp [identifyRelease, noPages, malformed, candidates] at absent

theorem identified_release_uses_one_matching_row (tag : String) (pages : List (List ReleaseRow))
    (identity : Nat × Bool) (found : identifyRelease tag pages = .found identity) :
    ∃ row, matchingRows tag pages = [row] ∧ row.identity = some identity := by
  by_cases noPages : pages = []
  · simp [identifyRelease, noPages] at found
  by_cases malformed : pages.flatten.any (fun row => row.tag.isNone)
  · simp [identifyRelease, noPages, malformed] at found
  · cases candidates : matchingRows tag pages with
    | nil => simp [identifyRelease, noPages, malformed, candidates] at found
    | cons first rest =>
      cases rest with
      | nil =>
        cases observed : first.identity with
        | none => simp [identifyRelease, noPages, malformed, candidates, observed] at found
        | some reference =>
          obtain ⟨id, draft⟩ := reference
          by_cases positive : id > 0
          · simp [identifyRelease, noPages, malformed, candidates, observed, positive] at found
            exact ⟨first, rfl, by simpa [found] using observed⟩
          · simp [identifyRelease, noPages, malformed, candidates, observed, positive] at found
      | cons second rest => simp [identifyRelease, noPages, malformed, candidates] at found

inductive Asset | missing | previous | starter | verified | changed
  deriving DecidableEq, Repr

structure Assets (count : Nat) where
  required : Fin count → Asset
  extraAsset : Bool

inductive Release (count : Nat)
  | missing
  | draft (assets : Assets count)
  | published (assets : Assets count)

inductive Reply | rejected | appliedWithoutReply | acknowledged
  deriving DecidableEq, Repr

inductive Upload
  | unchanged
  | removedThenFailed
  | leftStarter
  | storedWithoutReply
  | acknowledged
  deriving DecidableEq, Repr

def uploadedAsset (changed : Bool) : Asset := if changed then .changed else .verified

def Upload.apply (before : Asset) (changed : Bool) : Upload → Asset
  | .unchanged => before
  | .removedThenFailed => .missing
  | .leftStarter => .starter
  | .storedWithoutReply | .acknowledged => uploadedAsset changed

inductive Command
  | inspect | createDraft | upload | lookupId | inspectDraftAssets | publish
  | confirmPublication | inspectPublishedAssets | planDraftUpload | inspectAfterCreate
  deriving DecidableEq, Repr

inductive PublishedListing | current | unavailable | mismatching | duplicateId
  deriving DecidableEq, Repr

inductive PublishedStatus
  | current | wrongId | wrongTag | malformed | staleDraft
  | prerelease | missingPrerelease | malformedPrerelease
  deriving DecidableEq, Repr

inductive DraftListing | current | unavailable | malformed | duplicateId | noPages
  deriving DecidableEq, Repr

inductive AssetSnapshot
  | current | mismatching | incomplete | missing | malformed | duplicate | duplicateId | starter
  deriving DecidableEq, Repr

inductive ReleaseListing | current | unavailable | malformed | duplicate
  deriving DecidableEq, Repr

structure Job (count : Nat) where
  create : Reply
  upload : Fin count → Upload
  lookupId : Bool
  publish : Reply
  changedAfterVerification : Fin count → Bool := fun _ => false
  assetListingAvailable : Bool := true
  unverifiedLocalAsset : Bool := false
  publishStatusAvailable : Bool := true
  publishedStatus : PublishedStatus := .current
  publishedAssets : AssetSnapshot := .current
  publishedListing : PublishedListing := .current
  preflightListing : DraftListing := .current
  finalDraftAssets : AssetSnapshot := .current
  initialListing : ReleaseListing := .current
  createdListing : ReleaseListing := .current

structure Result (count : Nat) where
  release : Release count
  succeeded : Bool
  calls : List Command

def transfer (assets : Assets count) (job : Job count) : Assets count :=
  { assets with required := fun name =>
      (job.upload name).apply (assets.required name) (job.changedAfterVerification name) }

private def verifyPublished (assets : Assets count) (job : Job count) (calls : List Command) :
    Result count :=
  ⟨.published assets,
    decide (job.publishedListing = .current ∧ ∀ name, assets.required name = .verified),
    calls ++ [.inspectPublishedAssets]⟩

private def publishedResponseConfirms (assets : Assets count) (job : Job count) : Prop :=
  job.publishStatusAvailable = true ∧ job.publishedStatus = .current ∧
    job.publishedAssets = .current ∧ ∀ name, assets.required name = .verified

private instance (assets : Assets count) (job : Job count) :
    Decidable (publishedResponseConfirms assets job) := by
  unfold publishedResponseConfirms
  infer_instance

private def confirmPublishedRelease (assets : Assets count) (job : Job count) (calls : List Command) :
    Result count :=
  let calls := calls ++ [.confirmPublication]
  if publishedResponseConfirms assets job then
    verifyPublished assets job calls
  else ⟨.published assets, false, calls⟩

private def issuePublication (assets : Assets count) (job : Job count) (calls : List Command)
    (confirmPublished : Bool) (confirmAcknowledged := false) : Result count :=
  let calls := calls ++ [.publish]
  if job.publish = .rejected then
    ⟨.draft assets, false, if confirmPublished then calls ++ [.confirmPublication] else calls⟩
  else
    let shouldConfirm := if job.publish = .acknowledged then confirmAcknowledged else confirmPublished
    if shouldConfirm then confirmPublishedRelease assets job calls
    else ⟨.published assets, job.publish == .acknowledged, calls⟩

private def continueDraft (assets : Assets count) (job : Job count) (calls : List Command)
    (checkDraftAssets := false) (confirmPublished := false) : Result count :=
  let updated := transfer assets job
  let calls := calls ++ [.upload]
  if ∀ name, job.upload name = .acknowledged then
    let calls := calls ++ [.lookupId]
    if job.lookupId then
      let calls := if checkDraftAssets then calls ++ [.inspectDraftAssets] else calls
      if checkDraftAssets ∧ (job.assetListingAvailable = false ∨
          ∃ name, updated.required name ≠ .verified) then
        ⟨.draft updated, false, calls⟩
      else issuePublication updated job calls confirmPublished
    else ⟨.draft updated, false, calls⟩
  else ⟨.draft updated, false, calls⟩

def emptyAssets (count : Nat) : Assets count := ⟨fun _ => .missing, false⟩

/-- A failed publish can require a read of the same release ID. The published
listing then supplies evidence for the original verified asset inventory. -/
def run (release : Release count) (job : Job count)
    (checkDraftAssets := false) (confirmPublished := false) : Result count :=
  match release with
  | .published assets =>
    if confirmPublished then
      if job.lookupId then verifyPublished assets job [.inspect, .lookupId]
      else ⟨.published assets, false, [.inspect, .lookupId]⟩
    else ⟨.published assets, true, [.inspect]⟩
  | .draft assets => continueDraft assets job [.inspect] checkDraftAssets confirmPublished
  | .missing =>
    match job.create with
    | .rejected => ⟨.missing, false, [.inspect, .createDraft]⟩
    | .appliedWithoutReply => ⟨.draft (emptyAssets count), false, [.inspect, .createDraft]⟩
    | .acknowledged =>
      continueDraft (emptyAssets count) job [.inspect, .createDraft] checkDraftAssets confirmPublished

def checked (release : Release count) (job : Job count) : Result count := run release job true true

def repairTransfer (assets : Assets count) (job : Job count) : Assets count :=
  { assets with required := fun name =>
    if assets.required name = .verified then .verified else (transfer assets job).required name }

private def publishAfterDraftSnapshot (assets : Assets count) (job : Job count)
    (calls : List Command) (confirmAcknowledged : Bool) : Result count :=
  if job.finalDraftAssets = .current then issuePublication assets job calls true confirmAcknowledged
  else ⟨.draft assets, false, calls⟩

private def repairDraft (assets : Assets count) (job : Job count) (calls : List Command)
    (confirmAcknowledged := true) : Result count :=
  let calls := calls ++ [.planDraftUpload]
  if job.preflightListing != .current then ⟨.draft assets, false, calls⟩
  else if ∀ name, assets.required name = .verified then
    publishAfterDraftSnapshot assets job calls confirmAcknowledged
  else
    let updated := repairTransfer assets job
    let calls := calls ++ [.upload, .inspectDraftAssets]
    if job.assetListingAvailable ∧ ∀ name, updated.required name = .verified then
      publishAfterDraftSnapshot updated job calls confirmAcknowledged
    else ⟨.draft updated, false, calls⟩

def reconciled (release : Release count) (job : Job count) (confirmAcknowledged := true)
    (confirmExisting := true) : Result count :=
  if job.initialListing != .current then ⟨release, false, [.inspect]⟩
  else match release with
  | .published assets =>
    if confirmExisting then confirmPublishedRelease assets job [.inspect]
    else verifyPublished assets job [.inspect]
  | .draft assets => repairDraft assets job [.inspect] confirmAcknowledged
  | .missing =>
    let calls := [.inspect, .createDraft, .inspectAfterCreate]
    match job.create with
    | .rejected => ⟨.missing, false, calls⟩
    | .appliedWithoutReply | .acknowledged =>
      let assets := emptyAssets count
      if job.createdListing = .current then repairDraft assets job calls confirmAcknowledged
      else ⟨.draft assets, false, calls⟩

theorem unavailable_release_listing_blocks_creation (release : Release count) (job : Job count)
    (invalid : job.initialListing ≠ .current) :
    reconciled release job = ⟨release, false, [.inspect]⟩ := by
  simp [reconciled, invalid]

theorem reconciled_published_retry_requires_fresh_confirmation (assets : Assets count)
    (job : Job count) :
    (reconciled (.published assets) job).succeeded = true ↔
      job.initialListing = .current ∧ job.publishStatusAvailable = true ∧
      job.publishedStatus = .current ∧ job.publishedAssets = .current ∧
      job.publishedListing = .current ∧ ∀ name, assets.required name = .verified := by
  by_cases initial : job.initialListing = .current <;>
    by_cases response : publishedResponseConfirms assets job <;>
    simp [reconciled, initial, confirmPublishedRelease, response, verifyPublished] <;>
    simp_all [publishedResponseConfirms, and_left_comm]

theorem reconciled_published_retry_only_reads_confirmed_assets (assets : Assets count)
    (job : Job count) (identified : job.initialListing = .current) :
    (reconciled (.published assets) job).release = .published assets ∧
      (reconciled (.published assets) job).calls = [.inspect, .confirmPublication] ++
        if publishedResponseConfirms assets job then [.inspectPublishedAssets]
        else [] := by
  by_cases confirmed : publishedResponseConfirms assets job <;>
    simp [reconciled, identified, confirmPublishedRelease, confirmed, verifyPublished]

theorem observed_draft_recovers_lost_create_reply (job : Job count)
    (initial : job.initialListing = .current) (confirmed : job.createdListing = .current)
    (lost : job.create = .appliedWithoutReply) :
    reconciled (.missing : Release count) job =
      repairDraft (emptyAssets count) job [.inspect, .createDraft, .inspectAfterCreate] := by
  simp [reconciled, initial, confirmed, lost]

theorem unconfirmed_draft_blocks_upload (job : Job count) (initial : job.initialListing = .current)
    (unconfirmed : job.createdListing ≠ .current) (stored : job.create ≠ .rejected) :
    reconciled (.missing : Release count) job =
      ⟨.draft (emptyAssets count), false, [.inspect, .createDraft, .inspectAfterCreate]⟩ := by
  cases reply : job.create <;> simp_all [reconciled]

theorem repair_keeps_verified_asset (assets : Assets count) (job : Job count) (name : Fin count)
    (verified : assets.required name = .verified) :
    (repairTransfer assets job).required name = .verified := by
  simp [repairTransfer, verified]

theorem unavailable_preflight_blocks_mutation (assets : Assets count) (job : Job count)
    (identified : job.initialListing = .current) (unavailable : job.preflightListing ≠ .current) :
    reconciled (.draft assets) job = ⟨.draft assets, false, [.inspect, .planDraftUpload]⟩ := by
  simp [reconciled, repairDraft, identified, unavailable]

theorem complete_draft_omits_upload (assets : Assets count) (job : Job count)
    (identified : job.initialListing = .current) (listed : job.preflightListing = .current)
    (complete : ∀ name, assets.required name = .verified) :
    reconciled (.draft assets) job =
      publishAfterDraftSnapshot assets job [.inspect, .planDraftUpload] true := by
  simp [reconciled, repairDraft, identified, listed, complete]

private theorem repair_with_invalid_snapshot_sends_no_publish (assets : Assets count)
    (job : Job count) (calls : List Command) (invalid : job.finalDraftAssets ≠ .current) :
    (repairDraft assets job calls).calls.contains .publish = calls.contains .publish := by
  by_cases listed : job.preflightListing = .current <;>
    by_cases complete : ∀ name, assets.required name = .verified <;>
    by_cases observed : job.assetListingAvailable = true ∧
      ∀ name, (repairTransfer assets job).required name = .verified <;>
    simp [repairDraft, publishAfterDraftSnapshot, listed, complete, observed, invalid]

theorem invalid_final_draft_snapshot_blocks_publication (release : Release count)
    (job : Job count) (invalid : job.finalDraftAssets ≠ .current) :
    (reconciled release job).calls.contains .publish = false := by
  by_cases initial : job.initialListing = .current
  · cases release with
    | published assets =>
      by_cases confirmed : publishedResponseConfirms assets job <;>
        simp [reconciled, initial, confirmPublishedRelease, confirmed, verifyPublished]
    | draft assets =>
      simpa [reconciled, initial] using repair_with_invalid_snapshot_sends_no_publish assets job [.inspect] invalid
    | missing =>
      by_cases createdListing : job.createdListing = .current <;> cases created : job.create <;>
        simp [reconciled, initial, createdListing, created]
      all_goals
        simpa using repair_with_invalid_snapshot_sends_no_publish (emptyAssets count) job
          [.inspect, .createDraft, .inspectAfterCreate] invalid
  · simp [reconciled, initial]

theorem stored_upload_can_publish_after_lost_reply (assets : Assets count) (job : Job count)
    (identified : job.initialListing = .current) (listed : job.preflightListing = .current)
    (pending : ¬ ∀ name, assets.required name = .verified)
    (observed : job.assetListingAvailable = true)
    (complete : ∀ name, (repairTransfer assets job).required name = .verified)
    (snapshot : job.finalDraftAssets = .current)
    (published : job.publish = .acknowledged) (available : job.publishStatusAvailable = true)
    (identity : job.publishedStatus = .current) (responseAssets : job.publishedAssets = .current)
    (listing : job.publishedListing = .current) :
    (reconciled (.draft assets) job).succeeded = true := by
  simp [reconciled, repairDraft, identified, listed, pending, observed, complete,
    publishAfterDraftSnapshot, snapshot, issuePublication, confirmPublishedRelease, verifyPublished,
    publishedResponseConfirms, published, available, identity, responseAssets, listing]

private theorem successful_issue_is_published (assets : Assets count) (job : Job count)
    (calls : List Command) (success : (issuePublication assets job calls true true).succeeded = true) :
    (issuePublication assets job calls true true).release = .published assets := by
  cases response : job.publish <;> by_cases confirmed : publishedResponseConfirms assets job <;>
    simp_all [issuePublication, confirmPublishedRelease, verifyPublished]

theorem acknowledged_write_still_requires_published_observation (assets : Assets count)
    (job : Job count) (calls : List Command) (ack : job.publish = .acknowledged)
    (success : (issuePublication assets job calls true true).succeeded = true) :
    job.publishStatusAvailable = true ∧ job.publishedStatus = .current ∧
      job.publishedAssets = .current ∧ job.publishedListing = .current := by
  by_cases observed : publishedResponseConfirms assets job
  · have listed : job.publishedListing = .current ∧ ∀ name, assets.required name = .verified := by
      simpa [issuePublication, confirmPublishedRelease, verifyPublished, ack, observed] using success
    exact ⟨observed.1, observed.2.1, observed.2.2.1, listed.1⟩
  · simp [issuePublication, confirmPublishedRelease, ack, observed] at success

private theorem successful_repair_draft_requires_all_verified_assets (assets : Assets count)
    (job : Job count) (calls : List Command) (success : (repairDraft assets job calls).succeeded = true) :
    ∃ after, (repairDraft assets job calls).release = .published after ∧
      ∀ name, after.required name = .verified := by
  have snapshot : job.finalDraftAssets = .current := by
    by_cases confirmed : job.finalDraftAssets = .current
    · exact confirmed
    · by_cases listed : job.preflightListing = .current <;>
        by_cases complete : ∀ name, assets.required name = .verified <;>
        by_cases observed : job.assetListingAvailable = true ∧
          ∀ name, (repairTransfer assets job).required name = .verified <;>
        simp [repairDraft, publishAfterDraftSnapshot, listed, complete, observed, confirmed] at success
  by_cases listed : job.preflightListing = .current
  · by_cases complete : ∀ name, assets.required name = .verified
    · have issued : (issuePublication assets job (calls ++ [.planDraftUpload]) true true).succeeded = true := by
        simpa [repairDraft, publishAfterDraftSnapshot, snapshot, listed, complete] using success
      refine ⟨assets, ?_, complete⟩
      simpa [repairDraft, publishAfterDraftSnapshot, snapshot, listed, complete] using
        successful_issue_is_published assets job _ issued
    · by_cases observed : job.assetListingAvailable = true ∧
          ∀ name, (repairTransfer assets job).required name = .verified
      · have issued : (issuePublication (repairTransfer assets job) job
            (calls ++ [.planDraftUpload, .upload, .inspectDraftAssets]) true true).succeeded = true := by
          simpa [repairDraft, publishAfterDraftSnapshot, snapshot, listed, complete, observed.1, observed.2,
            List.append_assoc] using success
        refine ⟨repairTransfer assets job, ?_, observed.2⟩
        simpa [repairDraft, publishAfterDraftSnapshot, snapshot, listed, complete, observed.1, observed.2,
          List.append_assoc] using
          successful_issue_is_published (repairTransfer assets job) job _ issued
      · simp [repairDraft, listed, complete, observed] at success
  · simp [repairDraft, listed] at success

theorem retry_of_published_release_only_reads (assets : Assets count) (job : Job count) :
    (checked (.published assets) job).release = .published assets ∧
      (checked (.published assets) job).calls =
        [.inspect, .lookupId] ++ (if job.lookupId then [.inspectPublishedAssets] else []) := by
  cases lookup : job.lookupId <;> simp [checked, run, lookup, verifyPublished]

def Release.assetAt (release : Release count) (name : Fin count) : Asset :=
  match release with
  | .missing => .missing
  | .draft assets | .published assets => assets.required name

private theorem issue_publication_preserves_asset (assets : Assets count) (job : Job count)
    (calls : List Command) (name : Fin count) :
    (issuePublication assets job calls true true).release.assetAt name = assets.required name := by
  cases response : job.publish <;> by_cases confirmed : publishedResponseConfirms assets job <;>
    simp [issuePublication, confirmPublishedRelease, response, confirmed, verifyPublished, Release.assetAt]

theorem reconciled_preserves_verified_assets (release : Release count) (job : Job count) (name : Fin count)
    (verified : release.assetAt name = .verified) :
    (reconciled release job).release.assetAt name = .verified := by
  by_cases initial : job.initialListing = .current
  · cases release with
    | missing => simp [Release.assetAt] at verified
    | published assets =>
      simp only [(reconciled_published_retry_only_reads_confirmed_assets assets job initial).1]
      exact verified
    | draft assets =>
      change assets.required name = .verified at verified
      have repaired := repair_keeps_verified_asset assets job name verified
      by_cases listed : job.preflightListing = .current <;>
        by_cases complete : ∀ file, assets.required file = .verified <;>
        by_cases observed : job.assetListingAvailable = true ∧
            ∀ file, (repairTransfer assets job).required file = .verified <;>
        by_cases snapshot : job.finalDraftAssets = .current <;>
        simp [reconciled, repairDraft, publishAfterDraftSnapshot, snapshot, initial, listed, complete, observed,
          issue_publication_preserves_asset] <;>
        simp [Release.assetAt, verified, repaired]
  · simpa [reconciled, initial] using verified

theorem retry_of_published_release_requires_matching_assets (assets : Assets count) (job : Job count) :
    (checked (.published assets) job).succeeded = true ↔
      job.lookupId = true ∧ job.publishedListing = .current ∧ ∀ name, assets.required name = .verified := by
  cases lookup : job.lookupId <;> simp [checked, run, lookup, verifyPublished]

theorem lost_publish_reply_can_be_confirmed (assets : Assets count) (job : Job count)
    (uploaded : ∀ name, job.upload name = .acknowledged) (identified : job.lookupId = true)
    (draftListing : job.assetListingAvailable = true)
    (matching : ∀ name, (transfer assets job).required name = .verified)
    (lost : job.publish = .appliedWithoutReply) :
    (checked (.draft assets) job).succeeded = true ↔
      job.publishStatusAvailable = true ∧ job.publishedStatus = .current ∧
        job.publishedAssets = .current ∧ job.publishedListing = .current := by
  simp only [checked, run, continueDraft, uploaded, identified, draftListing, matching, issuePublication,
    lost, confirmPublishedRelease, verifyPublished, publishedResponseConfirms]
  by_cases available : job.publishStatusAvailable <;>
    by_cases identity : job.publishedStatus = .current <;>
    by_cases snapshot : job.publishedAssets = .current <;>
    simp [available, identity, snapshot]

theorem rejected_publish_stays_failed (assets : Assets count) (job : Job count)
    (rejected : job.publish = .rejected) : (checked (.draft assets) job).succeeded = false := by
  simp [checked, run, continueDraft, issuePublication, rejected]
  split <;> try rfl
  split <;> try rfl
  split <;> rfl

theorem guarded_upload_ignores_an_unverified_local_asset (release : Release count) (job : Job count) :
    run release { job with unverifiedLocalAsset := true } true =
      run release { job with unverifiedLocalAsset := false } true := rfl

private theorem guarded_draft_only_publishes_verified_assets (before after : Assets count)
    (job : Job count) (calls : List Command) (confirmPublished : Bool)
    (published : (continueDraft before job calls true confirmPublished).release = .published after) :
    job.assetListingAvailable = true ∧ ∀ name, after.required name = .verified := by
  unfold continueDraft at published
  simp only [ite_true, true_and] at published
  split at published
  · split at published
    · split at published
      · contradiction
      · rename_i matching
        cases response : job.publish <;> cases confirmPublished <;>
          by_cases confirmed : publishedResponseConfirms (transfer before job) job <;>
          simp [issuePublication, confirmPublishedRelease, response, confirmed, verifyPublished] at published
        all_goals
          subst after
          simpa using matching
    · contradiction
  · contradiction

theorem new_guarded_publication_requires_verified_asset_listing (before : Release count)
    (after : Assets count) (job : Job count) (needsPublication : ∀ assets, before ≠ .published assets)
    (published : (checked before job).release = .published after) :
    job.assetListingAvailable = true ∧ ∀ name, after.required name = .verified := by
  cases before with
  | draft assets =>
    exact guarded_draft_only_publishes_verified_assets assets after job [.inspect] true published
  | missing =>
    cases created : job.create <;> simp [checked, run, created] at published
    exact guarded_draft_only_publishes_verified_assets (emptyAssets count) after job
      [.inspect, .createDraft] true published
  | published assets => exact False.elim (needsPublication assets rfl)

private theorem checked_draft_success_is_published (assets : Assets count) (job : Job count)
    (calls : List Command) (success : (continueDraft assets job calls true true).succeeded = true) :
    ∃ uploaded, (continueDraft assets job calls true true).release = .published uploaded := by
  unfold continueDraft at *
  simp only [ite_true, true_and] at *
  split at success
  · split at success
    · split at success
      · contradiction
      · cases response : job.publish <;>
          by_cases confirmed : publishedResponseConfirms (transfer assets job) job <;>
          simp_all [issuePublication, confirmPublishedRelease, verifyPublished]
    · contradiction
  · contradiction

theorem checked_success_requires_all_verified_assets (release : Release count) (job : Job count)
    (success : (checked release job).succeeded = true) :
    ∃ assets, (checked release job).release = .published assets ∧
      ∀ name, assets.required name = .verified := by
  cases release with
  | published assets =>
    exact ⟨assets, (retry_of_published_release_only_reads assets job).1,
      ((retry_of_published_release_requires_matching_assets assets job).1 success).2.2⟩
  | draft before =>
    obtain ⟨after, published⟩ := checked_draft_success_is_published before job [.inspect] success
    exact ⟨after, published,
      (guarded_draft_only_publishes_verified_assets before after job [.inspect] true published).2⟩
  | missing =>
    cases created : job.create <;> simp [checked, run, created] at success
    obtain ⟨after, published⟩ := checked_draft_success_is_published (emptyAssets count) job
      [.inspect, .createDraft] success
    refine ⟨after, by simpa [checked, run, created] using published, ?_⟩
    exact (guarded_draft_only_publishes_verified_assets (emptyAssets count) after job
      [.inspect, .createDraft] true published).2

theorem reconciled_success_requires_all_verified_assets (release : Release count) (job : Job count)
    (success : (reconciled release job).succeeded = true) :
    ∃ assets, (reconciled release job).release = .published assets ∧
      ∀ name, assets.required name = .verified := by
  by_cases initial : job.initialListing = .current
  · cases release with
    | published assets =>
      exact ⟨assets, (reconciled_published_retry_only_reads_confirmed_assets assets job initial).1,
        ((reconciled_published_retry_requires_fresh_confirmation assets job).1 success).2.2.2.2.2⟩
    | draft assets =>
      simpa [reconciled, initial] using
        successful_repair_draft_requires_all_verified_assets assets job [.inspect]
          (by simpa [reconciled, initial] using success)
    | missing =>
      by_cases listed : job.createdListing = .current <;> cases created : job.create <;>
        simp [reconciled, initial, listed, created] at success ⊢
      all_goals
        exact successful_repair_draft_requires_all_verified_assets (emptyAssets count) job
          [.inspect, .createDraft, .inspectAfterCreate] success
  · simp [reconciled, initial] at success

theorem guarded_changed_upload_leaves_draft (before : Assets count) (job : Job count)
    (allAck : ∀ name, job.upload name = .acknowledged) (identified : job.lookupId = true)
    (name : Fin count) (changed : job.changedAfterVerification name = true) :
    run (.draft before) job true =
      ⟨.draft (transfer before job), false, [.inspect, .upload, .lookupId, .inspectDraftAssets]⟩ := by
  have changedAsset : (transfer before job).required name = .changed := by
    simp [transfer, allAck, Upload.apply, uploadedAsset, changed]
  have differs : ∃ file, (transfer before job).required file ≠ .verified := ⟨name, by simp [changedAsset]⟩
  simp [run, continueDraft, allAck, identified, differs]

theorem published_run_preserves_assets (assets : Assets count) (job : Job count) :
    run (.published assets) job = ⟨.published assets, true, [.inspect]⟩ := rfl

private theorem successful_draft_is_published (assets : Assets count) (job : Job count)
    (calls : List Command) (success : (continueDraft assets job calls).succeeded = true) :
    ∃ uploaded, (continueDraft assets job calls).release = .published uploaded := by
  unfold continueDraft at *
  split at success
  · rename_i uploaded
    cases identified : job.lookupId <;> cases replied : job.publish <;>
      simp_all [issuePublication]
  · contradiction

theorem successful_run_is_published (release : Release count) (job : Job count)
    (success : (run release job).succeeded = true) :
    ∃ assets, (run release job).release = .published assets := by
  cases release
  case published assets => exact ⟨assets, rfl⟩
  case draft assets => exact successful_draft_is_published assets job [.inspect] success
  case missing =>
    cases created : job.create
    case rejected => simp [run, created] at success
    case appliedWithoutReply => simp [run, created] at success
    case acknowledged =>
      simpa [run, created] using successful_draft_is_published (emptyAssets count) job
        [.inspect, .createDraft] (by simpa [run, created] using success)

theorem incomplete_upload_leaves_draft (assets : Assets count) (job : Job count)
    (incomplete : ∃ name, job.upload name ≠ .acknowledged) :
    run (.draft assets) job = ⟨.draft (transfer assets job), false, [.inspect, .upload]⟩ := by
  obtain ⟨name, failed⟩ := incomplete
  have missingAck : ¬ ∀ name, job.upload name = .acknowledged := fun all => failed (all name)
  simp [run, continueDraft, missingAck]

private theorem published_draft_uses_uploaded_bytes (before after : Assets count) (job : Job count)
    (calls : List Command) (published : (continueDraft before job calls).release = .published after) :
    (∀ name, after.required name = uploadedAsset (job.changedAfterVerification name)) ∧
      after.extraAsset = before.extraAsset := by
  unfold continueDraft at published
  split at published
  · rename_i allAck
    split at published
    · cases status : job.publish <;> simp [issuePublication, status] at published
      all_goals
        subst after
        simp [transfer, allAck, Upload.apply]
    · contradiction
  · contradiction

theorem published_from_draft_has_verified_assets (before after : Assets count) (job : Job count)
    (stable : ∀ name, job.changedAfterVerification name = false)
    (published : (run (.draft before) job).release = .published after) :
    (∀ name, after.required name = .verified) ∧ after.extraAsset = before.extraAsset := by
  simpa [uploadedAsset, stable] using
    published_draft_uses_uploaded_bytes before after job [.inspect] published

theorem publication_can_include_a_changed_asset (before after : Assets count) (job : Job count)
    (name : Fin count) (changed : job.changedAfterVerification name = true)
    (published : (run (.draft before) job).release = .published after) :
    after.required name = .changed := by
  have uploaded := (published_draft_uses_uploaded_bytes before after job [.inspect] published).1 name
  simpa [uploadedAsset, changed] using uploaded

theorem published_from_missing_has_exact_inventory (assets : Assets count) (job : Job count)
    (published : (run .missing job).release = .published assets) :
    (∀ name, assets.required name = uploadedAsset (job.changedAfterVerification name)) ∧
      assets.extraAsset = false := by
  cases created : job.create
  case rejected => simp [run, created] at published
  case appliedWithoutReply => simp [run, created] at published
  case acknowledged =>
    have after := published_draft_uses_uploaded_bytes (emptyAssets count) assets job
      [.inspect, .createDraft] (by simpa [run, created] using published)
    exact after

theorem publish_reply_lost_then_retry_preserves_assets (assets : Assets count) (job retry : Job count)
    (uploaded : ∀ name, job.upload name = .acknowledged) (identified : job.lookupId = true)
    (lost : job.publish = .appliedWithoutReply) :
    (run (.draft assets) job).succeeded = false ∧
      run (run (.draft assets) job).release retry =
        ⟨.published (transfer assets job), true, [.inspect]⟩ := by
  simp [run, continueDraft, issuePublication, uploaded, identified, lost]

namespace UploadIdentity

/-- Asset upload addresses the release found in the inventory. A later tag
    lookup need not identify that same resource. -/
def transportTarget (selected : Nat) (currentTag : Option Nat) (live : List Nat)
    (lookupTag : Bool := false) : Option Nat :=
  let address := if lookupTag then currentTag else some selected
  address.filter (fun id => live.contains id)

theorem fixed_upload_only_writes_selected_id (selected addressed : Nat)
    (currentTag : Option Nat) (live : List Nat)
    (wrote : transportTarget selected currentTag live = some addressed) :
    addressed = selected := by
  by_cases available : live.contains selected <;>
    simp_all [transportTarget, Option.filter]

theorem reassigned_tag_cannot_substitute_for_missing_release :
    transportTarget 42 (some 99) [99] = none ∧
      transportTarget 42 (some 99) [99] true = some 99 := by decide

structure Row where
  name : String
  assetId : Option Nat
  verified : Bool
  deriving DecidableEq, Repr

def validIds (rows : List Row) : Bool :=
  let ids := rows.filterMap Row.assetId
  ids.length == rows.length && ids.all (fun id => decide (id > 0)) && ids.eraseDups.length == rows.length

def confirmsAssets (required : List String) (rows : List Row) : Bool :=
  validIds rows && required.all fun name =>
    match rows.filter (fun row => row.name == name) with
    | [row] => row.verified
    | _ => false

theorem confirmation_requires_positive_distinct_asset_ids (required : List String) (rows : List Row)
    (confirmed : confirmsAssets required rows = true) :
    let ids := rows.filterMap Row.assetId
    ids.length = rows.length ∧ (∀ id ∈ ids, id > 0) ∧ ids.eraseDups.length = rows.length := by
  simp only [confirmsAssets, Bool.and_eq_true] at confirmed
  have valid := confirmed.1
  simp only [validIds, Bool.and_eq_true, beq_iff_eq, and_assoc] at valid
  exact ⟨valid.1, fun id present => of_decide_eq_true (List.all_eq_true.mp valid.2.1 id present),
    valid.2.2⟩

theorem confirmation_identifies_a_verified_row_for_each_asset (required : List String) (rows : List Row)
    (confirmed : confirmsAssets required rows = true) (name : String) (needed : name ∈ required) :
    ∃ row, rows.filter (fun row => row.name == name) = [row] ∧ row.verified = true := by
  simp only [confirmsAssets, Bool.and_eq_true] at confirmed
  have matched := List.all_eq_true.mp confirmed.2 name needed
  cases selected : rows.filter (fun row => row.name == name) with
  | nil => simp [selected] at matched
  | cons row rest =>
    cases rest with
    | nil => exact ⟨row, rfl, by simpa [selected] using matched⟩
    | cons other tail => simp [selected] at matched

/-- Only nonmatching required assets are selected. A missing asset requires
    no deletion. A present asset is deleted by the ID in the observed row. -/
def replacement (name : String) (rows : List Row) : Option (Option Nat) :=
  if validIds rows then
    match rows.filter (fun row => row.name == name) with
    | [] => some none
    | [row] => if row.verified then none else some row.assetId
    | _ => none
  else none

theorem deletion_is_bound_to_a_nonmatching_listed_asset (name : String) (rows : List Row)
    (assetId : Nat) (plan : replacement name rows = some (some assetId)) :
    ∃ row ∈ rows, row.name = name ∧ row.assetId = some assetId ∧ row.verified = false := by
  by_cases valid : validIds rows
  · cases candidates : rows.filter (fun row => row.name == name) with
    | nil => simp [replacement, valid, candidates] at plan
    | cons first rest =>
      cases rest with
      | nil =>
        by_cases matched : first.verified
        · simp [replacement, valid, candidates, matched] at plan
        · have member : first ∈ rows.filter (fun row => row.name == name) := by simp [candidates]
          have observed := List.mem_filter.mp member
          refine ⟨first, observed.1, by simpa using observed.2, ?_, by simpa using matched⟩
          simpa [replacement, valid, candidates, matched] using plan
      | cons second rest => simp [replacement, valid, candidates] at plan
  · simp [replacement, valid] at plan

inductive ReplacementDecision | keep | upload | replace | stop
  deriving DecidableEq, Repr

private def observedVerified (name : String) (rows : List Row) : Bool :=
  validIds rows && match rows.filter (fun row => row.name == name) with
    | [row] => row.verified
    | _ => false

/-- The plan supplies a candidate ID. The fresh observation must still bind
    that ID to the required name and show a nonmatching asset before deletion. -/
def refreshedReplacement (name : String) (plannedId : Nat) (rows : List Row) :
    ReplacementDecision :=
  match replacement name rows with
  | some (some observedId) => if observedId = plannedId then .replace else .stop
  | some none => .upload
  | none => if observedVerified name rows then .keep else .stop

theorem refreshed_deletion_requires_observed_name_and_id (name : String) (plannedId : Nat)
    (rows : List Row) (decision : refreshedReplacement name plannedId rows = .replace) :
    ∃ row ∈ rows, row.name = name ∧ row.assetId = some plannedId ∧ row.verified = false := by
  cases observed : replacement name rows with
  | none =>
    by_cases verified : observedVerified name rows <;> simp [refreshedReplacement, observed, verified] at decision
  | some candidate =>
    cases candidate with
    | none => simp [refreshedReplacement, observed] at decision
    | some assetId =>
      have same : assetId = plannedId := by
        by_cases equal : assetId = plannedId <;> simp_all [refreshedReplacement]
      exact deletion_is_bound_to_a_nonmatching_listed_asset name rows plannedId (by simpa [same] using observed)

theorem refreshed_replacement_preserves_verified_asset (name : String) (plannedId : Nat)
    (rows : List Row) (row : Row) (valid : validIds rows = true)
    (matchingRows : rows.filter (fun row => row.name == name) = [row]) (verified : row.verified = true) :
    refreshedReplacement name plannedId rows = .keep := by
  simp [refreshedReplacement, replacement, observedVerified, valid, matchingRows, verified]

/-- A failed reply can accompany a successful deletion. Continue from a new
    observation of the draft, without retrying deletion of a still-present asset. -/
def afterDeletion (name : String) (plannedId : Nat) (reply : Reply) (observed : Option (List Row)) :
    ReplacementDecision :=
  if reply = .acknowledged then .upload
  else match observed with
  | none => .stop
  | some rows =>
    match refreshedReplacement name plannedId rows with
    | .upload => .upload
    | .keep => .keep
    | _ => .stop

theorem unconfirmed_deletion_requires_confirmed_absence_before_upload
    (name : String) (plannedId : Nat) (reply : Reply) (unconfirmed : reply ≠ .acknowledged)
    (observed : Option (List Row)) (action : afterDeletion name plannedId reply observed = .upload) :
    ∃ rows, observed = some rows ∧ validIds rows = true ∧
      rows.filter (fun row => row.name == name) = [] := by
  cases observed with
  | none => simp [afterDeletion, unconfirmed] at action
  | some rows =>
    have absent : replacement name rows = some none := by
      cases decision : replacement name rows with
      | none =>
        by_cases verified : observedVerified name rows <;>
          simp [afterDeletion, refreshedReplacement, unconfirmed, decision, verified] at action
      | some candidate =>
        cases candidate with
        | none => rfl
        | some assetId =>
          by_cases same : assetId = plannedId <;>
            simp [afterDeletion, refreshedReplacement, unconfirmed, decision, same] at action
    by_cases valid : validIds rows
    · cases matchingRows : rows.filter (fun row => row.name == name) with
      | nil => exact ⟨rows, rfl, valid, matchingRows⟩
      | cons row rest =>
        cases rest with
        | nil =>
          by_cases verified : row.verified
          · simp [replacement, valid, matchingRows, verified] at absent
          · have noId : row.assetId = none := by
              simpa [replacement, valid, matchingRows, verified] using absent
            have member : row ∈ rows := by
              have filtered : row ∈ rows.filter (fun row => row.name == name) := by simp [matchingRows]
              exact (List.mem_filter.mp filtered).1
            simp [validIds, and_assoc] at valid
            have present := valid.1 row member
            simp [noId] at present
        | cons next others => simp [replacement, valid, matchingRows] at absent
    · simp [replacement, valid] at absent

theorem acknowledged_deletion_allows_upload (name : String) (plannedId : Nat) :
    afterDeletion name plannedId .acknowledged none = .upload := by
  simp [afterDeletion]

end UploadIdentity

namespace TagCommit

def allows (verified : Bool) (expected : Nat) (observed : Option Nat) : Bool :=
  verified && observed == some expected

theorem allows_requires_verified_commit (verified : Bool) (expected : Nat)
    (observed : Option Nat) (allowed : allows verified expected observed = true) :
    verified = true ∧ observed = some expected := by
  simpa [allows] using allowed

end TagCommit

namespace DraftWriteGuard

inductive Mutation | delete | upload | publish
  deriving DecidableEq, Repr

inductive Observation
  | expected | wrongTag | wrongId | alreadyPublished | unavailable | malformed
  | prerelease | missingPrerelease | malformedPrerelease
  deriving DecidableEq, Repr

structure Evidence where
  draft : Observation
  tagCommit : Option Nat

def confirms (commit : Nat) (evidence : Evidence) : Bool :=
  TagCommit.allows (evidence.draft == .expected) commit evidence.tagCommit

/-- Each write needs a fresh observation of both the draft and the commit.
The observations and the write are separate GitHub requests. -/
def approved (commit : Nat) : List Mutation → List Evidence → List Mutation
  | mutation :: remaining, evidence :: observations =>
    if confirms commit evidence then mutation :: approved commit remaining observations else []
  | _, _ => []

theorem approved_writes_stop_at_first_unconfirmed_draft_or_tag (commit : Nat)
    (plan : List Mutation) (observations : List Evidence) :
    approved commit plan observations =
      plan.take (observations.takeWhile (confirms commit)).length := by
  induction plan generalizing observations with
  | nil => simp [approved]
  | cons mutation plan ih =>
    cases observations with
    | nil => simp [approved]
    | cons observed rest =>
      by_cases accepted : confirms commit observed = true <;>
        simp [approved, List.takeWhile, accepted, ih]

theorem refuses_upload_after_delete_if_draft_changed :
    approved 1 [.delete, .upload, .publish]
      [⟨.expected, some 1⟩, ⟨.alreadyPublished, some 1⟩, ⟨.expected, some 1⟩] =
      [.delete] := by decide

theorem refuses_upload_after_delete_if_tag_moved :
    approved 1 [.delete, .upload, .publish]
      [⟨.expected, some 1⟩, ⟨.expected, some 2⟩, ⟨.expected, some 1⟩] =
      [.delete] := by decide

end DraftWriteGuard

namespace PyPISource

structure Asset where
  name : String
  id : Nat
  digest : Option Nat
  uploaded : Bool := true
  deriving DecidableEq, Repr

structure Snapshot where
  id : Nat
  tag : String
  draft : Bool := false
  prerelease : Bool := false
  assets : List Asset
  deriving DecidableEq, Repr

structure Download where
  name : String
  id : Nat
  digest : Nat
  deriving DecidableEq, Repr

def published (tag : String) (current : Snapshot) : Bool :=
  decide (0 < current.id) && current.tag == tag && !current.draft && !current.prerelease

def scopedAssets (needed : List String) (rows : List Asset) : Bool :=
  let ids := rows.map Asset.id
  ids.all (fun id => decide (0 < id)) && ids.eraseDups.length == rows.length &&
    rows.all (fun row => !(row.name == "SHA256SUMS" || row.name.endsWith ".whl") ||
      needed.contains row.name)

def namedAsset (name : String) (rows : List Asset) : Option Asset :=
  match rows.filter (fun row => row.name == name) with
  | [row] => if row.uploaded then some row else none
  | _ => none

def agreesWithDigest (expected : Option Nat) (actual : Nat) : Bool :=
  expected.isNone || expected == some actual

def assetEvidence (name : String) (initial final : List Asset) (files : List Download) : Bool :=
  match namedAsset name initial, namedAsset name final, files.filter (fun file => file.name == name) with
  | some before, some after, [file] =>
    before.id == after.id && file.id == before.id &&
      agreesWithDigest before.digest file.digest && agreesWithDigest after.digest file.digest
  | _, _, _ => false

def authorized (tag : String) (needed : List String) (initial : Snapshot)
    (final : Option Snapshot) (files : List Download) : Bool :=
  match final with
  | none => false
  | some current =>
    published tag initial && published tag current && initial.id == current.id &&
      scopedAssets needed initial.assets && scopedAssets needed current.assets &&
      files.length == needed.length && needed.all (fun name => assetEvidence name initial.assets current.assets files)

def stagingAllowed (sourceVerified : Bool) (checkedOutCommit : Nat)
    (remoteTagCommit expectedManifest : Option Nat) (usedManifest : Nat) : Bool :=
  TagCommit.allows sourceVerified checkedOutCommit remoteTagCommit &&
    agreesWithDigest expectedManifest usedManifest

theorem staging_requires_verified_source_tag_and_manifest (sourceVerified : Bool)
    (checkedOutCommit : Nat) (remoteTagCommit expectedManifest : Option Nat) (usedManifest : Nat)
    (allowed : stagingAllowed sourceVerified checkedOutCommit remoteTagCommit expectedManifest usedManifest = true) :
    sourceVerified = true ∧ remoteTagCommit = some checkedOutCommit ∧
      (expectedManifest = none ∨ expectedManifest = some usedManifest) := by
  simpa [stagingAllowed, TagCommit.allows, agreesWithDigest, and_assoc] using allowed

structure WheelEvidence where
  manifestDigest : Nat
  preparedDigest : Nat
  subjectDigest : Nat
  copiedDigest : Nat

def WheelEvidence.matches (wheel : WheelEvidence) : Bool :=
  wheel.preparedDigest == wheel.manifestDigest && wheel.subjectDigest == wheel.manifestDigest &&
    wheel.copiedDigest == wheel.manifestDigest

theorem staged_wheel_digests_match_manifest (wheels : List WheelEvidence)
    (allowed : wheels.all WheelEvidence.matches = true) (wheel : WheelEvidence)
    (member : wheel ∈ wheels) :
    wheel.preparedDigest = wheel.manifestDigest ∧ wheel.subjectDigest = wheel.manifestDigest ∧
      wheel.copiedDigest = wheel.manifestDigest := by
  simpa [WheelEvidence.matches, and_assoc] using List.all_eq_true.mp allowed wheel member

theorem authorized_source_has_same_published_release (tag : String) (needed : List String)
    (initial final : Snapshot) (files : List Download)
    (allowed : authorized tag needed initial (some final) files = true) :
    published tag initial = true ∧ published tag final = true ∧ initial.id = final.id := by
  simp [authorized, and_assoc] at allowed
  exact ⟨allowed.1, allowed.2.1, allowed.2.2.1⟩

theorem authorized_download_agrees_with_both_snapshots (tag : String) (needed : List String)
    (initial final : Snapshot) (files : List Download) (name : String) (required : name ∈ needed)
    (allowed : authorized tag needed initial (some final) files = true) :
    ∃ before after file, namedAsset name initial.assets = some before ∧
      namedAsset name final.assets = some after ∧ file ∈ files ∧ file.name = name ∧
      before.id = after.id ∧ file.id = before.id ∧
      agreesWithDigest before.digest file.digest = true ∧
      agreesWithDigest after.digest file.digest = true := by
  have evidence : assetEvidence name initial.assets final.assets files = true := by
    simp [authorized, and_assoc, List.all_eq_true] at allowed
    exact allowed.2.2.2.2.2.2 name required
  cases before : namedAsset name initial.assets with
  | none => simp [assetEvidence, before] at evidence
  | some old =>
    cases after : namedAsset name final.assets with
    | none => simp [assetEvidence, before, after] at evidence
    | some current =>
      cases selected : files.filter (fun file => file.name == name) with
      | nil => simp [assetEvidence, before, after, selected] at evidence
      | cons file rest =>
        cases rest with
        | nil =>
          have member : file ∈ files.filter (fun file => file.name == name) := by simp [selected]
          have found := List.mem_filter.mp member
          simp [assetEvidence, before, after, selected, and_assoc] at evidence
          exact ⟨old, current, file, rfl, rfl, found.1, by simpa using found.2, evidence⟩
        | cons extra tail => simp [assetEvidence, before, after, selected] at evidence

end PyPISource

end ReleaseOracle.GitHubReleasePublication
