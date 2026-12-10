/- The publishing job starts after local asset verification for one reserved
tag. Uploads read the local paths later. Jobs for that tag run serially and
the modeled remote release has no other writer. -/
namespace HoiminOracle.GitHubReleasePublication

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
  | confirmPublication | inspectPublishedAssets | planDraftUpload
  deriving DecidableEq, Repr

inductive PublishedListing | current | unavailable | mismatching
  deriving DecidableEq, Repr

inductive DraftListing | current | unavailable | malformed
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
  publishedListing : PublishedListing := .current
  preflightListing : DraftListing := .current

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

private def issuePublication (assets : Assets count) (job : Job count) (calls : List Command)
    (confirmPublished : Bool) : Result count :=
  let calls := calls ++ [.publish]
  match job.publish with
  | .rejected =>
    ⟨.draft assets, false, if confirmPublished then calls ++ [.confirmPublication] else calls⟩
  | .appliedWithoutReply =>
    if confirmPublished then
      let calls := calls ++ [.confirmPublication]
      if job.publishStatusAvailable then verifyPublished assets job calls
      else ⟨.published assets, false, calls⟩
    else ⟨.published assets, false, calls⟩
  | .acknowledged => ⟨.published assets, true, calls⟩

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

private def repairDraft (assets : Assets count) (job : Job count) (calls : List Command) : Result count :=
  let calls := calls ++ [.lookupId]
  if job.lookupId then
    let calls := calls ++ [.planDraftUpload]
    if job.preflightListing != .current then ⟨.draft assets, false, calls⟩
    else if ∀ name, assets.required name = .verified then issuePublication assets job calls true
    else
      let updated := repairTransfer assets job
      let calls := calls ++ [.upload, .inspectDraftAssets]
      if job.assetListingAvailable ∧ ∀ name, updated.required name = .verified then
        issuePublication updated job calls true
      else ⟨.draft updated, false, calls⟩
  else ⟨.draft assets, false, calls⟩

def reconciled (release : Release count) (job : Job count) : Result count :=
  match release with
  | .published _ => checked release job
  | .draft assets => repairDraft assets job [.inspect]
  | .missing =>
    match job.create with
    | .rejected => ⟨.missing, false, [.inspect, .createDraft]⟩
    | .appliedWithoutReply => ⟨.draft (emptyAssets count), false, [.inspect, .createDraft]⟩
    | .acknowledged => repairDraft (emptyAssets count) job [.inspect, .createDraft]

theorem repair_keeps_verified_asset (assets : Assets count) (job : Job count) (name : Fin count)
    (verified : assets.required name = .verified) :
    (repairTransfer assets job).required name = .verified := by
  simp [repairTransfer, verified]

theorem unavailable_preflight_blocks_mutation (assets : Assets count) (job : Job count)
    (identified : job.lookupId = true) (unavailable : job.preflightListing ≠ .current) :
    reconciled (.draft assets) job = ⟨.draft assets, false, [.inspect, .lookupId, .planDraftUpload]⟩ := by
  simp [reconciled, repairDraft, identified, unavailable]

theorem complete_draft_omits_upload (assets : Assets count) (job : Job count)
    (identified : job.lookupId = true) (listed : job.preflightListing = .current)
    (complete : ∀ name, assets.required name = .verified) :
    reconciled (.draft assets) job =
      issuePublication assets job [.inspect, .lookupId, .planDraftUpload] true := by
  simp [reconciled, repairDraft, identified, listed, complete]

theorem stored_upload_can_publish_after_lost_reply (assets : Assets count) (job : Job count)
    (identified : job.lookupId = true) (listed : job.preflightListing = .current)
    (pending : ¬ ∀ name, assets.required name = .verified)
    (observed : job.assetListingAvailable = true)
    (complete : ∀ name, (repairTransfer assets job).required name = .verified)
    (published : job.publish = .acknowledged) :
    (reconciled (.draft assets) job).succeeded = true := by
  simp [reconciled, repairDraft, identified, listed, pending, observed, complete, issuePublication, published]

private theorem successful_issue_is_published (assets : Assets count) (job : Job count)
    (calls : List Command) (success : (issuePublication assets job calls true).succeeded = true) :
    (issuePublication assets job calls true).release = .published assets := by
  cases response : job.publish <;> cases visible : job.publishStatusAvailable <;>
    simp_all [issuePublication, verifyPublished]

private theorem successful_repair_draft_requires_all_verified_assets (assets : Assets count)
    (job : Job count) (calls : List Command) (success : (repairDraft assets job calls).succeeded = true) :
    ∃ after, (repairDraft assets job calls).release = .published after ∧
      ∀ name, after.required name = .verified := by
  by_cases identified : job.lookupId = true
  · by_cases listed : job.preflightListing = .current
    · by_cases complete : ∀ name, assets.required name = .verified
      · have issued : (issuePublication assets job (calls ++ [.lookupId, .planDraftUpload]) true).succeeded = true := by
          simpa [repairDraft, identified, listed, complete, List.append_assoc] using success
        refine ⟨assets, ?_, complete⟩
        simpa [repairDraft, identified, listed, complete, List.append_assoc] using
          successful_issue_is_published assets job _ issued
      · by_cases observed : job.assetListingAvailable = true ∧
            ∀ name, (repairTransfer assets job).required name = .verified
        · have issued : (issuePublication (repairTransfer assets job) job
              (calls ++ [.lookupId, .planDraftUpload, .upload, .inspectDraftAssets]) true).succeeded = true := by
            simpa [repairDraft, identified, listed, complete, observed.1, observed.2, List.append_assoc] using success
          refine ⟨repairTransfer assets job, ?_, observed.2⟩
          simpa [repairDraft, identified, listed, complete, observed.1, observed.2, List.append_assoc] using
            successful_issue_is_published (repairTransfer assets job) job _ issued
        · simp [repairDraft, identified, listed, complete, observed] at success
    · simp [repairDraft, identified, listed] at success
  · simp [repairDraft, identified] at success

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
    (issuePublication assets job calls true).release.assetAt name = assets.required name := by
  cases response : job.publish <;> cases visible : job.publishStatusAvailable <;>
    simp [issuePublication, response, visible, verifyPublished, Release.assetAt]

theorem reconciled_preserves_verified_assets (release : Release count) (job : Job count) (name : Fin count)
    (verified : release.assetAt name = .verified) :
    (reconciled release job).release.assetAt name = .verified := by
  cases release with
  | missing => simp [Release.assetAt] at verified
  | published assets =>
    change (checked (.published assets) job).release.assetAt name = .verified
    rw [(retry_of_published_release_only_reads assets job).1]
    exact verified
  | draft assets =>
    change assets.required name = .verified at verified
    have repaired := repair_keeps_verified_asset assets job name verified
    by_cases identified : job.lookupId = true <;> by_cases listed : job.preflightListing = .current <;>
      by_cases complete : ∀ file, assets.required file = .verified <;>
      by_cases observed : job.assetListingAvailable = true ∧
          ∀ file, (repairTransfer assets job).required file = .verified <;>
      simp [reconciled, repairDraft, identified, listed, complete, observed,
        issue_publication_preserves_asset] <;>
      simp [Release.assetAt, verified, repaired]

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
      job.publishStatusAvailable = true ∧ job.publishedListing = .current := by
  cases visible : job.publishStatusAvailable <;>
    simp [checked, run, continueDraft, uploaded, identified, draftListing, matching, issuePublication,
      lost, visible, verifyPublished]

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
  simp only [if_true, true_and] at published
  split at published
  · split at published
    · split at published
      · contradiction
      · rename_i matching
        cases response : job.publish <;> cases confirmPublished <;>
          cases available : job.publishStatusAvailable <;>
          simp [issuePublication, response, available, verifyPublished] at published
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
  simp only [if_true, true_and] at *
  split at success
  · split at success
    · split at success
      · contradiction
      · cases response : job.publish <;> cases available : job.publishStatusAvailable <;>
          simp_all [issuePublication, verifyPublished]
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
  cases release with
  | published assets => exact checked_success_requires_all_verified_assets (.published assets) job success
  | draft assets => exact successful_repair_draft_requires_all_verified_assets assets job [.inspect] success
  | missing =>
    cases created : job.create <;> simp [reconciled, created] at success
    simpa [reconciled, created] using
      successful_repair_draft_requires_all_verified_assets (emptyAssets count) job [.inspect, .createDraft] success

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

end HoiminOracle.GitHubReleasePublication
