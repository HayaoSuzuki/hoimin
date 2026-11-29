module CgroupLauncherPidfdWaitSpec {
  const ALWAYS_USE_NUMBER: bool
  type Reply = Observed | Unsupported | Gone | Interrupted
  type Outcome = Pending | Confirmed | Unstopped | MissingChild | ReadInterrupted
  type Call = WaitDescriptor | CheckDescriptor | WaitNumber
  type Input = { captured: bool, reply: Reply, stopped: bool, liveBefore: bool, liveAfter: bool }
  type State = { input: Input, calls: List[Call], outcome: Outcome }
  var s: State

  pure val normal = { captured: true, reply: Observed, stopped: true, liveBefore: true, liveAfter: true }
  pure def checkStop(stopped: bool, live: bool): Outcome =
    if (not(live)) MissingChild else (if (stopped) Confirmed else Unstopped)
  action init = s' = { input: normal, calls: [], outcome: Pending }
  action observe(input: Input): bool = all {
    s.outcome == Pending,
    val result = if (not(input.captured)) { calls: [WaitNumber], outcome: checkStop(input.stopped, true) }
      else if (ALWAYS_USE_NUMBER) { calls: [WaitNumber, CheckDescriptor], outcome: checkStop(input.stopped, input.liveAfter) }
      else match input.reply {
        | Observed => { calls: [WaitDescriptor, CheckDescriptor], outcome: checkStop(input.stopped, input.liveAfter) }
        | Gone => { calls: [WaitDescriptor], outcome: MissingChild }
        | Interrupted => { calls: [WaitDescriptor], outcome: ReadInterrupted }
        | Unsupported => if (input.liveBefore)
          { calls: [WaitDescriptor, CheckDescriptor, WaitNumber, CheckDescriptor], outcome: checkStop(input.stopped, input.liveAfter) }
          else { calls: [WaitDescriptor, CheckDescriptor], outcome: MissingChild }
      }
    s' = { input: input, calls: result.calls, outcome: result.outcome },
  }

  action pinnedStep = observe(normal)
  action lostStep = observe({ ...normal, reply: Gone })
  action interruptedStep = observe({ ...normal, reply: Interrupted })
  action legacyStep = observe({ ...normal, reply: Unsupported })
  action lostBeforeLegacyStep = observe({ ...normal, reply: Unsupported, liveBefore: false })
  action lostAfterLegacyStep = observe({ ...normal, reply: Unsupported, liveAfter: false })
  action noDescriptorStep = observe({ ...normal, captured: false, stopped: false })
  action step = all {
    nondet captured = Bool.oneOf()
    nondet reply = Set(Observed, Unsupported, Gone, Interrupted).oneOf()
    nondet stopped = Bool.oneOf()
    nondet liveBefore = Bool.oneOf()
    nondet liveAfter = Bool.oneOf()
    observe({ captured: captured, reply: reply, stopped: stopped, liveBefore: liveBefore, liveAfter: liveAfter }),
  }

  val Safety = s.outcome == Pending or all {
    (s.input.captured and s.input.reply != Unsupported) implies
      not(s.calls.indices().exists(i => s.calls.nth(i) == WaitNumber)),
    (s.input.captured and s.input.reply == Unsupported and not(s.input.liveBefore)) implies
      (s.calls == [WaitDescriptor, CheckDescriptor] and s.outcome == MissingChild),
    (s.input.captured and s.outcome == Confirmed) implies s.input.liveAfter,
  }
}

module CgroupLauncherPidfdWait { import CgroupLauncherPidfdWaitSpec(ALWAYS_USE_NUMBER=false).* }
module CgroupLauncherPidfdWaitUsesNumber { import CgroupLauncherPidfdWaitSpec(ALWAYS_USE_NUMBER=true).* }
