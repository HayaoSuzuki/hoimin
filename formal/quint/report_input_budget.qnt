// Budgets for JSONL presented to the report parser after decompression.
module ReportJsonlBudgetModel {
  type Limits = { line: int, depth: int, identities: int, retained: int }
  const LIMITS: Limits

  type Token = Bytes(int) | OpenContainer | CloseContainer
  type Retention = Temporary | NewCandidate | RetainedEvent
  type Error = LineLimit | DepthLimit | IdentityLimit | RetainedLimit | InvalidReport
  type Result = Parsing | Rejected(Error) | Accepted
  type State = { line: int, depth: int, identities: int, retained: int, result: Result }

  var s: State

  action init = s' = { line: 0, depth: 0, identities: 0, retained: 0, result: Parsing }

  // The tokenizer identifies JSON syntax outside strings. Literal bytes,
  // indentation, and bytes in opaque fields still count against the line.
  pure def width(token: Token): int = match token {
    | Bytes(count) => count
    | _ => 1
  }

  pure def nextDepth(depth: int, token: Token): int = match token {
    | OpenContainer => depth + 1
    | CloseContainer => depth - 1
    | _ => depth
  }

  action feed(token: Token, ignoreDepth: bool): bool = all {
    s.result == Parsing and width(token) > 0,
    val depth = nextDepth(s.depth, token)
    s' = if (width(token) > LIMITS.line - s.line)
      { ...s, result: Rejected(LineLimit) }
    else if (depth > LIMITS.depth and not(ignoreDepth))
      { ...s, result: Rejected(DepthLimit) }
    else if (depth < 0) { ...s, result: Rejected(InvalidReport) }
    else { ...s, line: s.line + width(token), depth: depth },
  }

  // LF, or EOF for the final line, delivers an event for validation. Count an
  // admitted identity once when it enters sequence state. A retained event
  // is charged its full physical line bytes before insertion.
  action finishLine(retention: Retention): bool = all {
    s.result == Parsing,
    retention == Temporary or s.line > 0,
    val addedIdentity = if (retention == NewCandidate) 1 else 0
    val keptBytes = if (retention == Temporary) 0 else s.line
    s' = if (s.depth != 0) { ...s, result: Rejected(InvalidReport) }
    else if (addedIdentity > LIMITS.identities - s.identities)
      { ...s, result: Rejected(IdentityLimit) }
    else if (keptBytes > LIMITS.retained - s.retained)
      { ...s, result: Rejected(RetainedLimit) }
    else { ...s, line: 0, identities: s.identities + addedIdentity,
      retained: s.retained + keptBytes },
  }

  // The caller supplies transport EOF and complete report validation together.
  action finishReport(validated: bool): bool = all {
    s.result == Parsing and s.line == 0,
    s' = { ...s, result: if (validated) Accepted else Rejected(InvalidReport) },
  }

  action step = {
    nondet token = Set(Bytes(1), Bytes(2), OpenContainer, CloseContainer).oneOf()
    nondet retention = Set(Temporary, NewCandidate, RetainedEvent).oneOf()
    any { feed(token, false), finishLine(retention), finishReport(true), finishReport(false) }
  }

  action depthStep = feed(OpenContainer, false)
  action ignoreDepthStep = feed(OpenContainer, true)
  action retainedStep = if (s.line == 0) feed(Bytes(2), false) else finishLine(RetainedEvent)

  val depthRejected = s.result == Rejected(DepthLimit)
  val retainedRejected = s.result == Rejected(RetainedLimit)

  val Safety = all {
    s.line >= 0 and s.line <= LIMITS.line,
    s.depth >= 0 and s.depth <= LIMITS.depth and s.depth <= s.line,
    s.identities >= 0 and s.identities <= LIMITS.identities,
    s.retained >= 0 and s.retained <= LIMITS.retained,
    (s.result == Accepted) implies (s.line == 0 and s.depth == 0),
  }
}

module ReportJsonlBudget {
  import ReportJsonlBudgetModel(LIMITS = { line: 4, depth: 2, identities: 2, retained: 5 }).*
}

// Work spent on compressed reports and optional comparisons in one progress call.
module ProgressReadBudgetModel {
  type Work = { stored: int, decoded: int, attempts: int }
  const REQUIRED: Work
  const OPTIONAL: Work
  const INPUTS: int

  type Phase = NextInput | Reading | Ready | Comparing | Published | Failed
  type Failure = NoFailure | RequiredLimit | InvalidReport | OptionalLimit
  type Confirmation = Unconfirmed | Confirmed
  type Evidence = NoEvidence | EqualPrefix | EqualAtEof
  type State = { phase: Phase, inputs: int, left: int, required: Work, optional: Work,
    optionalExhausted: bool, confirmation: Confirmation, evidence: Evidence, failure: Failure }

  var s: State

  pure val zero: Work = { stored: 0, decoded: 0, attempts: 0 }
  pure val attempt: Work = { ...zero, attempts: 1 }
  pure def within(work: Work, limit: Work): bool = all {
    work.stored <= limit.stored, work.decoded <= limit.decoded, work.attempts <= limit.attempts,
  }
  pure def charge(work: Work, extra: Work): Work = { stored: work.stored + extra.stored,
    decoded: work.decoded + extra.decoded, attempts: work.attempts + extra.attempts }

  action initWith(inputs: int): bool = {
    val admitted = inputs <= REQUIRED.attempts
    s' = { phase: if (admitted) NextInput else Failed, inputs: inputs, left: inputs,
      required: zero, optional: zero, optionalExhausted: false,
      confirmation: Unconfirmed, evidence: NoEvidence,
      failure: if (admitted) NoFailure else RequiredLimit }
  }

  action init = initWith(INPUTS)

  action beginInput = all {
    s.phase == NextInput and s.left > 0,
    val charged = charge(s.required, attempt)
    s' = if (within(charged, REQUIRED))
      { ...s, phase: Reading, required: charged,
        confirmation: Unconfirmed, evidence: NoEvidence }
    else { ...s, phase: Failed, failure: RequiredLimit },
  }

  action readRequired(stored: int, decoded: int): bool = all {
    s.phase == Reading and stored >= 0 and decoded >= 0,
    val charged = charge(s.required, { ...zero, stored: stored, decoded: decoded })
    s' = if (within(charged, REQUIRED)) { ...s, required: charged }
      else { ...s, phase: Failed, failure: RequiredLimit },
  }

  action validateInput(valid: bool): bool = all {
    s.phase == Reading,
    s' = if (valid) { ...s, phase: Ready }
      else { ...s, phase: Failed, failure: InvalidReport },
  }

  // Each attempted comparison is charged before opening either input.
  action beginCompare = {
    val charged = charge(s.optional, attempt)
    all {
      s.phase == Ready and s.left < s.inputs and s.confirmation == Unconfirmed,
      not(s.optionalExhausted),
      s' = if (within(charged, OPTIONAL)) { ...s, phase: Comparing, optional: charged }
        else { ...s, optionalExhausted: true },
    }
  }

  action readOptional(stored: int, decoded: int, abortCommand: bool): bool = all {
    s.phase == Comparing and stored >= 0 and decoded >= 0,
    val charged = charge(s.optional, { ...zero, stored: stored, decoded: decoded })
    s' = if (within(charged, OPTIONAL)) { ...s, optional: charged }
      else if (abortCommand) { ...s, phase: Failed, failure: OptionalLimit }
      else { ...s, phase: Ready, optionalExhausted: true },
  }

  // EqualAtEof means both validated streams matched through their end checks.
  action finishCompare(evidence: Evidence): bool = all {
    s.phase == Comparing,
    s' = { ...s, phase: Ready, evidence: evidence,
      confirmation: if (evidence == EqualAtEof) Confirmed else Unconfirmed },
  }

  action finishInput = all {
    s.phase == Ready,
    s' = { ...s, phase: NextInput, left: s.left - 1 },
  }

  action publish = all {
    s.phase == NextInput and s.left == 0,
    s' = { ...s, phase: Published },
  }

  action step = any {
    beginInput, readRequired(1, 0), readRequired(0, 1),
    validateInput(true), validateInput(false), beginCompare,
    readOptional(1, 0, false), readOptional(0, 1, false),
    finishCompare(EqualAtEof), finishCompare(EqualPrefix), finishCompare(NoEvidence),
    finishInput, publish,
  }

  action optionalExhaustion(abortCommand: bool): bool = match s.phase {
    | Reading => validateInput(true)
    | Ready => if (s.left < s.inputs and s.optional.attempts == 0) beginCompare
      else finishInput
    | Comparing => readOptional(0, OPTIONAL.decoded + 1, abortCommand)
    | _ => any { beginInput, publish }
  }
  action optionalExhaustionStep = optionalExhaustion(false)
  action abortOnOptionalStep = optionalExhaustion(true)

  action aggregateLimitStep = match s.phase {
    | Reading => if (s.left < s.inputs) readRequired(0, REQUIRED.decoded)
      else if (s.required.decoded == 0) readRequired(0, 1)
      else validateInput(true)
    | _ => any { beginInput, finishInput }
  }

  val publishedAfterUnconfirmed = s.phase == Published and s.optionalExhausted and
    s.confirmation == Unconfirmed
  val requiredExhausted = s.phase == Failed and s.failure == RequiredLimit
  val duplicateConfirmed = s.confirmation == Confirmed

  val Safety = all {
    within(s.required, REQUIRED), within(s.optional, OPTIONAL),
    s.left >= 0 and s.left <= s.inputs,
    s.required.attempts >= s.inputs - s.left,
    (s.inputs > REQUIRED.attempts) implies (s.failure == RequiredLimit and s.required == zero),
    (s.phase == Published) implies (s.left == 0 and s.required.attempts == s.inputs and s.failure == NoFailure),
    (s.phase == Failed) iff s.failure.in(Set(RequiredLimit, InvalidReport)),
    (s.confirmation == Confirmed) iff (s.evidence == EqualAtEof),
    (s.confirmation == Confirmed) implies s.optional.attempts > 0,
    s.optionalExhausted implies s.phase != Comparing,
  }
}

module ProgressReadBudget {
  import ProgressReadBudgetModel(REQUIRED = { stored: 2, decoded: 3, attempts: 3 },
    OPTIONAL = { stored: 2, decoded: 2, attempts: 2 }, INPUTS = 3).*
}
