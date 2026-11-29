module ReduceInputStop {
  type Worker = Idle | Reading | Valid | Invalid
  type Session = Waiting | Accepted | InputError | Deadline | Interrupted
  type State = { worker: Worker, session: Session, now: int, deadline: int,
    signal: bool, output: bool }

  var s: State

  action init = s' = { worker: Idle, session: Waiting, now: 0, deadline: 10,
    signal: false, output: false }

  action beginReading = all {
    s.worker == Idle,
    s.session == Waiting,
    s' = { ...s, worker: Reading },
  }

  action finishReading(valid: bool): bool = all {
    s.worker == Reading,
    s' = { ...s, worker: if (valid) Valid else Invalid },
  }

  pure def decision(worker: Worker, at: int, deadline: int, signal: bool): Session =
    if (at >= deadline) Deadline
    else if (signal) Interrupted
    else if (worker == Valid) Accepted
    else if (worker == Invalid) InputError
    else Waiting

  action observe(at: int, signal: bool, waitForReader: bool): bool = all {
    s.session == Waiting,
    s.now <= at,
    val session = if (waitForReader and s.worker == Reading) Waiting
      else decision(s.worker, at, s.deadline, signal)
    s' = { ...s, now: at, signal: signal, session: session },
  }

  action createOutput = all {
    s.session == Accepted,
    not(s.output),
    s' = { ...s, output: true },
  }

  action step = any {
    beginReading, finishReading(true), finishReading(false), createOutput,
    observe(3, false, false), observe(3, true, false), observe(10, false, false),
    observe(10, true, false), observe(11, false, false),
  }

  action heldReader(at: int, signal: bool, waitForReader: bool): bool =
    if (s.worker == Idle) beginReading
    else if (s.session == Waiting) observe(at, signal, waitForReader)
    else if (s.worker == Reading) finishReading(true)
    else s' = s

  action deadlineWhileReadingStep = heldReader(10, false, false)
  action interruptWhileReadingStep = heldReader(3, true, false)
  action waitForReaderStep = heldReader(10, false, true)

  action resultAt(at: int, signal: bool, valid: bool): bool =
    if (s.worker == Idle) beginReading
    else if (s.worker == Reading) finishReading(valid)
    else if (s.session == Waiting) observe(at, signal, false)
    else if (s.session == Accepted and not(s.output)) createOutput
    else s' = s

  action acceptedStep = resultAt(3, false, true)
  action invalidStep = resultAt(3, false, false)
  action deadlineWinsStep = resultAt(10, true, true)
  action interruptWinsStep = resultAt(3, true, false)

  val Safety = all {
    s.session != Deadline implies s.now < s.deadline,
    s.signal implies s.session.in(Set(Deadline, Interrupted)),
    s.session == Accepted implies s.worker == Valid,
    s.session == InputError implies s.worker == Invalid,
    s.output implies s.session == Accepted,
  }
}
