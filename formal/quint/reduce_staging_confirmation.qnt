// Staging that did not hand an artifact to the publisher.
module ReduceStagingConfirmationModel {
  const CLEARS_LOST_WORKER: bool

  type Work = Staging | Settling | Confirmed | Unresolved
  // A clean receipt confirms failed staging or its settlement left no work behind.
  type Outcome = Pending | CleanReceipt | DiscardFailed | JoinFailed
  type State = { work: Work, outcome: Outcome, consumed: bool, timedOut: bool,
    retriedFailure: bool, reported: bool, reclaimed: bool }
  var s: State

  action init = s' = { work: Staging, outcome: Pending, consumed: false,
    timedOut: false, retriedFailure: false, reported: false, reclaimed: false }

  action cancelWait = all {
    s.work == Staging,
    s' = { ...s, work: Settling },
  }

  action complete(outcome: Outcome): bool = all {
    s.outcome == Pending and s.work.in(Set(Staging, Settling)),
    s' = { ...s, outcome: outcome },
  }

  action timeout = all {
    s.work == Settling and s.outcome == Pending and not(s.timedOut),
    s' = { ...s, timedOut: true },
  }

  action consume(keepsHandle: bool): bool = all {
    s.work.in(Set(Staging, Settling)) and s.outcome != Pending and not(s.consumed),
    val confirmed = s.outcome == CleanReceipt
      or (CLEARS_LOST_WORKER and s.work == Staging and s.outcome == JoinFailed)
    val retained = keepsHandle and s.work == Settling and s.outcome == JoinFailed
    s' = { ...s, consumed: true,
      work: if (confirmed) Confirmed else if (retained) Settling else Unresolved },
  }

  action retryFailure = all {
    s.work == Unresolved and not(s.retriedFailure),
    s' = { ...s, retriedFailure: true },
  }

  action report = all {
    s.work == Confirmed and not(s.reported),
    s' = { ...s, reported: true },
  }

  action reclaim = all {
    s.work == Confirmed and not(s.reclaimed),
    s' = { ...s, reclaimed: true },
  }

  action step = any {
    cancelWait, complete(CleanReceipt), complete(DiscardFailed), complete(JoinFailed),
    timeout, consume(false), retryFailure, report, reclaim,
  }

  action attachedFailure(outcome: Outcome): bool =
    if (s.outcome == Pending) complete(outcome)
    else if (s.work == Staging) consume(false)
    else if (not(s.retriedFailure)) retryFailure
    else s' = s

  action workerPanicStep = attachedFailure(JoinFailed)
  action discardFailedStep = attachedFailure(DiscardFailed)

  action settledFailure(keepsHandle: bool): bool =
    if (s.work == Staging) cancelWait
    else if (s.outcome == Pending) complete(JoinFailed)
    else if (s.work == Settling) consume(keepsHandle)
    else if (not(s.retriedFailure)) retryFailure
    else s' = s

  action settlementPanicStep = settledFailure(false)
  action keepsConsumedHandleStep = settledFailure(true)

  action timeoutThenJoinStep =
    if (s.work == Staging) cancelWait
    else if (not(s.timedOut)) timeout
    else if (s.outcome == Pending) complete(CleanReceipt)
    else if (s.work == Settling) consume(false)
    else if (not(s.reclaimed)) reclaim
    else if (not(s.reported)) report
    else s' = s

  val Safety = all {
    s.consumed implies s.work.in(Set(Confirmed, Unresolved)),
    s.consumed and s.outcome.in(Set(DiscardFailed, JoinFailed)) implies s.work == Unresolved,
    s.reported or s.reclaimed implies (s.outcome == CleanReceipt and s.consumed),
    s.retriedFailure implies s.work == Unresolved,
  }
}

module ReduceStagingConfirmation {
  import ReduceStagingConfirmationModel(CLEARS_LOST_WORKER = false).*
}

module ReduceStagingClearsLostWorker {
  import ReduceStagingConfirmationModel(CLEARS_LOST_WORKER = true).*
}
