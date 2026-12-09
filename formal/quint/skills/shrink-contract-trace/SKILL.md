---
name: shrink-contract-trace
description: Use when a Hoimin Quint Connect replay reports a model-to-implementation mismatch and a shorter ITF trace would help reproduce or diagnose it.
---

# Shrink a failing contract trace

Begin with a reproducible state mismatch. Preserve the original ITF and prefer the
prefix through the first mismatch. Try deleting intermediate operations when that
prefix still obscures the cause or is expensive to replay.

## Capture the failure

1. Identify the model module, initializer, scheduler, seed, backend, and driver
   that produced the mismatch. Record the first failing operation, its inputs,
   the observed fields, and the expected and actual values. Diagnose generator
   errors, timeouts, driver exceptions, and cleanup failures before shrinking.
   For a Quint invariant violation, examine the model counterexample directly.
2. Keep the raw ITF in a scratch directory. A Python Quint Connect `run()` that
   raises `StateMismatchError` exposes `artifact_path` and `prefix_artifact_path`
   when it saves those artifacts. For a Rust driver, regenerate the recorded
   scenario with the repository-pinned Quint, the original settings, `--mbt`,
   and `--out-itf`. Inspect the saved operation data. A tagged state variable
   such as `dispatch` carries driver commands, and `mbt::nondetPicks` carries
   simulation choices. The committed `formal/quint/traces` corpus primarily
   records expected model states and is checked for freshness by
   `tools/verify_quint.py`.
3. Replay the saved history with the original selectors and comparison. Use a
   fresh driver and workspace for every replay. When adapting a Rust failure
   for Python, keep the real Hoimin entry point and demonstrate the same
   mismatch on the full history before attempting a reduction. Preserve the
   Rust replay as the evidence when that correspondence cannot be established.

## Shorten and verify

- Try the prefix first. It retains the original initial state and each
  transition through the failure. For intermediate deletions, evaluate the
  retained operations in Quint to obtain new expected states. Deleting states
  from the JSON would leave expectations computed through the removed actions.
- Use `quint-connect-py` in an isolated development environment. Version
  `0.4.0` supports the Quint `0.35.0` used by this checkout. In
  `ShrinkModel.operation`, map initialization and each recorded operation to a
  deterministic Quint expression. Preserve arguments, `oneOf()` picks, and
  eligibility guards. Use the same observation selector and comparison as the
  original replay.
- Save the prefix before attempting further reduction, and write the result to
  a new ITF. Set `max_attempts` and use an external time limit for the session.
  Each candidate can launch `quint test` and open a fresh driver. Pass the
  pinned Quint executable or a bounded launcher that accepts `test`. The
  repository's `formal/quint/connect/bin/quint` shim accepts `run` only.
- Replay the result and check the final operation, the differing fields, and
  the failure's meaning. When a healthy control is available, replay the same
  ITF with it and check that it passes. If the bounded search finds no shorter
  candidate, keep the first-mismatch prefix as the working reproducer. Report
  the original and retained transition counts and the search limit. Keep any
  regression fixture separate from the generated corpus and verify it through
  the affected test's usual entry point.

## Hoimin example

Regenerate the concatenated-frame scenario from the repository root using the
pinned Node and Quint toolchain. This command captures the model history. The
driver replay exposes the skipped-read mismatch.

```sh
trace_dir=$(mktemp -d)
formal/quint/node_modules/.bin/quint run formal/quint/report_archive_connect.qnt \
  --main=ReportArchiveConnect --init=init --step=concatenatedStep --backend=typescript \
  --seed=1172 --max-steps=12 --max-samples=4 --invariant=Safety --mbt \
  --out-itf="$trace_dir/report-archive.itf.json"
```

The Rust replay is in `formal/quint/connect/src/report_archive.rs`. For this
fixture, a Python adapter can feed the two-frame report to `hoimin progress`
as both input paths and observe whether the input rows are usable. The recorded
commands `Init`, `Prepare(index)`, `Advance`, and `ReadArchive` map to `init`,
`prepare(index)`, `advance`, and `observe`. Supply that mapping as
`report_operation` and the adapter's context factory as `report_driver_context`
in the call below. Set `trace_dir` to the scratch directory as a `Path`.

```python
from quint_connect import Backend, ShrinkModel, shrink

shrink(
    trace_dir / "report-archive.itf.json",
    trace_dir / "report-archive-shortened.itf.json",
    driver_context=report_driver_context,
    model=ShrinkModel(
        "formal/quint/report_archive_connect.qnt",
        main="ReportArchiveConnect",
        operation=report_operation,
        quint="formal/quint/node_modules/.bin/quint",
        backend=Backend.TYPESCRIPT,
    ),
    action_path=("dispatch",),
    state_path=("verdict",),
    max_attempts=20,
)
```

The skipped-read control reports `ReadArchive`, with expected verdict `1` and
observed verdict `0`. Its first-mismatch prefix has eight transitions. Both
frames must be admitted and decoded before observation, so all eight are needed
in this case.
