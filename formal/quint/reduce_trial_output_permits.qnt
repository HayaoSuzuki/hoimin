// A blocking worker shares two one-shot permits with the trial output waiter.
module ReduceTrialOutputPermitsModel {
  const SKIP_LIVE_SAMPLE: bool

  type Worker = Queued | PreReading | CopyRequest | CopyGranted | Copying | Copied
    | PostRequest | PostGranted | PostReading | Ready | Failed | Settled | Joined
  type Waiter = Waiting | Abandoned | Stopped | Accepted
  type Sample = NotSampled | Sampling | Passed | Denied
  type State = { worker: Worker, waiter: Waiter, sample: Sample, expired: bool,
    copyPermitted: bool, copyStarted: bool, copyComplete: bool, postPermitted: bool,
    staged: bool, handedOff: bool, reclaimed: bool, permitAfterStop: bool }
  var s: State

  action init = s' = { worker: Queued, waiter: Waiting, sample: NotSampled, expired: false,
    copyPermitted: false, copyStarted: false, copyComplete: false, postPermitted: false,
    staged: false, handedOff: false, reclaimed: false, permitAfterStop: false }

  val openWait = s.waiter == Waiting and not(s.expired)
  val refused = s.waiter.in(Set(Abandoned, Stopped))

  action beginPreScan = all {
    s.worker == Queued and openWait,
    s' = { ...s, worker: PreReading },
  }

  action finishPreScan(fits: bool): bool = all {
    s.worker == PreReading,
    s' = { ...s, worker: if (fits) CopyRequest else Failed },
  }

  action grantCopy = all {
    s.worker == CopyRequest and openWait,
    s' = { ...s, worker: CopyGranted, copyPermitted: true },
  }

  action beginCopy = all {
    s.worker == CopyGranted and openWait,
    s' = { ...s, worker: Copying, staged: true, copyStarted: true },
  }

  action finishCopy = all {
    s.worker == Copying,
    s' = { ...s, worker: Copied, copyComplete: true },
  }

  action failCopy = all {
    s.worker == Copying,
    s' = { ...s, worker: Failed },
  }

  action requestPostCheck = all {
    s.worker == Copied and openWait,
    s' = { ...s, worker: PostRequest },
  }

  action beginLiveSample = all {
    s.worker == PostRequest and s.sample == NotSampled and s.waiter == Waiting,
    s' = { ...s, sample: Sampling },
  }

  // The monitor may finish an admitted read after the request was abandoned.
  action finishLiveSample(fits: bool): bool = all {
    s.sample == Sampling,
    s' = { ...s, sample: if (fits) Passed else Denied },
  }

  action grantPostCheck(ignoreStop: bool): bool = all {
    s.worker == PostRequest and (s.sample == Passed or SKIP_LIVE_SAMPLE),
    openWait or ignoreStop,
    s' = { ...s, worker: PostGranted, postPermitted: true, permitAfterStop: not(openWait) },
  }

  action beginPostScan = all {
    s.worker == PostGranted and openWait,
    s' = { ...s, worker: PostReading },
  }

  action finishPostScan(fits: bool): bool = all {
    s.worker == PostReading,
    s' = { ...s, worker: if (fits) Ready else Failed },
  }

  action accept = all {
    s.worker == Ready and openWait,
    s' = { ...s, waiter: Accepted, handedOff: true, staged: false },
  }

  action stop(waiter: Waiter): bool = all {
    s.waiter == Waiting,
    s' = { ...s, waiter: waiter },
  }

  action expire = all {
    s.waiter == Waiting and not(s.expired),
    s' = { ...s, expired: true },
  }

  action settle = all {
    (refused and s.worker.in(Set(Queued, CopyRequest, CopyGranted, Copied, PostRequest, PostGranted, Ready, Failed)))
      or (s.expired and s.worker.in(Set(Queued, CopyGranted, Copied, PostGranted))),
    // Refusal discards worker-owned staging. A ready receipt requires a separate discard.
    s' = { ...s, worker: Settled, staged: s.worker == Ready and s.staged },
  }

  // Even when the worker already discarded its file, the runner retains its task.
  action join = all {
    refused and s.worker == Settled,
    s' = { ...s, worker: Joined, staged: false },
  }

  action reclaim = all {
    s.worker == Joined and s.sample != Sampling and not(s.reclaimed),
    s' = { ...s, reclaimed: true },
  }

  action step = any {
    beginPreScan, finishPreScan(true), finishPreScan(false), grantCopy, beginCopy,
    finishCopy, failCopy, requestPostCheck, beginLiveSample, finishLiveSample(true), finishLiveSample(false),
    grantPostCheck(false), beginPostScan, finishPostScan(true), finishPostScan(false), accept,
    stop(Abandoned), stop(Stopped), expire, settle, join, reclaim,
  }

  action advanceClean = match s.worker {
    | Queued => beginPreScan
    | PreReading => finishPreScan(true)
    | CopyRequest => grantCopy
    | CopyGranted => beginCopy
    | Copying => finishCopy
    | Copied => requestPostCheck
    | PostRequest => if (s.sample == NotSampled) beginLiveSample
      else if (s.sample == Sampling) finishLiveSample(true)
      else grantPostCheck(false)
    | PostGranted => beginPostScan
    | PostReading => finishPostScan(true)
    | Ready => if (s.handedOff) s' = s else accept
    | _ => s' = s
  }

  action finishStopped = if (s.worker == Settled) join
    else if (s.worker == Joined) (if (s.reclaimed) s' = s else reclaim)
    else settle

  action acceptedStep = advanceClean

  action droppedBeforeCopyStep =
    if (s.waiter != Waiting) finishStopped
    else if (s.worker == CopyRequest) stop(Abandoned)
    else advanceClean

  action stoppedDuringSample(atDeadline: bool, ignoreStop: bool): bool =
    if (s.waiter == Waiting and s.sample == NotSampled) advanceClean
    else if (atDeadline and not(s.expired)) expire
    else if (not(atDeadline) and s.waiter == Waiting) stop(Abandoned)
    else if (not(atDeadline) and not(ignoreStop) and s.sample == Sampling
        and s.worker == PostRequest) settle
    else if (s.sample == Sampling) finishLiveSample(true)
    else if (ignoreStop) grantPostCheck(true)
    else if (s.waiter == Waiting) stop(Stopped)
    else finishStopped

  action droppedDuringSampleStep = stoppedDuringSample(false, false)
  action deadlineDuringSampleStep = stoppedDuringSample(true, false)
  action permitsAfterDropStep = stoppedDuringSample(false, true)

  val Safety = all {
    not(s.permitAfterStop),
    s.copyStarted implies s.copyPermitted,
    s.copyComplete implies s.copyStarted,
    s.postPermitted implies (s.copyComplete and s.sample == Passed),
    s.handedOff implies (s.worker == Ready and s.waiter == Accepted and s.postPermitted and not(s.staged)),
    s.reclaimed implies (refused and s.worker == Joined and s.sample != Sampling and not(s.staged)),
  }
}

module ReduceTrialOutputPermits {
  import ReduceTrialOutputPermitsModel(SKIP_LIVE_SAMPLE = false).*
}

module ReduceTrialOutputSkipsLiveSample {
  import ReduceTrialOutputPermitsModel(SKIP_LIVE_SAMPLE = true).*
}
