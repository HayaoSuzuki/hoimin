// Execution authorization comes from the invocation and checked local inputs.
module ExecutionAuthorityModel {
  const ALLOW_REPORT_AS_PLAN: bool

  type Operation = Progress | Review | Preview | Run | Verify | Reduce
  type Origin = Direct | SavedPlan | Report
  type Settings = { project: int, testArgv: int, policy: int }
  type Descriptor = { id: int, edit: int }
  type Input = { origin: Origin, plan: int, settings: Settings, candidate: Descriptor,
    claimsTrusted: bool }
  type Scope = { operation: Operation, plan: int, settings: Settings }
  type Authority = NoAuthority | Approved(Scope)
  type CandidateOrigin = LocalAnalyzer | ArtifactText
  type Patch = NoPatch | Applied(Descriptor)
  type Process = NotStarted | Started(Settings)
  type Phase = Initial | Supplied | Preflight | Ready | BaselineStarted | Patched | Done | Viewed | Refused
  type State = { phase: Phase, operation: Operation, input: Input, caller: Authority,
    permit: Authority, sourcesMatch: bool, patch: Patch, baseline: Process, mutant: Process }

  var s: State

  pure val localSettings: Settings = { project: 1, testArgv: 1, policy: 1 }
  pure val discovered: Descriptor = { id: 1, edit: 1 }
  pure val changedEdit = { ...discovered, edit: 2 }
  pure val changedArgv = { ...localSettings, testArgv: 2 }
  pure val changedProject = { ...localSettings, project: 2 }
  pure val changedPolicy = { ...localSettings, policy: 2 }
  pure val direct: Input = { origin: Direct, plan: 0, settings: localSettings,
    candidate: discovered, claimsTrusted: false }
  pure val saved = { ...direct, origin: SavedPlan, plan: 1 }
  pure val report = { ...saved, origin: Report, claimsTrusted: true }
  pure val editedPlan = { ...saved, plan: 3, candidate: changedEdit }
  pure val otherPlan = { ...saved, plan: 2 }

  pure def scopeFor(operation: Operation, input: Input): Scope =
    { operation: operation, plan: input.plan, settings: input.settings }

  pure def executionRoute(operation: Operation, origin: Origin): bool =
    (operation == Run and origin == Direct) or
    (operation.in(Set(Verify, Reduce)) and origin == SavedPlan)

  pure def matchesDiscovered(input: Input, sourcesMatch: bool): bool =
    input.origin == Direct or (sourcesMatch and input.candidate == discovered)

  action init = s' = { phase: Initial, operation: Progress, input: report, caller: NoAuthority,
    permit: NoAuthority, sourcesMatch: false, patch: NoPatch, baseline: NotStarted,
    mutant: NotStarted }

  // Approval describes the caller's trusted selection. Report fields do not
  // create it, and the model does not infer trust from on-disk bytes.
  action supply(operation: Operation, input: Input, caller: Authority): bool = all {
    s.phase == Initial,
    s' = { ...s, phase: Supplied, operation: operation, input: input, caller: caller },
  }

  action inspect = all {
    s.phase == Supplied,
    (s.operation.in(Set(Progress, Review)) and s.input.origin == Report) or
      (s.operation == Review and s.input.origin == SavedPlan) or
      (s.operation == Preview and s.input.origin == SavedPlan and
        s.caller == Approved(scopeFor(Preview, s.input))),
    s' = { ...s, phase: Viewed },
  }

  action admit = all {
    s.phase == Supplied,
    val scope = scopeFor(s.operation, s.input)
    val route = executionRoute(s.operation, s.input.origin) or
      (ALLOW_REPORT_AS_PLAN and s.input.origin == Report and s.operation == Verify)
    s' = { ...s, phase: if (route and s.caller == Approved(scope)) Preflight else Refused },
  }

  // Source and fingerprint checks and local rediscovery are summarized here.
  action prepare(sourcesMatch: bool, idOnly: bool): bool = all {
    s.phase == Preflight,
    val candidateMatches = if (idOnly) sourcesMatch and s.input.candidate.id == discovered.id
      else matchesDiscovered(s.input, sourcesMatch)
    s' = if (candidateMatches)
      { ...s, phase: Ready, sourcesMatch: sourcesMatch, permit: s.caller }
    else { ...s, phase: Refused },
  }

  def boundSettings(settings: Settings): bool =
    s.permit == Approved(scopeFor(s.operation, s.input)) and s.input.settings == settings

  action startBaseline(settings: Settings): bool = all {
    s.phase == Ready,
    s' = if (boundSettings(settings)) { ...s, phase: BaselineStarted, baseline: Started(settings) }
      else { ...s, phase: Refused },
  }

  action applyCandidate(origin: CandidateOrigin, candidate: Descriptor, targetMatches: bool): bool = all {
    s.phase == BaselineStarted,
    s' = if (origin == LocalAnalyzer and candidate == discovered and targetMatches)
      { ...s, phase: Patched, patch: Applied(candidate) }
    else { ...s, phase: Refused },
  }

  action startMutant(settings: Settings): bool = all {
    s.phase == Patched,
    s' = if (boundSettings(settings)) { ...s, phase: Done, mutant: Started(settings) }
      else { ...s, phase: Refused },
  }

  pure val modes = Set(Progress, Review, Preview, Run, Verify, Reduce)
  pure val settingsCases = Set(localSettings, changedProject, changedArgv, changedPolicy)

  action step = {
    nondet mode = modes.oneOf()
    nondet input = Set(direct, saved, report, editedPlan, otherPlan,
      { ...saved, settings: changedArgv }, { ...saved, settings: changedProject }).oneOf()
    nondet settings = settingsCases.oneOf()
    any {
      supply(mode, input, NoAuthority), supply(mode, input, Approved(scopeFor(mode, saved))),
      supply(mode, input, Approved(scopeFor(mode, direct))),
      supply(mode, input, Approved(scopeFor(mode, editedPlan))),
      inspect, admit, prepare(true, false), prepare(false, false),
      startBaseline(settings), startMutant(settings),
      applyCandidate(LocalAnalyzer, discovered, true), applyCandidate(LocalAnalyzer, changedEdit, true),
      applyCandidate(ArtifactText, discovered, true), applyCandidate(LocalAnalyzer, discovered, false),
    }
  }

  action verifyScenario(input: Input, approvedPlan: Input, idOnly: bool): bool = any {
    supply(Verify, input, Approved(scopeFor(Verify, approvedPlan))), admit, prepare(true, idOnly),
    startBaseline(localSettings), applyCandidate(LocalAnalyzer, discovered, true), startMutant(localSettings),
  }

  action trustedVerifyStep = verifyScenario(saved, saved, false)
  action reportAsPlanStep = verifyScenario(report, saved, false)
  action changedDescriptorStep = verifyScenario(editedPlan, editedPlan, false)
  action idOnlyStep = verifyScenario(editedPlan, editedPlan, true)

  val verifiedExecution = s.phase == Done and s.operation == Verify
  val rejectedReport = s.phase == Refused and s.input.origin == Report
  val rejectedDescriptor = s.phase == Refused and s.input == editedPlan

  val Safety = all {
    (s.phase == Preflight) implies (executionRoute(s.operation, s.input.origin) and
      s.caller == Approved(scopeFor(s.operation, s.input)) and s.permit == NoAuthority),
    (s.phase == Ready) implies s.permit != NoAuthority,
    (s.permit != NoAuthority) implies all {
      executionRoute(s.operation, s.input.origin),
      s.permit == s.caller and s.permit == Approved(scopeFor(s.operation, s.input)),
      matchesDiscovered(s.input, s.sourcesMatch),
    },
    (s.baseline != NotStarted) implies
      (s.permit != NoAuthority and s.baseline == Started(s.input.settings)),
    (s.patch != NoPatch) implies (s.baseline != NotStarted and s.patch == Applied(discovered)),
    (s.mutant != NotStarted) implies
      (s.patch != NoPatch and s.mutant == Started(s.input.settings) and s.mutant == s.baseline),
    (s.input.origin == Report or s.operation.in(Set(Progress, Review, Preview))) implies
      (s.permit == NoAuthority and s.baseline == NotStarted and s.patch == NoPatch and s.mutant == NotStarted),
  }
}

module ExecutionAuthority { import ExecutionAuthorityModel(ALLOW_REPORT_AS_PLAN = false).* }
module ExecutionAuthorityAcceptsReport { import ExecutionAuthorityModel(ALLOW_REPORT_AS_PLAN = true).* }
