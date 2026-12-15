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
  revision: 391401cc10ca341175563553091b3f70e2150ff0
  working_tree: clean
  sha256: ac87050b222fdc959cd450a5ba317ee0fa72ae06ce070cc349a857866048f9a1
- id: replay
  resource: ../../../crates/hoimin-core/tests/lean_top_budget_projection_oracle.rs
  revision: 15b34d1f647df1f6b8a7310ef6108209e77148cd
  working_tree: clean
  sha256: 2bb567e79e20e565be8de405e32092266d0f5b43f53bb2cb0a103cc2069f42a0
- id: gate
  resource: ../../../formal/HoiminOracle/HoiminOracle/VerifyBudgetGate.lean
  revision: 391401cc10ca341175563553091b3f70e2150ff0
  working_tree: clean
  sha256: 94cffa09d873beb1d23c17db317848ecc7f63512a6f5fa541c5358a794ccfdd1
- id: gate-itf
  resource: ../../../formal/HoiminOracle/HoiminOracle/VerifyBudgetITF.lean
  revision: 391401cc10ca341175563553091b3f70e2150ff0
  working_tree: clean
  sha256: 4d3a5b22bcea8324a2739199a6ccbd8f41393e7421d83b31784b2f0a67117806
- id: gate-rust
  resource: ../../../crates/hoimin-core/tests/machine/quint_verify_budget.rs
  revision: 391401cc10ca341175563553091b3f70e2150ff0
  working_tree: clean
  sha256: 87cca4731f8a6a20cacbb9c459ff30b8b6b8ab8bed18fb00d5e9405b0e6979bb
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
`usize`.[^replay]

# When analysis can start

The Lean theorem `Gate.analysis_order` applies the translated contracts to
the observed remaining budget. On any finite path reaching analysis, the
only accepted input is the observation if the budget suffices. A shortfall
also requires a subsequent warning acknowledgement. Duplicate and retired
callbacks preserve the state. Once cancellation, deadline or failure closes
the gate, no callback can reopen it.[^gate][^refinement]

The Lean and Rust replays use the same Quint traces. The Lean checker
requires coverage of every enabled input from every reachable gate state
for the fixture with 30 selections, one worker, a 17-second baseline and
four remaining durations. Rust exercises the public transition function.
This gives evidence for those histories only. The gate theorem neither
proves the Rust event loop nor guarantees that a callback will arrive.[^gate-itf][^gate-rust]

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
[^record]: [Adoption evidence and review record](../work/reports/2026-10-19-issue-999-creusot-adoption.md).
