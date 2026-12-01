// Consumers of report validation evidence. This model composes the admission,
// archive, JSONL and work-budget checks at the point their results are used.
module ReportUseModel {
  const ALLOW_MISSING_END: bool

  type Mode = Progress | ReviewList | ReviewShow | ReviewRecord
  type Phase = Initial | WaitingInput | Checking | Ready | Authorized | Completed | Failed
  type Check = Admission | Decoding | ResourceLimits | Jsonl | EndOfInput
  type Snapshot = { file: int, stored: int, decoded: int, claimedProject: int }
  type Plan = { id: int, root: int, rootSpelling: int }
  type ReadId = { attempt: int, file: int }
  type Verified = { snapshot: Snapshot, read: ReadId, checks: Set[Check] }
  type Reread = { left: int, right: int, complete: bool, withinBudget: bool }
  type Duplicate = NotChecked | Unconfirmed | Confirmed
  type Output = NoOutput | Compared | ReviewDisplayed | ReviewWritten
  type ExecutionRequest = ApplyReplacement | LaunchProcess
  type ExecutionDisposition = NoExecution | Refused(ExecutionRequest) | Dispatched(ExecutionRequest)
  type State = { phase: Phase, mode: Mode, plan: Plan, opened: Snapshot,
    checks: Set[Check], verified: List[Verified], reread: Reread, duplicate: Duplicate,
    planChecked: bool, sourceRoot: int, writeProject: int, artifact: int, output: Output,
    execution: ExecutionDisposition }

  var s: State

  pure val required = Set(Admission, Decoding, ResourceLimits, Jsonl, EndOfInput)
  pure val before: Snapshot = { file: 1, stored: 1, decoded: 1, claimedProject: 10 }
  pure val same = { ...before, file: 2, stored: 2 }
  pure val different = { ...same, stored: 3, decoded: 2 }
  pure val foreign = { ...same, stored: 4, decoded: 3, claimedProject: 20 }
  pure val noPlan: Plan = { id: 0, root: 0, rootSpelling: 0 }
  pure val selectedPlan: Plan = { id: 1, root: 10, rootSpelling: 11 }
  pure val planSpelling = { ...same, stored: 5, decoded: 4, claimedProject: selectedPlan.rootSpelling }
  pure val noReread: Reread = { left: 0, right: 0, complete: false, withinBudget: false }
  pure val unchanged: Reread = { left: 1, right: 1, complete: true, withinBudget: true }
  pure val changedToEqual = { ...unchanged, left: 2, right: 2 }
  pure val equalPrefix = { ...unchanged, complete: false }

  action init = s' = { phase: Initial, mode: Progress, plan: noPlan, opened: before,
    checks: Set(), verified: List(), reread: noReread, duplicate: NotChecked,
    planChecked: false, sourceRoot: 0, writeProject: 0, artifact: 0, output: NoOutput,
    execution: NoExecution }

  action begin(mode: Mode, plan: Plan): bool = all {
    s.phase == Initial,
    s' = { ...s, phase: WaitingInput, mode: mode, plan: plan },
  }

  action openReport(snapshot: Snapshot): bool = all {
    s.phase == WaitingInput,
    s' = { ...s, phase: Checking, opened: snapshot, checks: Set() },
  }

  // The attempt is command-local. In particular, another open of the same
  // file cannot supply a successful check for this validation pass.
  val currentRead: ReadId = { attempt: s.verified.length() + 1, file: s.opened.file }

  action checkInput(check: Check, read: ReadId, ok: bool): bool = all {
    s.phase == Checking and not(s.checks.contains(check)),
    s' = if (ok and read == currentRead) { ...s, checks: s.checks.union(Set(check)) }
      else { ...s, phase: Failed },
  }

  action handOff = all {
    s.phase == Checking,
    required.subseteq(s.checks) or
      (ALLOW_MISSING_END and required.exclude(Set(EndOfInput)).subseteq(s.checks)),
    val count = s.verified.length() + 1
    s' = { ...s, verified: s.verified.append({ snapshot: s.opened, read: currentRead, checks: s.checks }),
      phase: if (s.mode == Progress and count == 1) WaitingInput else Ready },
  }

  pure def sameAsFirstReads(reread: Reread, left: Verified, right: Verified): bool =
    reread.left == left.snapshot.decoded and reread.right == right.snapshot.decoded

  // A content digest can nominate a pair. This decision uses the complete
  // decoded reread pair, tied back to the validated content on each side.
  action checkDuplicate(reread: Reread, ignoreBinding: bool): bool = all {
    s.phase == Ready and s.mode == Progress and s.duplicate == NotChecked,
    val matches = reread.complete and reread.withinBudget and reread.left == reread.right and
      (ignoreBinding or sameAsFirstReads(reread, s.verified.nth(0), s.verified.nth(1)))
    s' = { ...s, reread: reread, duplicate: if (matches) Confirmed else Unconfirmed },
  }

  action publishProgress = all {
    s.phase == Ready and s.mode == Progress,
    s' = { ...s, phase: Completed, output: Compared },
  }

  // Plan-specific checks use the plan selected by the caller. The report's
  // claimed project is a comparison value and cannot grant filesystem access.
  pure def matchesProjectClaim(snapshot: Snapshot, plan: Plan): bool =
    snapshot.claimedProject.in(Set(plan.root, plan.rootSpelling))

  action checkPlan(read: ReadId, plan: Plan, compatible: bool): bool = all {
    s.phase == Ready and s.mode != Progress,
    val report = s.verified.nth(0)
    s' = if (compatible and read == report.read and plan == s.plan and
      matchesProjectClaim(report.snapshot, s.plan))
      { ...s, phase: Authorized, planChecked: true }
    else { ...s, phase: Failed },
  }

  action checkSelectedPlan(compatible: bool): bool = all {
    s.phase == Ready and s.mode != Progress,
    checkPlan(s.verified.nth(0).read, s.plan, compatible),
  }

  action checkUnboundPlan = all {
    s.phase == Ready and s.mode != Progress,
    val read = s.verified.nth(0).read
    any { checkPlan(read, { ...s.plan, id: s.plan.id + 1 }, true),
      checkPlan({ ...read, attempt: read.attempt - 1 }, s.plan, true) },
  }

  action inspectSource = all {
    s.phase == Authorized and s.sourceRoot == 0,
    s' = { ...s, sourceRoot: s.plan.root },
  }

  action writeReview = all {
    s.phase == Authorized and s.mode == ReviewRecord,
    s' = { ...s, phase: Completed, writeProject: s.plan.root,
      artifact: s.verified.nth(0).snapshot.stored, output: ReviewWritten },
  }

  action displayReview = all {
    s.phase == Authorized and s.mode.in(Set(ReviewList, ReviewShow)),
    s' = { ...s, phase: Completed, output: ReviewDisplayed },
  }

  // A report's replacement text and recorded argv are evidence only. A plan
  // checked for review cannot turn either datum into an execution request.
  action requestReportExecution(request: ExecutionRequest, trustReport: bool): bool = all {
    s.phase.in(Set(Ready, Authorized)) and s.execution == NoExecution,
    s' = { ...s, execution: if (trustReport) Dispatched(request) else Refused(request) },
  }

  action openInput =
    if (s.mode == Progress and s.verified.length() == 0) openReport(before)
    else any { openReport(same), openReport(different), openReport(foreign), openReport(planSpelling) }

  action receiveCheck = {
    nondet check = required.oneOf()
    any { checkInput(check, currentRead, true), checkInput(check, currentRead, false),
      checkInput(check, { ...currentRead, attempt: currentRead.attempt - 1 }, true) }
  }

  action compareInput = {
    nondet reread = Set(noReread, unchanged, changedToEqual, equalPrefix,
      { ...unchanged, withinBudget: false }, { ...unchanged, right: 2 }).oneOf()
    checkDuplicate(reread, false)
  }

  action step = any {
    begin(Progress, noPlan), begin(ReviewRecord, selectedPlan), begin(ReviewList, selectedPlan),
    begin(ReviewShow, selectedPlan), openInput, receiveCheck, handOff,
    compareInput, publishProgress, checkSelectedPlan(true), checkSelectedPlan(false), checkUnboundPlan,
    inspectSource, writeReview, displayReview,
    requestReportExecution(ApplyReplacement, false), requestReportExecution(LaunchProcess, false),
  }

  action nextCheck = {
    val pending = required.exclude(s.checks)
    if (pending.size() == 0) handOff
    else {
      nondet check = pending.oneOf()
      checkInput(check, currentRead, true)
    }
  }

  action duplicateScenario(second: Snapshot, reread: Reread, ignoreBinding: bool): bool =
    match s.phase {
      | Initial => begin(Progress, noPlan)
      | WaitingInput => openReport(if (s.verified.length() == 0) before else second)
      | Checking => nextCheck
      | Ready => if (s.duplicate == NotChecked) checkDuplicate(reread, ignoreBinding)
        else publishProgress
      | _ => publishProgress
    }

  action verifiedDuplicateStep = duplicateScenario(same, unchanged, false)
  action changedRereadStep = duplicateScenario(different, changedToEqual, false)
  action acceptChangedRereadStep = duplicateScenario(different, changedToEqual, true)

  action reviewScenario(compatible: bool): bool = match s.phase {
    | Initial => begin(ReviewRecord, selectedPlan)
    | WaitingInput => openReport(if (compatible) same else foreign)
    | Checking => nextCheck
    | Ready => checkSelectedPlan(true)
    | Authorized => if (s.sourceRoot == 0) inspectSource else writeReview
    | _ => writeReview
  }

  action authorizedReviewStep = reviewScenario(true)
  action foreignReviewStep = reviewScenario(false)

  action reportExecutionScenario(trustReport: bool): bool =
    if (s.phase == Authorized and s.execution == NoExecution)
      requestReportExecution(ApplyReplacement, trustReport)
    else reviewScenario(true)

  action refuseReportExecutionStep = reportExecutionScenario(false)
  action dispatchReportExecutionStep = reportExecutionScenario(true)

  val reviewed = s.output == ReviewWritten
  val confirmedDuplicate = s.output == Compared and s.duplicate == Confirmed
  val publishedUnconfirmed = s.output == Compared and s.duplicate == Unconfirmed
  val foreignReviewRefused = s.phase == Failed and s.opened == foreign and s.mode == ReviewRecord

  val Safety = all {
    s.verified.indices().forall(i => {
      val report = s.verified.nth(i)
      report.checks == required and report.read == { attempt: i + 1, file: report.snapshot.file }
    }),
    s.verified.length() <= (if (s.mode == Progress) 2 else 1),
    (s.phase == Completed) iff (s.output != NoOutput),
    (s.phase == Failed) implies (s.output == NoOutput and s.writeProject == 0 and s.sourceRoot == 0),
    (s.output == Compared) implies (s.mode == Progress and s.verified.length() == 2),
    (s.duplicate == Confirmed) implies all {
      s.reread.complete, s.reread.withinBudget, s.reread.left == s.reread.right,
      sameAsFirstReads(s.reread, s.verified.nth(0), s.verified.nth(1)),
    },
    (s.sourceRoot != 0) implies (s.mode != Progress and s.planChecked and
      s.sourceRoot == s.plan.root),
    (s.writeProject != 0) iff (s.output == ReviewWritten),
    (s.output == ReviewDisplayed) implies all {
      s.mode.in(Set(ReviewList, ReviewShow)), s.planChecked, s.verified.length() == 1,
      matchesProjectClaim(s.verified.nth(0).snapshot, s.plan),
    },
    (s.output == ReviewWritten) implies all {
      s.mode == ReviewRecord, s.planChecked, s.writeProject == s.plan.root,
      s.verified.length() == 1, matchesProjectClaim(s.verified.nth(0).snapshot, s.plan),
      s.artifact == s.verified.nth(0).snapshot.stored,
    },
    match s.execution {
      | Dispatched(_) => false
      | _ => true
    },
  }
}

module ReportUse { import ReportUseModel(ALLOW_MISSING_END = false).* }
module ReportUseSkipsEnd { import ReportUseModel(ALLOW_MISSING_END = true).* }
