import HoiminOracle.BaselineLossy
import HoiminOracle.BaselinePrefix

namespace HoiminOracle.BaselineOutput.Utf8

-- Visit every possible next byte after each incomplete scalar. Store
-- identical rows once, preserving the result of every outgoing edge.
-- Positive entries point to a one-based row, zero accepts the next
-- scalar in code point order, and -n reports error_len() = Some(n).
structure Table where
  rows : Array (Array Int) := #[]
  nextScalar : Nat := 0
  tested : Nat := 0

private def walk : Nat → Bytes → Table → Except String (Nat × Table)
  | 0, _, _ => .error "incomplete UTF-8 prefix after four bytes"
  | depth + 1, prior, start => do
    let mut table := start
    let mut row := #[]
    for b in [:256] do
      let bytes := prior ++ [b]
      let a :: rest := bytes | throw "missing probe byte"
      match probe a rest with
      | .incomplete =>
        let (index, next) ← walk depth bytes table
        table := next
        row := row.push (Int.ofNat index)
      | .scalar n v =>
        unless n == bytes.length && v == table.nextScalar do
          throw s!"unexpected scalar {v} at {bytes}"
        table := {table with nextScalar := if v == 0xd7ff then 0xe000 else v + 1}
        row := row.push 0
      | .invalid n =>
        unless 0 < n && n ≤ 3 && n == max 1 prior.length do
          throw s!"unexpected error width {n} at {bytes}"
        row := row.push (-Int.ofNat n)
    table := {table with tested := table.tested + row.size}
    if let some index := table.rows.findIdx? (· == row) then
      return (index + 1, table)
    return (table.rows.size + 1, {table with rows := table.rows.push row})

def transitions (depth : Nat) : Except String Table := do
  let (root, table) ← walk depth [] {}
  unless root == table.rows.size && table.nextScalar == 0x110000 &&
      table.tested == 17652 * 256 do
    throw s!"incomplete UTF-8 table: {root} {table.nextScalar} {table.tested}"
  return table

end HoiminOracle.BaselineOutput.Utf8
