module CgroupGroupHandleSpec {
  const SEND_BY_NUMBER: bool
  type Stage = Ready | Attached | Cleaning | GroupChecked | Finished
  type Identity = Original | Replacement | NoTarget
  type Reply = Delivered | Gone | Unsupported | Denied
  type Input = { captured: bool, member: bool, authorized: bool, reply: Reply }
  type State = { stage: Stage, input: Input, descriptor: Identity, numeric: Identity,
    groupTarget: Identity, scanned: bool, groupFailure: bool }
  var s: State

  pure val supported = { captured: true, member: true, authorized: true, reply: Delivered }
  action init = s' = { stage: Ready, input: supported, descriptor: NoTarget, numeric: Original,
    groupTarget: NoTarget, scanned: false, groupFailure: false }

  action attach(input: Input): bool = all {
    s.stage == Ready,
    s' = { ...s, input: input, stage: Attached,
      descriptor: if (input.captured) Original else NoTarget },
  }
  action reuseNumber = all {
    s.stage == Attached,
    s.numeric == Original,
    s' = { ...s, numeric: Replacement },
  }
  action startCleanup = all { s.stage == Attached, s' = { ...s, stage: Cleaning } }
  action checkGroup = all {
    s.stage == Cleaning,
    val canSignal = s.descriptor != NoTarget and s.input.member and s.input.authorized
    s' = { ...s, stage: GroupChecked,
      groupTarget: if (not(canSignal)) NoTarget else if (SEND_BY_NUMBER) s.numeric else s.descriptor,
      groupFailure: canSignal and s.input.reply == Denied },
  }
  action finishWith(legacy: bool): bool = all {
    s.stage == GroupChecked,
    s' = { ...s, stage: Finished, scanned: not(legacy and s.groupFailure) },
  }
  action finish = finishWith(false)

  action scenario(input: Input, reused: bool): bool = match s.stage {
    | Ready => attach(input)
    | Attached => if (reused and s.numeric == Original) reuseNumber else startCleanup
    | Cleaning => checkGroup
    | GroupChecked => finish
    | Finished => all { s.stage == Ready, s' = s }
  }

  action stableHandleStep = scenario({ ...supported, reply: Gone }, true)
  action missingHandleStep = scenario({ ...supported, captured: false }, false)
  action migratedStep = scenario({ ...supported, member: false }, false)
  action revokedStep = scenario({ ...supported, authorized: false }, false)
  action unsupportedStep = scenario({ ...supported, reply: Unsupported }, false)
  action deniedStep = scenario({ ...supported, reply: Denied }, false)
  action legacyAbortStep =
    if (s.stage == GroupChecked) finishWith(true)
    else scenario({ ...supported, reply: Denied }, false)
  action step = any {
    nondet captured = Bool.oneOf()
    nondet member = Bool.oneOf()
    nondet authorized = Bool.oneOf()
    nondet reply = Set(Delivered, Gone, Unsupported, Denied).oneOf()
    attach({ captured: captured, member: member, authorized: authorized, reply: reply }),
    reuseNumber, startCleanup, checkGroup, finish,
  }

  val Safety = all {
    s.groupTarget != NoTarget implies
      (s.input.member and s.input.authorized and s.descriptor == Original and s.groupTarget == Original),
    s.stage == Finished implies s.scanned,
  }
}

module CgroupGroupHandle { import CgroupGroupHandleSpec(SEND_BY_NUMBER=false).* }
module CgroupGroupHandleUsesNumber { import CgroupGroupHandleSpec(SEND_BY_NUMBER=true).* }
