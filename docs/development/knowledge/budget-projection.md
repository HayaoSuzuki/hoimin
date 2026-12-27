---
type: Contract
title: Budget projection and warning order
description: How the run machine uses the projected timeout, what Lean proves, and which Rust paths the fixtures exercise.
status: draft
sources:
- id: duration
  resource: ../../../crates/hoimin-core/src/config/duration.rs
  revision: fdf299604cc995ef4c501670104b4ee52eb04cbd
  working_tree: clean
  sha256: 5cee9eb7c2c2df43c609eae187b9b9a67abbfef1c421565c85869354feca96f9
- id: projection
  resource: ../../../crates/hoimin-core/src/budget_projection.rs
  revision: fdf299604cc995ef4c501670104b4ee52eb04cbd
  working_tree: clean
  sha256: cc6ebd861f76c39a25b33daa6e77061b349a2719e5ccdd8510bfae28ac3f8f4e
- id: arithmetic
  resource: ../../../crates/hoimin-core/tests/budget_arithmetic.rs
  revision: fdf299604cc995ef4c501670104b4ee52eb04cbd
  working_tree: clean
  sha256: f92e838e55c26b892c01ef6c65f2aef3bf7a500f318a1dbfcef0b7fb40a53f27
- id: serialization
  resource: ../../../crates/hoimin-core/tests/timeout_serialization.rs
  revision: fdf299604cc995ef4c501670104b4ee52eb04cbd
  working_tree: clean
  sha256: 528848a743af474a2a15cbb9b110b7bd6a89df04e3d151fbe7a5d43c12856705
- id: refinement
  resource: ../../../formal/HoiminOracle/HoiminOracle/TopBudgetRefinement.lean
  revision: fdf299604cc995ef4c501670104b4ee52eb04cbd
  working_tree: clean
  sha256: b6786912cd1de391af725e623bf381192651434fb8322f3fd7791404bace853b
- id: comparison
  resource: ../../../formal/HoiminOracle/HoiminOracle/Cli/TopBudgetProjectionAuditMain.lean
  revision: fdf299604cc995ef4c501670104b4ee52eb04cbd
  working_tree: clean
  sha256: 3b60e34335aa30e01627ecfe80443f61175d4385574846389e44757e3c83b0f3
- id: replay
  resource: ../../../crates/hoimin-core/tests/lean_top_budget_projection_oracle.rs
  revision: fdf299604cc995ef4c501670104b4ee52eb04cbd
  working_tree: clean
  sha256: 99712054a17952ee269e4cb752fe1188c1ea35cc5ed4d2762263f3128cad03c8
- id: gate
  resource: ../../../formal/HoiminOracle/HoiminOracle/VerifyBudgetGate.lean
  revision: fdf299604cc995ef4c501670104b4ee52eb04cbd
  working_tree: clean
  sha256: b50d38f6e8dac95b6738e6087e07da33887d034d0553cd115e1283e320c1f808
- id: gate-itf
  resource: ../../../formal/HoiminOracle/HoiminOracle/VerifyBudgetITF.lean
  revision: fdf299604cc995ef4c501670104b4ee52eb04cbd
  working_tree: clean
  sha256: dd20e149194d3dbb2e0e041b91c44ec0ae5f2f66ebf0777bd85e3a49bc084162
- id: gate-rust
  resource: ../../../crates/hoimin-core/tests/machine/quint_verify_budget.rs
  revision: fdf299604cc995ef4c501670104b4ee52eb04cbd
  working_tree: clean
  sha256: d2a037995101c50a1d9cebe39edb20e78a3fce89fde204fa5550eb1f3d5f1546
- id: restoration
  resource: ../../../formal/HoiminOracle/HoiminOracle/BaselineRestoration.lean
  revision: fdf299604cc995ef4c501670104b4ee52eb04cbd
  working_tree: clean
  sha256: d5b38a8df4b13a7f78e8ad36c429b9b812813b809273c6bb0e84f746a745c561
- id: restoration-itf
  resource: ../../../formal/HoiminOracle/HoiminOracle/BaselineRestorationITF.lean
  revision: fdf299604cc995ef4c501670104b4ee52eb04cbd
  working_tree: clean
  sha256: 82d7d887a6bd2c02c2502e1d360fcaea1a7ca89a3a5cc96d54e0369853ed25ad
- id: restoration-rust
  resource: ../../../crates/hoimin-core/tests/machine/quint_baseline.rs
  revision: fdf299604cc995ef4c501670104b4ee52eb04cbd
  working_tree: clean
  sha256: 969a4b4b393afc6a8902c89d54705b4e81e3747a5b4b1786c5ca298b17a85100
- id: trace
  resource: ../../../formal/HoiminOracle/HoiminOracle/TransitionTrace.lean
  revision: fdf299604cc995ef4c501670104b4ee52eb04cbd
  working_tree: clean
  sha256: c545600f5f15797c2f23d5b8b9832091965b5ddcebc8bf35e1324d0242751c2c
- id: overlap
  resource: ../../../formal/HoiminOracle/HoiminOracle/BudgetOverlap.lean
  revision: fdf299604cc995ef4c501670104b4ee52eb04cbd
  working_tree: clean
  sha256: 2fa719d1c9f928e33ca9370d021de5cea35c005d92b61c13a3830d27aec1fa3d
- id: graph
  resource: ../../../formal/HoiminOracle/HoiminOracle/BudgetOverlapGraph.lean
  revision: fdf299604cc995ef4c501670104b4ee52eb04cbd
  working_tree: clean
  sha256: da157ebfad939ff3b5f25399cbff691e68016d691bf6507e4c07bafcbd004d7d
- id: boundary
  resource: ../../../crates/hoimin-core/tests/machine/lean_budget.rs
  revision: fdf299604cc995ef4c501670104b4ee52eb04cbd
  working_tree: clean
  sha256: 619104329e715645fce2e0b85a69e8fe416d4c9625397148b371d6b9cc41b0cb
- id: schema
  resource: ../../../crates/hoimin-core/tests/support/top_budget.rs
  revision: fdf299604cc995ef4c501670104b4ee52eb04cbd
  working_tree: clean
  sha256: c71c9ae84df52bd18d9158438d88176925ca62f5041d10a2a884af688e582b45
- id: completion
  resource: ../../../formal/HoiminOracle/HoiminOracle/CompletionRefinement.lean
  revision: fdf299604cc995ef4c501670104b4ee52eb04cbd
  working_tree: clean
  sha256: b01841cf319a0692cc9a542dde364a2ad0e1c1766ae8ba0abde5a0e9fbe2f04d
- id: ledger
  resource: ../../../formal/HoiminOracle/HoiminOracle/CompletionLedger.lean
  revision: fdf299604cc995ef4c501670104b4ee52eb04cbd
  working_tree: clean
  sha256: 3237aa69875128c26bb827f0c8f554b3d20da55c7a43353ef382db63b8f16e43
- id: simulation
  resource: ../../../formal/HoiminOracle/HoiminOracle/BudgetCompletionProofs.lean
  revision: fdf299604cc995ef4c501670104b4ee52eb04cbd
  working_tree: clean
  sha256: f08dbcb9f95a0940cdb8f8a21b996d55f91740b8026941189ea212550e94e3cf
- id: completion-rust
  resource: ../../../crates/hoimin-core/src/machine/quint_completion.rs
  revision: fdf299604cc995ef4c501670104b4ee52eb04cbd
  working_tree: clean
  sha256: b10403f442e3727fbaf6c42abd8a193f7b067c80e60efbe17575e16e800c3368
- id: completion-trace
  resource: ../../../formal/HoiminOracle/HoiminOracle/CompletionTrace.lean
  revision: fdf299604cc995ef4c501670104b4ee52eb04cbd
  working_tree: clean
  sha256: 79b9393af0f162c9c0c56cfaad0a1b5bb65907316e7c3f1a69b828a27e665591
---

# Budget projection in Rust

`hoimin-core` checks that a fixed mutant timeout is positive when constructing
or deserializing it. An automatic timeout is twice the baseline plus one
second, with a floor of five seconds. Overflow saturates at `Duration::MAX`.
The CLI and the run machine share these types and the automatic timeout
function.[^duration][^serialization]

The projection divides the selected count by the positive worker count,
rounding up to get the number of waves. Multiplying the timeout by the
wave count gives the projected capacity, capped at `Duration::MAX`.
The machine warns only when capacity exceeds the observed remaining time.
Equality permits analysis without a warning.[^projection][^gate-rust]

# Agreement with the Lean projection

`Specification.Satisfies` states the equations over natural numbers in
nanoseconds. With positive jobs and the production duration units and
maximum, `Specification.satisfies_iff` proves that these equations uniquely
determine the eight projection fields and the shortfall decision.
The closed form uses ceiling division and bounds the exact product.
The executable Lean model computes the same result with its own rounding
and saturation operations.[^refinement]

The Lean audit checks the generated cases and exercises deliberately
incorrect variants. Rust compares each projected field and the result of
`is_shortfall` with the corpus. A 32-bit host skips cases whose selection
count exceeds `usize`.[^comparison][^replay][^schema]

`Gate.observation_boundary` relates the first observation to a previously
computed capacity for any new remaining duration. Rust exercises eight top
and seven sample configurations through the public run machine. Each uses
the fixture reading, equality and each representable adjacent nanosecond.
The requested count exceeds the selected count, and nonempty ranked inputs
repeat an ID. Cases include one and four workers, fixed and automatic
timeouts, and adjacent values at saturation. These are synthetic events.
Four large-count cases remain arithmetic-only because they would require
billions of IDs. Empty selection is valid for top only.[^gate][^boundary]

# When analysis can start

After a successful baseline, worker reset and output acknowledgement
may arrive in either order. Exactly one successful reset releases the
next request. Ordinary and explicit ID runs start analysis. Top and sample
runs request a budget observation. The restoration traces exercise both
orders, rejection, interruption and failure in all four modes.[^restoration][^restoration-itf][^restoration-rust]

The Lean theorem `Gate.analysis_order` applies the projection equations to
the observed remaining budget. On any finite path reaching analysis, the
only accepted input is the observation if the budget suffices. A shortfall
also requires a subsequent warning acknowledgement. Duplicate and retired
callbacks preserve the state. Once cancellation, deadline or failure closes
the gate, no callback can reopen it.[^gate][^refinement]

The Lean and Rust replays use the same Quint traces. The Lean checker
requires coverage of every enabled input from every reachable gate state
for the fixture with 30 selections, one worker, a 17-second baseline and
four remaining durations.[^gate-itf][^trace]

`Overlap.analysis_order` preserves the warning rule when the baseline
output is still pending. Acknowledging it leaves any warning pending.
Each accepted input increases a rank bounded by three. Rejected inputs
preserve both the budget state and baseline output status.[^overlap]

For the same four durations, Lean generates 35 states and 218 transitions.
Rust checks every accepted order and retries rejected callbacks at each
prefix for top and sample selection. The graph includes failure of the
baseline output while waiting for an observation or a warning. The proof
covers the model. Replay checks the public Rust transition on this finite
fixture. Eventual callback delivery remains an assumption.[^graph][^gate-rust]

# How the machine distinguishes outstanding callbacks

The Lean completion model treats allocation and registration as one
operation. The theorem `Completion.history` proves that the compressed
ledger and a full journal give the same replies on any finite sequence
of modeled commands. Retirement preserves the difference between a late
callback and a duplicate, including after a subsequent gap closes.
The cleanup predicate requires a permutation of a duplicate-free request.
These proofs apply to the modeled ledger operations.[^ledger][^completion]

For an ordered reset with the baseline report still pending,
`simulate_handoff` and `simulate_step` connect the observation and warning
protocol to that ledger. They assume a positive first ID and room for
four IDs. The ledger covers the baseline report, worker reset, budget
observation and optional warning. The successor request falls outside
the slice. The Rust overlap test compares its ID offset, gap count and
retries of the completed reset on every accepted path.[^simulation][^graph][^gate-rust]

The internal Rust adapter checks allocation exhaustion from a synthetic
completed prefix. It replays both Lean and Quint histories. The Lean
checker also compares the full journal's set of completed IDs against
Quint and exercises seven corrupt histories.[^completion-rust][^completion-trace]

# Verification scope

The Lean theorems apply to the models. Corpus replay and Rust property tests
check the production functions on finite inputs, including the equality
boundary, overflow of the intermediate product and the largest representable
duration. They do not establish the equivalence of the Rust implementation
on every target or input. The projection predicts a possible shortfall and
does not guarantee a wall-clock completion time.[^arithmetic][^replay][^refinement]

Follow the [focused checks](../guides/contributing.md#budget-projection-and-timeout-checks)
when changing the implementation or fixtures.

[^duration]: [Timeout construction and automatic timeout](../../../crates/hoimin-core/src/config/duration.rs).
[^projection]: [Budget projection and shortfall](../../../crates/hoimin-core/src/budget_projection.rs).
[^arithmetic]: [Arithmetic properties and boundary tests](../../../crates/hoimin-core/tests/budget_arithmetic.rs).
[^serialization]: [Timeout JSON tests](../../../crates/hoimin-core/tests/timeout_serialization.rs).
[^refinement]: [Projection equations and equivalence proof](../../../formal/HoiminOracle/HoiminOracle/TopBudgetRefinement.lean).
[^comparison]: [Lean corpus and sensitivity checks](../../../formal/HoiminOracle/HoiminOracle/Cli/TopBudgetProjectionAuditMain.lean).
[^replay]: [Public Rust projection replay](../../../crates/hoimin-core/tests/lean_top_budget_projection_oracle.rs).
[^gate]: [Budget observation and acknowledgement order](../../../formal/HoiminOracle/HoiminOracle/VerifyBudgetGate.lean).
[^gate-itf]: [Trace comparison and coverage](../../../formal/HoiminOracle/HoiminOracle/VerifyBudgetITF.lean).
[^gate-rust]: [Public transition replay](../../../crates/hoimin-core/tests/machine/quint_verify_budget.rs).
[^restoration]: [Reset and output order](../../../formal/HoiminOracle/HoiminOracle/BaselineRestoration.lean).
[^restoration-itf]: [Restoration schedules](../../../formal/HoiminOracle/HoiminOracle/BaselineRestorationITF.lean).
[^restoration-rust]: [Four selection modes in Rust](../../../crates/hoimin-core/tests/machine/quint_baseline.rs).
[^trace]: [Shared snapshot and coverage checks](../../../formal/HoiminOracle/HoiminOracle/TransitionTrace.lean).
[^overlap]: [Combined order and progress proofs](../../../formal/HoiminOracle/HoiminOracle/BudgetOverlap.lean).
[^graph]: [Transition graph generator](../../../formal/HoiminOracle/HoiminOracle/BudgetOverlapGraph.lean).
[^boundary]: [Projection boundaries through the run machine](../../../crates/hoimin-core/tests/machine/lean_budget.rs).
[^schema]: [Shared corpus validation](../../../crates/hoimin-core/tests/support/top_budget.rs).
[^completion]: [Completion journal correspondence](../../../formal/HoiminOracle/HoiminOracle/CompletionRefinement.lean).
[^ledger]: [Ledger operations and cleanup validation](../../../formal/HoiminOracle/HoiminOracle/CompletionLedger.lean).
[^simulation]: [From budget callbacks to ledger operations](../../../formal/HoiminOracle/HoiminOracle/BudgetCompletionProofs.lean).
[^completion-rust]: [Internal Rust ledger replay](../../../crates/hoimin-core/src/machine/quint_completion.rs).
[^completion-trace]: [Quint history checker and negative controls](../../../formal/HoiminOracle/HoiminOracle/CompletionTrace.lean).
