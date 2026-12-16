// One final target in an ordinary run, through the first post-analysis request.
module AnalysisDiagnosticsModel {
  const BYPASS_WARNINGS: bool
  type Spool = Absent | Empty | Populated | Truncated
  type Analysis = {spool:Spool, diagnostics:List[int]}
  type Phase = Analyzing | Warning | Reading | Verifying | Cancelled | Expired | ReportingFailure
  type Command = Init | Finish(Analysis) | Ack(int) | Cancel | Deadline | FailOutput | Idle
  type Result = Accepted | Duplicate | Late
  type Snapshot = {phase:Phase, analysis:Analysis, issued:List[int], acknowledged:int,
    exit:int, result:Result}
  var s:Snapshot
  var dispatch:Command

  action init = all {
    s' = {phase:Analyzing, analysis:{spool:Absent, diagnostics:[]}, issued:[],
      acknowledged:0, exit:0, result:Accepted},
    dispatch' = Init,
  }

  action publish(following:Snapshot, command:Command):bool = all {
    s' = following,
    dispatch' = command,
  }

  pure def handoff(snapshot:Snapshot):Snapshot = snapshot.with("phase",
    if (snapshot.analysis.spool == Populated) Reading else Verifying)

  pure def warn(snapshot:Snapshot):Snapshot =
    snapshot.with("phase", Warning).with("issued",
      snapshot.issued.append(snapshot.analysis.diagnostics.nth(snapshot.acknowledged)))

  action finish(analysis:Analysis):bool = {
    val incomplete = analysis.diagnostics.length() > 0 or analysis.spool == Truncated
    val evaluated = s.with("analysis", analysis).with("exit", if (incomplete) 4 else 0)
    publish(if (analysis.diagnostics.length() == 0) handoff(evaluated)
      else if (BYPASS_WARNINGS) handoff(warn(evaluated))
      else warn(evaluated), Finish(analysis))
  }

  action acknowledge(index:int):bool =
    if (index < s.acknowledged or s.phase == ReportingFailure)
      publish(s.with("result", Duplicate), Ack(index))
    else if (s.phase == Cancelled or s.phase == Expired) publish(s.with("result", Late), Ack(index))
    else {
      val confirmed = s.with("acknowledged", s.acknowledged + 1).with("result", Accepted)
      publish(if (confirmed.acknowledged == s.analysis.diagnostics.length())
        handoff(confirmed) else warn(confirmed), Ack(index))
    }

  action interrupt(command:Command):bool = {
    val phase = if (command == Cancel) Cancelled else if (command == Deadline) Expired else ReportingFailure
    val exit = if (command == Cancel) 130 else if (command == Deadline) 4 else 2
    publish({ ...s, phase:phase, exit:exit, result:Accepted }, command)
  }

  action idle = publish(s, Idle)
  action replayAck = nondet index = 0.to(s.issued.length()-1).oneOf()
    acknowledge(index)

  action step = if (s.phase == Analyzing) {
    nondet spool = Set(Absent, Empty, Populated, Truncated).oneOf()
    nondet diagnostics = Set([], [1], [1,2], [1,1]).oneOf()
    finish({spool:spool, diagnostics:diagnostics})
  } else if (s.phase == Warning) any {
    replayAck,
    interrupt(Cancel),
    interrupt(Deadline),
    interrupt(FailOutput),
  } else if (s.issued.length() > 0) replayAck else idle

  action drain(spool:Spool, diagnostics:List[int]):bool =
    if (s.phase == Analyzing) finish({spool:spool, diagnostics:diagnostics})
    else if (s.phase == Warning) acknowledge(s.acknowledged)
    else if (s.issued.length() > 0) acknowledge(0) else idle

  action fifoStep =
    if (s.phase == Warning and s.acknowledged == 1 and s.result == Accepted) acknowledge(0)
    else drain(Populated, [1,2])
  action repeatedStep = drain(Empty, [1,1])
  action truncatedStep = drain(Truncated, [2])
  action noSpoolStep = drain(Absent, [])
  action cancelStep =
    if (s.phase == Analyzing) finish({spool:Populated, diagnostics:[1,2]})
    else if (s.phase == Warning and s.acknowledged == 0) acknowledge(0)
    else if (s.phase == Warning) interrupt(Cancel)
    else acknowledge(1)
  action failureStep =
    if (s.phase == Analyzing) finish({spool:Populated, diagnostics:[1,2]})
    else if (s.phase == Warning) interrupt(FailOutput)
    else acknowledge(0)

  // Identical warnings have distinct effect IDs. Retry both sides of the
  // interruption to distinguish a completed ID from a retired one.
  action interruptSecond(command:Command):bool =
    if (s.phase == Analyzing) finish({spool:Populated, diagnostics:[1,1]})
    else if (s.phase == Warning and s.acknowledged == 0) acknowledge(0)
    else if (s.phase == Warning) interrupt(command)
    else if (dispatch == Ack(1)) acknowledge(0) else acknowledge(1)
  action deadlineStep = interruptSecond(Deadline)
  action secondFailureStep = interruptSecond(FailOutput)

  val Safety = all {
    s.acknowledged <= s.issued.length(),
    s.issued == s.analysis.diagnostics.slice(0, s.issued.length()),
    s.issued.length() <= s.analysis.diagnostics.length(),
    s.phase == Warning implies s.issued.length() == s.acknowledged + 1,
    (s.phase == Reading or s.phase == Verifying) implies
      s.acknowledged == s.analysis.diagnostics.length(),
    s.phase == Reading implies s.analysis.spool == Populated,
    s.phase == Expired implies s.exit == 4,
    (s.phase == Cancelled) iff s.exit == 130,
    (s.phase == ReportingFailure) iff s.exit == 2,
    s.result == Late implies s.phase == Cancelled or s.phase == Expired,
    (s.phase == Expired or s.phase == Cancelled or s.phase == ReportingFailure)
      implies s.issued.length() == s.acknowledged + 1,
  }
}

module AnalysisDiagnostics { import AnalysisDiagnosticsModel(BYPASS_WARNINGS=false).* }
module AnalysisDiagnosticsBypassesOutput { import AnalysisDiagnosticsModel(BYPASS_WARNINGS=true).* }
