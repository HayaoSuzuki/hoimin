namespace HoiminOracle.SmokeReportWire

abbrev Wire := List UInt8

-- Python text-mode pipes translate CRLF and CR to LF before returning stdout.
def universalNewlines : Wire → Wire
  | 13 :: 10 :: rest => 10 :: universalNewlines rest
  | 13 :: rest => 10 :: universalNewlines rest
  | byte :: rest => byte :: universalNewlines rest
  | [] => []

inductive Frame
  | complete (decoded : Wire)
  | truncated
  | trailing
  | invalid
  deriving DecidableEq, Repr

def accepts (stdout : Wire) (frame : Frame) (completedRun : Bool)
    (textPipe := false) : Bool :=
  match frame with
  | .complete decoded =>
    completedRun && (if textPipe then universalNewlines stdout else stdout) == decoded
  | _ => false

theorem acceptance_characterizes_exact_report_bytes (stdout : Wire) (frame : Frame) (completedRun : Bool) :
    accepts stdout frame completedRun = true ↔ completedRun = true ∧ frame = .complete stdout := by
  cases frame <;> simp [accepts]
  exact fun _ => eq_comm

theorem text_pipes_can_accept_different_wire_bytes :
    accepts [13, 10] (.complete [10]) true true = true ∧
      accepts [13, 10] (.complete [10]) true = false := by decide

theorem text_pipes_can_refuse_identical_wire_bytes :
    accepts [13, 10] (.complete [13, 10]) true true = false ∧
      accepts [13, 10] (.complete [13, 10]) true = true := by decide

end HoiminOracle.SmokeReportWire
