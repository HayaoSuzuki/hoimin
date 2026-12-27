// Given an immutable batch and a sequence of observer events, check
// delivery, the exit status and retained diagnostics. No registry state
// or scheduler is needed to exercise these finite cases.
module environment_disposal_report {
  // A prepared diagnostic is still pending. Dispatch freezes the batch.
  // Zero denotes no attempt or no acknowledgement. IDs 1 and 2 are distinct.
  type Batch = {held: bool, effect: int, writes: int}
  pure def send(b: Batch, id: int, retryLost: bool): Batch =
    if (b.held and (b.effect == 0 or retryLost))
      {held: true, effect: id, writes: b.writes + 1}
    else b
  pure def settle(b: Batch, ack: int, acceptAny: bool): Batch =
    if (b.effect != 0 and (b.effect == ack or acceptAny)) b.with("held", false)
    else b
  pure def deliverySafe(retryLost: bool, acceptAny: bool): bool =
    Set(true, false).forall(p => Set(1, 2).forall(id => Set(0, 1, 2).forall(ack => {
      val start = {held: p, effect: 0, writes: 0}
      val sent = send(settle(start, ack, acceptAny), id, retryLost)
      val endState = send(settle(sent, ack, acceptAny), 2, retryLost)
      all {
        endState.writes == (if (p) 1 else 0),
        endState.held == (p and id != ack),
        endState.effect == sent.effect
      }
    })))
  pure def routes(pending: bool, receipt: bool, delivered: bool): (bool, bool, bool) = {
    val id = if (receipt) 1 else 2
    val sent = send({held: pending, effect: 0, writes: 0}, id, false)
    val done = settle(sent, if (delivered) id else 0, false)
    (done.effect == 1 and not(done.held), done.effect == 2 and not(done.held), done.held)
  }

  pure def uniqueReason(duplicate: bool): bool =
    Set(true, false).forall(a => Set(true, false).forall(b =>
      (if (a) 1 else 0) + (if (b and (not(a) or duplicate)) 1 else 0)
        == (if (a or b) 1 else 0)))
  // Observe cancellation, admission closure, one disposal batch, and
  // archive settlement. A clock stop alone cannot cancel a finished run.
  type Notice = Interrupt | Cleaning | DestroyError | Write | Ack | NoReply
              | ArchiveError | ArchiveCutoff | ArchiveCancel | CloseError
  type Result = {stopped: bool, closed: bool, failed: bool, timed: bool,
                 batch: Batch, errors: int}
  pure val emptyResult = {stopped: false, closed: false, failed: false, timed: false,
    batch: {held: false, effect: 0, writes: 0}, errors: 0}
  pure def record(x: Result, e: Notice): Result = match e {
    | Interrupt => x.with("stopped", x.stopped or not(x.closed))
    | Cleaning => x.with("closed", true)
    | DestroyError => x.with("failed", true).with("batch", x.batch.with("held", true))
    | Write => x.with("batch", send(x.batch, 1, false))
    | Ack => x.with("batch", settle(x.batch, 1, false))
    | NoReply => x
    | ArchiveError => x.with("failed", true)
    | ArchiveCutoff => x.with("timed", true)
    | ArchiveCancel => x.with("stopped", true)
    | CloseError => x.with("failed", true).with("errors", x.errors + 1)
  }
  pure def resolve(es: List[Notice]): Result = es.foldl(emptyResult, record)
  pure def status(x: Result): int =
    if (x.stopped) 130 else if (x.failed) 2 else if (x.timed) 4 else 0
  pure def exitSafe(erase: bool): bool =
    Set(Ack, NoReply).forall(reply => Set([], [ArchiveError], [ArchiveCutoff], [ArchiveCancel]).forall(save =>
      Set([], [CloseError]).forall(extra => {
        val prefix = [Interrupt, Cleaning, DestroyError, Write]
        val suffix = [reply, Write]
        val orders = Set(prefix.concat(suffix).concat(save).concat(extra),
          prefix.concat(save).concat(extra).concat(suffix),
          prefix.concat(extra).concat(suffix).concat(save))
        orders.forall(order => {
          val x = resolve(order)
          all {
            status(if (erase and x.batch.held) x.with("stopped", false) else x) == 130,
            x.batch.writes == 1, x.batch.held == (reply == NoReply),
            x.errors == extra.length()
          }
        })
      })))
  pure def projectionSafe(erase: bool, suppress: bool): bool =
    Set(true, false).forall(cleaned => Set(true, false).forall(outer => {
      val x = resolve([Interrupt, Cleaning, DestroyError, Write, NoReply])
      val deferred = outer and not(suppress and cleaned)
      val error = x.batch.held and not(erase and status(x) == 130)
      status(x) == 130 and error and deferred == outer
    }))
  type Boundary = Delivered | Body | Newline | Flush | Barrier | CleanupError | Abandoned
  pure def handoff(x: Result, b: Boundary, erase: bool): Result =
    if (b == Delivered) x
    else record(if (erase) x.with("stopped", false) else x, CloseError)
  pure def handoffSafe(erase: bool): bool =
    Set([Interrupt, Cleaning], [Cleaning, Interrupt], [Cleaning]).forall(events =>
      Set(Delivered, Body, Newline, Flush, Barrier, CleanupError, Abandoned).forall(b =>
        Set([], [ArchiveError], [ArchiveCancel], [ArchiveCutoff]).forall(save => {
          val x = resolve(events)
          val y = save.foldl(handoff(x, b, erase), record)
          all {
            (status(y) == 130) iff (events[0] == Interrupt or save == [ArchiveCancel]),
            y.errors == (if (b == Delivered) 0 else 1),
            (not(y.stopped) and b != Delivered) implies status(y) == 2
          }
        })))
  // Request ownership is consumed even when removal fails or is deferred.
  type Visit = Skip | Safe | Unsafe
  pure def visitsSafe(retry: bool): bool =
    Set(Skip, Safe, Unsafe).forall(inner => Set(Safe, Unsafe).forall(outer => {
      val n = (if (inner == Safe) 1 else 0)
        + (if ((retry or inner == Skip) and outer == Safe) 1 else 0)
      all {
        n <= 1, (n == 1) iff (inner == Safe or (inner == Skip and outer == Safe))
      }
    }))
  pure def refreshSafe(overwrite: bool): bool =
    Set([], [Interrupt], [DestroyError]).forall(machine =>
      Set([], [ArchiveError], [ArchiveCutoff], [ArchiveCancel]).forall(archive =>
        Set([], [CloseError], [DestroyError, Write, Ack], [DestroyError, Write, NoReply]).forall(more => {
          val m = resolve(machine)
          val extras = archive.concat(more)
          val x = resolve(extras)
          val combined = if (overwrite) m else
            x.with("failed", x.failed or m.failed).with("stopped", x.stopped or m.stopped)
          val expected = resolve(machine.concat(extras))
          all { status(combined) == status(expected), combined.errors == expected.errors }
        })))
}
