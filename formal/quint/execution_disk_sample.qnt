module ExecutionDiskSample {
  type Site = BeforeDispatch | AfterProcess
  type Reading = Held | Healthy | Denied
  type Signal = NoSignal | Received | Failed
  type Result = Waiting | Admitted | DiskStop | Cancelled | Deadline | Interrupt | SignalFailure
  type Input = { site: Site, reading: Reading, cancel: bool, expired: bool, signal: Signal }
  type State = { input: Input, submitted: bool, observed: bool, result: Result, processRetired: bool }
  var s: State

  pure val open = { site: BeforeDispatch, reading: Held, cancel: false, expired: false, signal: NoSignal }
  action init = s' = { input: open, submitted: false, observed: false, result: Waiting, processRetired: false }

  pure def stopped(input: Input): bool = input.cancel or input.expired or input.signal != NoSignal

  pure def decide(input: Input): Result =
    if (input.cancel) Cancelled
    else if (input.expired) Deadline
    else if (input.signal == Received) Interrupt
    else if (input.signal == Failed) SignalFailure
    else if (input.reading == Healthy) Admitted
    else if (input.reading == Denied) DiskStop
    else Waiting

  action scenario(input: Input, waitsForReading: bool): bool =
    if (not(s.submitted)) s' = { ...s, input: input, submitted: true }
    else {
      val result = if (waitsForReading and s.input.reading == Held) Waiting else decide(s.input)
      all {
        not(s.observed),
        s' = { ...s, observed: true, result: result, processRetired: s.input.site == AfterProcess and result != Waiting },
      }
    }

  action heldDispatchCancelStep = scenario({ ...open, cancel: true }, false)
  action heldCompletionCancelStep = scenario({ ...open, site: AfterProcess, cancel: true }, false)
  action completionDeadlineStep = scenario({ ...open, site: AfterProcess, reading: Healthy, expired: true }, false)
  action dispatchInterruptStep = scenario({ ...open, signal: Received }, false)
  action signalFailureStep = scenario({ ...open, signal: Failed }, false)
  action healthyStep = scenario({ ...open, reading: Healthy }, false)
  action diskStopStep = scenario({ ...open, site: AfterProcess, reading: Denied }, false)
  action waitsAfterStopStep = scenario({ ...open, cancel: true }, true)

  action step = {
    nondet site = Set(BeforeDispatch, AfterProcess).oneOf()
    nondet reading = Set(Held, Healthy, Denied).oneOf()
    nondet cancel = Set(false, true).oneOf()
    nondet expired = Set(false, true).oneOf()
    nondet signal = Set(NoSignal, Received, Failed).oneOf()
    scenario({ site: site, reading: reading, cancel: cancel, expired: expired, signal: signal }, false)
  }

  val Safety = all {
    s.result == Admitted implies (s.input.reading == Healthy and not(stopped(s.input))),
    (s.observed and stopped(s.input)) implies s.result == decide(s.input),
    s.processRetired implies (s.input.site == AfterProcess and s.result != Waiting),
    (s.observed and stopped(s.input) and s.input.site == AfterProcess) implies s.processRetired,
  }
}
