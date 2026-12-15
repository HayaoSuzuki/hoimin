import HoiminOracle.ReportExportAudit
import HoiminOracle.TransitionTrace

namespace HoiminOracle.ReportExport.Wire

open Lean (Json toJson)

-- The two encodings use the same fields and constructor names. ITF
-- retains the module qualifiers. TLC prints flattened TLA+ identifiers.
structure Value where
  itf : Json
  tla : String

private def num (n : Nat) : Value := ⟨TransitionTrace.number n, toString n⟩
private def bool (b : Bool) : Value := ⟨toJson b, if b then "TRUE" else "FALSE"⟩

private def record (fields : List (String × Value)) : Value :=
  let pairs := fields.map fun (k, v) => k ++ "|->" ++ v.tla
  ⟨Json.mkObj (fields.map fun (k, v) => (k, v.itf)), "[" ++ String.intercalate "," pairs ++ "]"⟩

private def variant (name : String) (v : Value) : Value :=
  ⟨TransitionTrace.tag name v.itf, "[" ++ name ++ "|->" ++ v.tla ++ "]"⟩

private def tag (name : String) : Value :=
  ⟨TransitionTrace.tag name, "[" ++ name ++ "|->[tag|->\"UNIT\"]]"⟩

private def failure : ReportPublication.Failure → Value
  | .occupied => tag "DestinationOccupied" | .capacity => tag "CapacityFailed"
  | .write => tag "WriteFailed" | .close => tag "CloseFailed"
  | .sync => tag "SyncFailed" | .readback => tag "ReadbackFailed"
  | .publish => tag "PublishFailed" | .live => tag "LiveOutputFailed"
  | .deadline => tag "Deadline" | .interrupt => tag "Interrupted"

private def output (s : ReportPublication.State) : Value :=
  let phase := match s.phase with
    | .initial => "Initial" | .writing => "Writing" | .sealed => "Sealed"
    | .synced => "Synced" | .checked => "Checked" | .finished => "Finished"
  let report := record [("jsonl", num s.report.data), ("exit", num s.report.code),
    ("finalEvent", bool s.report.finalEvent)]
  let (dest, owner) := match s.destination with
    | .vacant => (tag "Vacant", 0)
    | .existing id => (variant "Existing" (num id), id)
    | .published id data =>
      let pair := Json.mkObj [("#tup", .arr #[(num id).itf, (num data).itf])]
      (variant "Published" ⟨pair, s!"<<{id},{data}>>"⟩, 0)
  let read := record [("file", num s.readback.file), ("decoded", num s.readback.decoded),
    ("readerAccepted", bool s.readback.accepted)]
  let (result, diagnostic) := match s.result with
    | .pending => (tag "Pending", tag "Quiet")
    | .saved => (tag "Saved", tag "Quiet")
    | .failed f => (variant "Failed" (failure f), variant "SaveError" (failure f))
  let run := match s.run with
    | .notStarted => tag "NotStarted" | .running => tag "Running"
    | .ended => tag "Ended" | .summary code => variant "SummarySent" (num code)
  let command := match s.command with
    | none => tag "AwaitingExit" | some code => variant "Returned" (num code)
  record [("phase", tag phase), ("report", report), ("destination", dest),
    ("protected", num owner), ("temporary", bool s.temporary), ("synced", bool s.synced),
    ("readback", read), ("result", result), ("liveRun", run), ("ranTest", bool s.tested),
    ("diagnostic", diagnostic), ("command", command)]

private def budget (s : ReportStaging.State) : Value :=
  let sample := record [("otherOwned", num s.sample.owned), ("otherPending", num s.sample.pending),
    ("destinationFree", num s.sample.free), ("destinationPending", num s.sample.destinationPending),
    ("workspaceFree", num s.sample.workspaceFree), ("destinationKnown", bool s.sample.known)]
  let pending := record [("bytes", num s.pending), ("sample", sample)]
  let phase := match s.phase with
    | .writing => "Writing" | .stopping => "Stopping" | .failed => "Failed" | .published => "Published"
  let error := match s.error with
    | none => "NoError" | some .decoded => "DecodedLimit" | some .stored => "StoredLimit"
    | some .owned => "OwnedLimit" | some .destination => "DestinationReserve"
    | some .unknown => "CapacityUnknown" | some .io => "IoError" | some .cancelled => "Cancelled"
  record [("decoded", num s.decoded), ("phase", tag phase), ("staged", num s.staged),
    ("published", num s.published), ("pending", pending), ("error", tag error)]

private def handoff (s : State) : Value :=
  let op := match s.operation with
    | .idle => "Idle" | .syncing => "Syncing" | .reading => "ReadingBack" | .installing => "Installing"
  let wait := match s.unconfirmed with
    | none => tag "Waiting" | some code => variant "InstallationUnconfirmed" (num code)
  let alias := match s.alias with
    | .absent => "NoAlias" | .owned => "OwnedAlias" | .retained => "RetainedAlias"
  record [("footerWritten", bool s.footer), ("operation", tag op), ("wait", wait), ("alias", tag alias)]

abbrev Snapshot := List (String × Value)

def publication (p : ReportPublication.State) : Snapshot :=
  [("ReportPublication::ReportPublicationModel::s", output p)]

def staging (b : ReportStaging.State) : Snapshot :=
  [("ReportStagingBudget::ReportStagingBudgetModel::s", budget b)]

def exporting (s : State) : Snapshot :=
  [("ReportExportModel::P::s", output s.output), ("ReportExportModel::B::s", budget s.budget),
    ("ReportExport::ReportExportModel::handoff", handoff s)]

def row (i : Nat) (v : Snapshot) : Json :=
  Json.mkObj (("#meta", Json.mkObj [("index", toJson i)]) :: v.map fun (k, x) => (k, x.itf))

def label (v : Snapshot) : String :=
  match v with
  | [(k, x)] => k.replace "::" "_" ++ "=" ++ x.tla
  | [(_, p), (_, b), (_, h)] =>
    let field := fun (key : String) (x : Value) => "/\\ReportExport_ReportExportModel_" ++ key ++ "=" ++ x.tla
    field "ReportExportModel_B_s" b ++ field "ReportExportModel_P_s" p ++ field "handoff" h
  | _ => ""

end HoiminOracle.ReportExport.Wire
