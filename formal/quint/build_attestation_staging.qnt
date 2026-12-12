// The private staging directory contains one wheel and attestation per platform.
// Copying it to dist and reporting a successful preparation are separate steps.
module BuildAttestationStaging {
  type Phase = Initial | Validating | Claiming | Copying | Discarding | Cleaning |
    PreparingOutputs | AwaitingUpload | ReadyForIndex | Failed
  type Target = Absent | Foreign | Owned
  type Contents = Unvisited | Missing | Prefix | Complete
  type Transfer = Copied | FailedBeforeWrite | FailedWithPrefix | FailedAfterBytes
  type UploadReply = Accepted | Refused | StoredWithoutReply
  type Failure = NoFailure | AlreadyExists | ValidationFailed | ClaimFailed |
    CopyFailed | DiscardFailed | CleanupFailed | OutputFailed | ArtifactConflict | UploadFailed
  type State = { phase: Phase, target: Target, verified: Set[int], entries: int -> Contents,
    copyFault: bool, stageOK: bool, outputsOK: bool, stored: bool, rerun: bool, failure: Failure }

  var s: State

  pure val wheels = 1.to(3)
  pure val files = 1.to(6)
  pure val initial: State = { phase: Initial, target: Absent, verified: Set(),
    entries: files.mapBy(_ => Unvisited), copyFault: false, stageOK: false,
    outputsOK: false, stored: false, rerun: false, failure: NoFailure }

  action init = s' = initial

  action start = all {
    s.phase.in(Set(Initial, Failed)),
    s' = if (s.target == Absent) { ...initial, phase: Validating }
      else { ...s, phase: Failed, failure: AlreadyExists },
  }

  // Stored refers to the name selected for the current run and attempt.
  // A rerun selects a new name even when the workflow run ID stays the same.
  action retryWithName(reusesName: bool): bool = all {
    s.phase == Failed,
    s' = { ...initial, phase: Validating, rerun: true, stored: reusesName and s.stored },
  }
  action retryJob = retryWithName(false)

  action contend = all {
    s.phase.in(Set(Initial, Validating, Claiming)) and s.target == Absent,
    s' = { ...s, target: Foreign },
  }

  action verifyWheel(wheel: int, authorized: bool): bool = all {
    s.phase == Validating and wheels.contains(wheel) and not(s.verified.contains(wheel)),
    val verified = s.verified.union(Set(wheel))
    s' = if (authorized) { ...s, verified: verified,
      phase: if (verified == wheels) Claiming else Validating }
      else { ...s, phase: Cleaning, failure: ValidationFailed },
  }

  action claim(created: bool): bool = all {
    s.phase == Claiming,
    s' = if (s.target == Absent and created) { ...s, target: Owned, phase: Copying }
      else { ...s, phase: Cleaning, failure: ClaimFailed },
  }

  pure def contents(result: Transfer): Contents = match result {
    | Copied => Complete
    | FailedBeforeWrite => Missing
    | FailedWithPrefix => Prefix
    | FailedAfterBytes => Complete
  }

  action copy(file: int, result: Transfer): bool = all {
    s.phase == Copying and s.entries.get(file) == Unvisited,
    s' = { ...s, entries: s.entries.put(file, contents(result)),
      copyFault: s.copyFault or result != Copied },
  }

  val fullBytes = files.forall(file => s.entries.get(file) == Complete)
  val unvisited = files.filter(file => s.entries.get(file) == Unvisited)
  val indexEligible = s.phase == ReadyForIndex

  action finishCopy(draftVerified: bool): bool = all {
    s.phase == Copying and unvisited == Set(),
    val failed = s.copyFault or not(draftVerified)
    s' = { ...s, phase: if (failed) Discarding else Cleaning, copyFault: failed },
  }

  action interruptCopy = all {
    s.phase == Copying,
    s' = { ...s, phase: Discarding, copyFault: true },
  }

  action discard(succeeded: bool): bool = all {
    s.phase == Discarding,
    s' = if (succeeded) { ...s, phase: Cleaning, target: Absent,
        entries: initial.entries, failure: CopyFailed }
      else { ...s, phase: Cleaning, failure: DiscardFailed },
  }

  action cleanup(succeeded: bool): bool = all {
    s.phase == Cleaning,
    s' = if (not(succeeded)) { ...s, phase: Failed, failure: CleanupFailed }
      else if (s.failure != NoFailure) { ...s, phase: Failed }
      else { ...s, phase: PreparingOutputs, stageOK: true },
  }

  action writeOutputs(succeeded: bool): bool = all {
    s.phase == PreparingOutputs,
    s' = if (succeeded) { ...s, phase: AwaitingUpload, outputsOK: true }
      else { ...s, phase: Failed, failure: OutputFailed },
  }

  action upload(reply: UploadReply): bool = all {
    s.phase == AwaitingUpload,
    s' = if (s.stored) { ...s, phase: Failed, failure: ArtifactConflict }
      else if (reply == Accepted) { ...s, phase: ReadyForIndex, stored: true }
      else { ...s, phase: Failed, failure: UploadFailed, stored: reply == StoredWithoutReply },
  }

  action step = any {
    all { s.phase == Initial, start },
    all { s.phase == Failed and s.failure == CopyFailed and s.target == Absent, start },
    retryJob,
    contend,
    interruptCopy,
    {
      nondet succeeded = Bool.oneOf()
      any { claim(succeeded), finishCopy(succeeded),
        discard(succeeded), cleanup(succeeded), writeOutputs(succeeded) }
    },
    {
      nondet wheel = wheels.oneOf()
      nondet succeeded = Bool.oneOf()
      verifyWheel(wheel, succeeded)
    },
    {
      nondet file = files.oneOf()
      nondet result = Set(Copied, FailedBeforeWrite, FailedWithPrefix, FailedAfterBytes).oneOf()
      copy(file, result)
    },
    {
      nondet reply = Set(Accepted, Refused, StoredWithoutReply).oneOf()
      upload(reply)
    },
  }

  action copyScenario(first: Transfer, draftVerified: bool, cleanOK: bool, reply: UploadReply): bool =
    match s.phase {
      | Initial => start
      | Validating => verifyWheel(s.verified.size() + 1, true)
      | Claiming => claim(true)
      | Copying =>
        if (unvisited == Set()) finishCopy(draftVerified)
        else {
          val file = files.size() - unvisited.size() + 1
          copy(file, if (file == 1) first else Copied)
        }
      | Discarding => discard(true)
      | Cleaning => cleanup(cleanOK)
      | PreparingOutputs => writeOutputs(true)
      | _ => upload(reply)
    }

  action partialCopyStep = copyScenario(FailedWithPrefix, true, true, Accepted)
  action draftVerificationFailureStep = copyScenario(Copied, false, true, Accepted)
  action lostArtifactReplyStep = copyScenario(Copied, true, true, StoredWithoutReply)
  action completedPreparationStep = copyScenario(Copied, true, true, Accepted)
  action rerunAfterLostArtifactReplyStep =
    if (s.phase == Failed and s.failure == UploadFailed and s.stored) retryJob
    else if (s.rerun) completedPreparationStep else lostArtifactReplyStep

  action trustsCopiedBytesStep =
    if (s.phase == Discarding and fullBytes)
      s' = { ...s, phase: ReadyForIndex, failure: NoFailure, stored: true }
    else draftVerificationFailureStep

  val Safety = all {
    s.verified.subseteq(wheels),
    (s.target == Owned) implies s.verified == wheels,
    (s.target != Owned) implies unvisited == files,
    (s.failure == CopyFailed) implies s.target == Absent,
    (s.failure == DiscardFailed) implies s.target == Owned and s.copyFault,
    s.stageOK implies (s.target == Owned and fullBytes and not(s.copyFault)),
    (s.rerun and not(s.outputsOK)) implies not(s.stored),
    s.outputsOK implies s.stageOK,
    indexEligible implies (s.outputsOK and s.stored and s.failure == NoFailure),
    (s.failure == ArtifactConflict) implies (s.outputsOK and s.stored),
    (s.phase == Failed) implies s.failure != NoFailure,
    (s.failure != NoFailure) implies s.phase.in(Set(Cleaning, Failed)),
  }
}
