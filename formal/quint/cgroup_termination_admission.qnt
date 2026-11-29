module CgroupTerminationAdmission {
  type Stage = New | Migrate | Kernel | Member | Cleanup | Done
  type Route = Unverified | Subtree | Descriptor
  type Reply = Delivered | Gone | Denied
  type Outcome = Waiting | Available | Unavailable | CleanupPending
  type Input = { migrated: bool, kernelOk: bool, descriptor: bool,
    member: Reply, cleanupOk: bool }
  type State = { stage: Stage, input: Input, route: Route, outcome: Outcome,
    triedKernel: bool, triedDescriptor: bool }
  var s: State

  pure val unsupported = { migrated: true, kernelOk: false, descriptor: false,
    member: Denied, cleanupOk: true }

  action init = s' = { stage: New, input: unsupported, route: Unverified, outcome: Waiting,
    triedKernel: false, triedDescriptor: false }

  action start(input: Input): bool = all {
    s.stage == New,
    s' = { ...s, stage: Migrate, input: input },
  }

  action migrate(legacy: bool): bool = all {
    s.stage == Migrate,
    s' = { ...s, stage: if (s.input.migrated and not(legacy)) Kernel else Cleanup },
  }

  action kernel = all {
    s.stage == Kernel,
    s' = { ...s, triedKernel: true,
      stage: if (not(s.input.kernelOk) and s.input.descriptor) Member else Cleanup,
      route: if (s.input.kernelOk) Subtree else Unverified },
  }

  action member = all {
    s.stage == Member,
    s' = { ...s, stage: Cleanup, triedDescriptor: true,
      route: if (s.input.member == Delivered) Descriptor else Unverified },
  }

  action finish(legacy: bool): bool = all {
    s.stage == Cleanup,
    s' = { ...s, stage: Done,
      outcome: if (not(s.input.cleanupOk)) CleanupPending
        else if (s.input.migrated and (s.route != Unverified or legacy)) Available
        else Unavailable },
  }

  action scenario(input: Input, legacy: bool): bool = match s.stage {
    | New => start(input)
    | Migrate => migrate(legacy)
    | Kernel => kernel
    | Member => member
    | Cleanup => finish(legacy)
    | Done => s' = s
  }

  action subtreeStep = scenario({ ...unsupported, kernelOk: true, descriptor: true }, false)
  action descriptorStep = scenario({ ...unsupported, descriptor: true, member: Delivered }, false)
  action missingStep = scenario(unsupported, false)
  action goneStep = scenario({ ...unsupported, descriptor: true, member: Gone }, false)
  action deniedStep = scenario({ ...unsupported, descriptor: true }, false)
  action migrationFailureStep = scenario({ ...unsupported, migrated: false, kernelOk: true }, false)
  action cleanupPendingStep = scenario({ ...unsupported, kernelOk: true, cleanupOk: false }, false)
  action legacyStep = scenario(unsupported, true)

  action step = any {
    all {
      nondet migrated = Bool.oneOf()
      nondet kernelOk = Bool.oneOf()
      nondet descriptor = Bool.oneOf()
      nondet member = Set(Delivered, Gone, Denied).oneOf()
      nondet cleanupOk = Bool.oneOf()
      start({ migrated: migrated, kernelOk: kernelOk, descriptor: descriptor,
        member: member, cleanupOk: cleanupOk }),
    },
    migrate(false), kernel, member, finish(false),
  }

  val Safety = all {
    s.outcome == Available implies (s.input.migrated and s.input.cleanupOk and s.route != Unverified),
    s.route == Subtree implies (s.triedKernel and s.input.kernelOk and not(s.triedDescriptor)),
    s.route == Descriptor implies (s.triedDescriptor and s.input.member == Delivered),
    s.triedKernel implies s.input.migrated,
    s.triedDescriptor implies (s.triedKernel and not(s.input.kernelOk) and s.input.descriptor),
    (s.stage == Done and not(s.input.cleanupOk)) implies s.outcome == CleanupPending,
  }
}
