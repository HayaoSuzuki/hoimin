module SmokeReportCapture {
  type Channel = Stdout | Stderr
  type Exit = Running | Success | Nonzero
  type Failure = NoneSeen | Overflow(Channel) | Deadline
  type Phase = Reading | Closing | Accepted | Rejected
  type Preview = { head: int, tail: int, omitted: int }
  type Diagnostic = Unrendered | Rendered({ stdout: Preview, stderr: Preview })
  type State = {
    phase: Phase, length: Channel -> int, closed: Set[Channel], exit: Exit, failure: Failure,
    diagnostic: Diagnostic,
  }

  var s: State

  pure val channels = Set(Stdout, Stderr)
  pure val limit = 2
  pure val diagnosticLimit = 1

  pure def preview(total: int, budget: int): Preview =
    if (total <= budget) { head: total, tail: 0, omitted: 0 }
    else { head: budget / 2, tail: budget - budget / 2, omitted: total - budget }

  pure def previewFits(plan: Preview, total: int): bool =
    plan.head + plan.tail <= diagnosticLimit and plan.head + plan.tail + plan.omitted == total

  pure def settle(state: State): State =
    if (state.closed != channels or state.exit == Running) state
    else {
      ...state, phase: if (state.failure == NoneSeen and state.exit == Success) Accepted else Rejected,
    }

  action init = s' = {
    phase: Reading, length: channels.mapBy(_ => 0), closed: Set(), exit: Running, failure: NoneSeen,
    diagnostic: Unrendered,
  }

  action readChunk(channel: Channel, chunkBytes: int, enforceLimit: bool): bool = all {
    s.phase.in(Set(Reading, Closing)),
    not(channel.in(s.closed)),
    val total = s.length.get(channel) + chunkBytes
    s' = if (s.phase == Closing) s
      else if (enforceLimit and total > limit) { ...s, phase: Closing, failure: Overflow(channel) }
      else { ...s, length: s.length.set(channel, total) },
  }

  action closePipe(channel: Channel): bool = all {
    s.phase.in(Set(Reading, Closing)),
    not(channel.in(s.closed)),
    s' = settle({ ...s, closed: s.closed.union(Set(channel)) }),
  }

  action observeExit(result: Exit, waitForPipes: bool): bool = all {
    s.phase.in(Set(Reading, Closing)),
    s.exit == Running,
    s' = if (not(waitForPipes) and s.failure == NoneSeen and result == Success)
      { ...s, phase: Accepted, exit: result }
      else settle({ ...s, exit: result }),
  }

  action expire = all {
    s.phase.in(Set(Reading, Closing)),
    s' = { ...s, phase: Closing, failure: Deadline },
  }

  action renderFailure(enforcePreview: bool): bool = all {
    s.phase == Rejected,
    s.diagnostic == Unrendered,
    val stdoutBytes = s.length.get(Stdout)
    val stderrBytes = s.length.get(Stderr)
    val stdoutBudget = if (enforcePreview) diagnosticLimit else stdoutBytes
    val stderrBudget = if (enforcePreview) diagnosticLimit else stderrBytes
    s' = { ...s, diagnostic: Rendered({
      stdout: preview(stdoutBytes, stdoutBudget),
      stderr: preview(stderrBytes, stderrBudget),
    }) },
  }

  action done = all { s.phase.in(Set(Accepted, Rejected)), s' = s }

  action step = any {
    {
      nondet channel = channels.oneOf()
      nondet chunkBytes = Set(1, 2, 3).oneOf()
      readChunk(channel, chunkBytes, true)
    },
    { nondet channel = channels.oneOf() closePipe(channel) },
    { nondet result = Set(Success, Nonzero).oneOf() observeExit(result, true) },
    expire,
    renderFailure(true),
    done,
  }

  action exitBeforePipeClosureStep = match s.phase {
    | Reading =>
        if (s.length.get(Stdout) == 0) readChunk(Stdout, limit, true)
        else if (s.exit == Running) observeExit(Success, true)
        else if (s.length.get(Stderr) == 0) readChunk(Stderr, limit, true)
        else if (not(Stdout.in(s.closed))) closePipe(Stdout)
        else closePipe(Stderr)
    | _ => done
  }

  action stderrOverflowStep = match s.phase {
    | Reading => if (s.length.get(Stderr) == 0) readChunk(Stderr, 1, true)
      else readChunk(Stderr, limit, true)
    | Closing => if (not(Stdout.in(s.closed))) closePipe(Stdout)
      else if (not(Stderr.in(s.closed))) closePipe(Stderr)
      else observeExit(Nonzero, true)
    | _ => done
  }

  action capturesUnboundedStep = readChunk(Stdout, limit + 1, false)
  action acceptsBeforePipesCloseStep = observeExit(Success, false)

  action failedCommandWithDiagnostic(enforcePreview: bool): bool = match s.phase {
    | Reading =>
        if (s.length.get(Stdout) == 0) readChunk(Stdout, limit, true)
        else if (s.length.get(Stderr) == 0) readChunk(Stderr, limit, true)
        else if (not(Stdout.in(s.closed))) closePipe(Stdout)
        else if (not(Stderr.in(s.closed))) closePipe(Stderr)
        else observeExit(Nonzero, true)
    | Rejected => if (s.diagnostic == Unrendered) renderFailure(enforcePreview) else done
    | _ => done
  }
  action previewsFailedCommandStep = failedCommandWithDiagnostic(true)
  action rendersUnboundedDiagnosticStep = failedCommandWithDiagnostic(false)

  val Safety = all {
    channels.forall(channel => s.length.get(channel) <= limit),
    (s.phase == Accepted) ==
      (s.closed == channels and s.exit == Success and s.failure == NoneSeen),
    (s.phase == Rejected) implies
      (s.closed == channels and s.exit != Running and (s.failure != NoneSeen or s.exit == Nonzero)),
    match s.diagnostic {
      | Unrendered => true
      | Rendered(plan) =>
          s.phase == Rejected and previewFits(plan.stdout, s.length.get(Stdout))
            and previewFits(plan.stderr, s.length.get(Stderr))
    },
  }
}
