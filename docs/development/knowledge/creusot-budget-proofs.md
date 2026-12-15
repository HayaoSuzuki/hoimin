---
type: Contract
title: Production budget arithmetic proofs
description: Shared production bodies, full typed input domains, fresh three-target proofs and their limits.
status: draft
sources:
- id: guide
  resource: ../../../formal/creusot/README.md
  revision: 391401cc10ca341175563553091b3f70e2150ff0
  working_tree: clean
  sha256: 1ad31b64114c64cb126eebd6f01bad11c056aead5e5fbf845a8b2edbe3662590
- id: manifest
  resource: ../../../formal/creusot/obligations.json
  revision: 15b34d1f647df1f6b8a7310ef6108209e77148cd
  working_tree: clean
  sha256: 529afb6307b2d09eccef2267a471a4d9cd41ee491aa632720ce5abc49b0e95a3
- id: runner
  resource: ../../../tools/verify_creusot.py
  revision: 15b34d1f647df1f6b8a7310ef6108209e77148cd
  working_tree: clean
  sha256: cd6a9179bd5df1ab00817f364e57fcb86e1a0fc97f241ab1bb29e6e5b188b2b5
- id: refinement
  resource: ../../../formal/HoiminOracle/HoiminOracle/TopBudgetRefinement.lean
  revision: 391401cc10ca341175563553091b3f70e2150ff0
  working_tree: clean
  sha256: e1858224487348ab01e22c72fbda09106892ceb7760d0b9d92ba5acb81d34342
- id: comparison
  resource: ../../../formal/HoiminOracle/TopBudgetProjectionAuditMain.lean
  revision: 7348a0dfd2bdb91067cdb60b238c308212df8749
  working_tree: clean
  sha256: 87e92e6277c3a7d22deb7070b0a5e5c7e02afec112257d90c64dad42d69f3940
- id: replay
  resource: ../../../crates/hoimin-core/tests/lean_top_budget_projection_oracle.rs
  revision: 3e86390571533262ca7246c436fc6af729e13409
  working_tree: clean
  sha256: e4e0272af7b15a06f63269f6d5dea0f6a76c65262e42d61ed006403bbeda0105
- id: gate
  resource: ../../../formal/HoiminOracle/HoiminOracle/VerifyBudgetGate.lean
  revision: 3e86390571533262ca7246c436fc6af729e13409
  working_tree: clean
  sha256: 48df52afb12d409652db8d26129baf5818552eec2d2931708d8d9d140f8f6e21
- id: gate-itf
  resource: ../../../formal/HoiminOracle/HoiminOracle/VerifyBudgetITF.lean
  revision: bc937f4b8f24d17aa924120137656af278e848d6
  working_tree: clean
  sha256: dd20e149194d3dbb2e0e041b91c44ec0ae5f2f66ebf0777bd85e3a49bc084162
- id: gate-rust
  resource: ../../../crates/hoimin-core/tests/machine/quint_verify_budget.rs
  revision: c5fa0371d6d4321f19c84d7c352fe7ad4c599f95
  working_tree: clean
  sha256: d2a037995101c50a1d9cebe39edb20e78a3fce89fde204fa5550eb1f3d5f1546
- id: restoration
  resource: ../../../formal/HoiminOracle/HoiminOracle/BaselineRestoration.lean
  revision: 7348a0dfd2bdb91067cdb60b238c308212df8749
  working_tree: clean
  sha256: d5b38a8df4b13a7f78e8ad36c429b9b812813b809273c6bb0e84f746a745c561
- id: restoration-itf
  resource: ../../../formal/HoiminOracle/HoiminOracle/BaselineRestorationITF.lean
  revision: bc937f4b8f24d17aa924120137656af278e848d6
  working_tree: clean
  sha256: 82d7d887a6bd2c02c2502e1d360fcaea1a7ca89a3a5cc96d54e0369853ed25ad
- id: restoration-rust
  resource: ../../../crates/hoimin-core/tests/machine/quint_baseline.rs
  revision: 7348a0dfd2bdb91067cdb60b238c308212df8749
  working_tree: clean
  sha256: 969a4b4b393afc6a8902c89d54705b4e81e3747a5b4b1786c5ca298b17a85100
- id: trace
  resource: ../../../formal/HoiminOracle/HoiminOracle/TransitionTrace.lean
  revision: 03448de102d991d5461d4a75eb6bae4f4956d5d1
  working_tree: clean
  sha256: ea72a357da88600d03853d7f4ba307685e43d195dafe1d6622bb13fb5e9afa12
- id: overlap
  resource: ../../../formal/HoiminOracle/HoiminOracle/BudgetOverlap.lean
  revision: c5fa0371d6d4321f19c84d7c352fe7ad4c599f95
  working_tree: clean
  sha256: 4e44ba141d2e019d38d4514201b53cc7dab74b77a0fab083dc538faab1217d24
- id: graph
  resource: ../../../formal/HoiminOracle/HoiminOracle/BudgetOverlapGraph.lean
  revision: bc937f4b8f24d17aa924120137656af278e848d6
  working_tree: clean
  sha256: da157ebfad939ff3b5f25399cbff691e68016d691bf6507e4c07bafcbd004d7d
- id: boundary
  resource: ../../../crates/hoimin-core/tests/machine/lean_budget.rs
  revision: 3e86390571533262ca7246c436fc6af729e13409
  working_tree: clean
  sha256: 619104329e715645fce2e0b85a69e8fe416d4c9625397148b371d6b9cc41b0cb
- id: schema
  resource: ../../../crates/hoimin-core/tests/support/top_budget.rs
  revision: 3e86390571533262ca7246c436fc6af729e13409
  working_tree: clean
  sha256: c71c9ae84df52bd18d9158438d88176925ca62f5041d10a2a884af688e582b45
- id: completion
  resource: ../../../formal/HoiminOracle/HoiminOracle/CompletionRefinement.lean
  revision: c5fa0371d6d4321f19c84d7c352fe7ad4c599f95
  working_tree: clean
  sha256: b01841cf319a0692cc9a542dde364a2ad0e1c1766ae8ba0abde5a0e9fbe2f04d
- id: ledger
  resource: ../../../formal/HoiminOracle/HoiminOracle/CompletionLedger.lean
  revision: c5fa0371d6d4321f19c84d7c352fe7ad4c599f95
  working_tree: clean
  sha256: 3237aa69875128c26bb827f0c8f554b3d20da55c7a43353ef382db63b8f16e43
- id: simulation
  resource: ../../../formal/HoiminOracle/HoiminOracle/BudgetCompletionProofs.lean
  revision: c5fa0371d6d4321f19c84d7c352fe7ad4c599f95
  working_tree: clean
  sha256: f08dbcb9f95a0940cdb8f8a21b996d55f91740b8026941189ea212550e94e3cf
- id: completion-rust
  resource: ../../../crates/hoimin-core/src/machine/quint_completion.rs
  revision: c5fa0371d6d4321f19c84d7c352fe7ad4c599f95
  working_tree: clean
  sha256: b10403f442e3727fbaf6c42abd8a193f7b067c80e60efbe17575e16e800c3368
- id: completion-trace
  resource: ../../../formal/HoiminOracle/HoiminOracle/CompletionTrace.lean
  revision: c5fa0371d6d4321f19c84d7c352fe7ad4c599f95
  working_tree: clean
  sha256: 79b9393af0f162c9c0c56cfaad0a1b5bb65907316e7c3f1a69b828a27e665591
- id: record
  resource: ../work/reports/2026-10-19-issue-999-creusot-adoption.md
  revision: fb89c55c1ab6b851302f36d0fef7fd9f7697655a
  working_tree: modified
  sha256: 87f7e3fa2c550ea837a699675f8d3d0571c1762747c329df2f9671b6aa1b1cb6
---

# Production implementation and contract

`hoimin-budget-math` owns duration value types, automatic timeout and top-budget
projection. Core and CLI use those same types and function bodies. Conditional
Creusot imports, models and attributes add proof obligations without replacing
the runtime arithmetic. Stable Rust 1.99.0 and ordinary all-features builds need
no proof tools.[^guide]

The contracts cover mathematical ceiling for waves, both auto-timeout saturation
steps and its floor, Fixed/Auto selection, duration-product saturation including
u128 overflow, exact nanosecond reconstruction, strict shortfall, input
preservation and positive-duration invariants. They quantify over all public
`usize`, positive jobs, `Duration` and positive fixed-duration inputs. The public
projection accepts manually constructed field combinations.[^manifest]

# Agreement with the Lean projection

For positive jobs and the production duration units and maximum,
`Creusot.satisfies_iff` proves that the translated postconditions uniquely
determine all eight fields and the shortfall decision. It applies to
arbitrary natural-number inputs under those premises. Rust supplies
representable counts and durations.[^refinement]

The Lean audit compares the translated clauses' source strings and three
duration definitions against the Creusot manifest. The Rust proof runner
checks the manifest against the production code. Reviewers must still
check that the Lean propositions express the meaning of the Pearlite
clauses.[^comparison][^runner][^refinement]

The Rust replay compares every field and the warning on the selected
fixtures. A 32-bit host skips inputs whose selection count does not fit
`usize`.[^replay][^schema]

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

The Lean theorem `Gate.analysis_order` applies the translated contracts to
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

# Proof execution and trust

The required Linux job generates and proves `x86_64-unknown-linux-gnu`,
`aarch64-apple-darwin` and `x86_64-pc-windows-msvc` separately and sequentially.
Each run verifies pinned tools, effective project configuration, source contracts,
nonempty fresh Coma and final named goal results. Saved strategies guide new
solver runs; `--no-cache --replay` does not reuse successful answers. Final
unproved goals, missing tools, timeouts and unintended skips fail CI.[^runner]

The trust boundary includes official Rust/Creusot standard-library specifications,
compiler, Why3/Why3find and Z3/CVC5. Hoimin adds no trusted code, external
specification or assumption to close a goal. Each solver has a 30-second wall
limit and 2-GiB address-space cap; two solvers may run concurrently. The complete
CI job, including setup, has 30 minutes. Address space and observed process RSS
are distinct from an aggregate environment memory limit.[^guide]

# Evidence and maintenance

Native Linux x86_64 source `41c888f5`, run `39191762043`, passed both a 240-second
warm job and a 942-second genuine cold job, with 25 generated files and 59 goals
per target. At current proof source `5033e1bb`, run `39197995202` passed warm
in 247 setup-inclusive seconds and genuinely cold in 693 seconds. Both freshly
proved the same three targets, 25 files / 59 goals / 25 strategies each, without
source-span warnings. Five compiling arithmetic/equality mutations failed the
corresponding goals. The adoption record preserves exact revisions, failures,
repair costs, local ARM measurements, integration results and review
dispositions. Native non-Linux run `39202749924` at `312be2c4` passed all nine
jobs, including the repaired lifecycle adapter. Earlier Windows failures remain
failed evidence; the intermittent Job Object readiness cause is unproven.[^record]

Follow the [proof guide](../../../formal/creusot/README.md) for regeneration, replay,
strategy repair and pinned upgrades. Recheck source inventories, sensitivity,
normal builds, licenses, SBOMs, sdist and wheel inputs after relevant changes.
Absolute source spans resolve against the live proof checkout; regenerate for a
new path. Archived warnings from older relative-span runs remain historical
evidence.[^guide]

# Exclusions

These proofs do not establish BudgetLedger transitions, reservation ownership,
I/O, persistence, scheduling, OS timing, serialization or unsupported targets.
The projection remains warning-only. Lean model proofs, implementation corpus
correspondence, runtime contracts and native process tests retain their separate
roles; a proof of the arithmetic does not replace those checks.[^guide]

[^guide]: [Proof and maintenance guide](../../../formal/creusot/README.md).
[^manifest]: [Required contracts and goals](../../../formal/creusot/obligations.json).
[^runner]: [Fresh proof runner](../../../tools/verify_creusot.py).
[^refinement]: [Contract translation and equivalence proof](../../../formal/HoiminOracle/HoiminOracle/TopBudgetRefinement.lean).
[^comparison]: [Lean manifest and corpus checks](../../../formal/HoiminOracle/TopBudgetProjectionAuditMain.lean).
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
[^record]: [Adoption evidence and review record](../work/reports/2026-10-19-issue-999-creusot-adoption.md).
