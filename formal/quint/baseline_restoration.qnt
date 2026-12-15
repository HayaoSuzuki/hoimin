// A successful baseline issues one output and one reset independently.
module BaselineRestorationModel {
  const RELEASE_ON_OUTPUT: bool
  type Slot = Pending | Completed | Retired
  type Phase = Restoring | Analyzing | Observing | Verifying | ReportingFailure
  type Command = Init | Reset | Output | WrongWorker | WrongKind
    | Cancel | Deadline | FailReset | FailOutput
  type Result = Accepted | Duplicate | Late | WorkerMismatch | KindMismatch
  // Both selection families see the same callbacks and effect identities.
  type Snapshot = {reset:Slot, output:Slot, phase:Phase, orderedPhase:Phase,
    releases:int, exit:int, result:Result}
  var s:Snapshot
  var dispatch:Command

  action init = all {
    s' = {reset:Pending, output:Pending, phase:Restoring, orderedPhase:Restoring,
      releases:0, exit:0, result:Accepted},
    dispatch' = Init,
  }

  action publish(following:Snapshot, command:Command):bool = all {
    s' = following,
    dispatch' = command,
  }

  action reject(result:Result, command:Command):bool =
    publish(s.with("result", result), command)

  action restore(command:Command):bool = match s.reset {
    | Completed => reject(Duplicate, command)
    | Retired => reject(Late, command)
    | Pending =>
      if (command == WrongWorker) reject(WorkerMismatch, command)
      else if (command == WrongKind) reject(KindMismatch, command)
      else publish(s.with("reset", Completed).with("phase", Analyzing).with("orderedPhase", Observing)
        .with("releases", s.releases + 1).with("result", Accepted), command)
  }

  action deliver = match s.output {
    | Completed => reject(Duplicate, Output)
    | Retired => reject(Late, Output)
    | Pending =>
      val acknowledged = s.with("output", Completed).with("result", Accepted)
      publish(if (RELEASE_ON_OUTPUT and s.phase == Restoring)
        acknowledged.with("phase", Analyzing).with("orderedPhase", Observing).with("releases", s.releases + 1)
        else acknowledged, Output)
  }

  pure def retire(slot:Slot):Slot = if (slot == Pending) Retired else slot

  action stop(command:Command):bool = all {
    s.phase == Restoring,
    command != FailOutput or s.output == Pending,
    val reset = if (command == FailReset) Completed else retire(s.reset)
    val output = if (command == FailOutput) Completed else retire(s.output)
    val phase = if (command == Cancel or command == Deadline) Verifying else ReportingFailure
    val exit = if (command == Cancel) 130 else if (command == Deadline) 4 else 2
    publish({reset:reset, output:output, phase:phase, orderedPhase:phase,
      releases:s.releases, exit:exit,
      result:Accepted}, command),
  }

  action step = any {
    nondet command = Set(Reset, WrongWorker, WrongKind).oneOf()
    restore(command),
    deliver,
    nondet command = Set(Cancel, Deadline, FailReset, FailOutput).oneOf()
    stop(command),
  }

  // Exercise wrong callbacks both before and after handoff or interruption.
  action retry = match dispatch {
    | Reset => if (s.output == Pending and s.result == Accepted) restore(Reset) else restore(WrongKind)
    | WrongKind => restore(WrongWorker)
    | WrongWorker => deliver
    | _ => restore(Reset)
  }

  action schedule(outputFirst:bool, finish:Command):bool =
    if (s.phase != Restoring) retry
    else if (outputFirst and s.output == Pending) deliver
    else if (dispatch == Init or dispatch == Output) restore(WrongKind)
    else if (dispatch == WrongKind) restore(WrongWorker)
    else if (finish == Reset) restore(Reset)
    else stop(finish)

  action outputFirstStep = schedule(true, Reset)
  action resetFirstStep = schedule(false, Reset)
  action rejectionsStep =
    if (s.phase == Restoring and s.result != Duplicate) deliver else retry
  action failureStep = schedule(false, FailReset)
  action stopStep = schedule(false, Cancel)
  action deadlineStep = schedule(false, Deadline)
  action failOutputStep = schedule(false, FailOutput)
  action outputFailureStep = schedule(true, FailReset)
  action outputStopStep = schedule(true, Cancel)
  action outputDeadlineStep = schedule(true, Deadline)

  val Safety = all {
    s.releases == (if (s.phase == Analyzing) 1 else 0),
    s.orderedPhase == (if (s.phase == Analyzing) Observing else s.phase),
    s.phase != Observing,
    s.releases > 0 implies s.reset == Completed and s.exit == 0,
    (s.phase == Restoring) iff (s.reset == Pending),
    (s.phase == Verifying) iff s.exit.in(Set(4, 130)),
    (s.phase == ReportingFailure) iff s.exit == 2,
    s.exit != 0 implies s.reset != Pending and s.output != Pending,
  }
}

module BaselineRestoration { import BaselineRestorationModel(RELEASE_ON_OUTPUT=false).* }
module BaselineRestorationUsesOutput { import BaselineRestorationModel(RELEASE_ON_OUTPUT=true).* }
