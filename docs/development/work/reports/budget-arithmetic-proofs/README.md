# Issue #999 durable evidence archive

Start with the [adoption report](../2026-10-19-issue-999-creusot-adoption.md).
`records/` preserves the task briefs, reports, independent reviews, controller
progress and integration handoffs. `records/progress.md` preserves every
controller `Ruling:` and its recorded cost; earlier failed attempts retain their
original classification. These copies preserve historical wording, including
then-pending checks and original scratch paths. The adoption report gives the
outcome at the time of integration.

`evidence/task-N.tar.gz` preserves the actual logs, summaries, generated proof
artifacts and measurement sidecars for that task. Extract into a separate
directory with `tar -xzf evidence/task-N.tar.gz -C DESTINATION`; its top-level
`task-N/` maps to the original task evidence directory. Task 2 maps to the
original `evidence/task-2/`. Task 4 includes native warm/cold acceptance and the
failed cold/Windows attempts, separate from local ARM development runs.
Use the [original archive](https://github.com/HayaoSuzuki/hoimin/tree/1e6200d71237c6e445f337babf02f5f0354b610f/docs/superpowers/reports/issue-999)
to verify `SHA256SUMS`. The manifest covers the original Markdown files, whose
links changed when the documentation moved. The evidence files here retain
their original bytes. Absolute paths in logs refer to the original environment.

The [proof guide at adoption](https://github.com/HayaoSuzuki/hoimin/blob/1e6200d71237c6e445f337babf02f5f0354b610f/formal/creusot/README.md)
describes the tools that produced this evidence. Current checks are documented
in [budget projection](../../../knowledge/budget-projection.md).
Review generated content and applicable upstream licenses before repackaging
proof artifacts. See
[licensing](../../../../user/about/licensing.md#creusot-verification-dependencies).

`evidence/task-5-final-ci.tar.gz` preserves the final hosted CI collection under
`task-5-final-ci/`: current-source native warm/cold artifacts, full job logs,
run metadata, and failed and repaired native platform runs. It complements the
earlier Task 5 snapshots rather than replacing them. `records/task-5-fix1-review.md`
retains its then-pending native Windows finding; the adoption report records the
latest disposition. The progress ledger preserves all seven controller Rulings.

`evidence/task-5-final-validation.tar.gz` contains the focused documentation/OKF
logs and preparation/validation scripts under `task-5-final-validation/`. The
[final acceptance report](records/task-5-final-acceptance-report.md) records their
results and the final native acceptance, with whole-branch review still pending.

The [final whole-branch review](records/final-review.md) and
[controller dispositions](records/final-controller-dispositions.md) close the
review stage without a fix wave. The updated ledger preserves all seven Rulings
and all six declined-to-judge dispositions. `evidence/final-publication/` preserves
the live branch-rule observation and focused bookkeeping validation. PR
publication and ordinary fresh CI were subsequent controller actions at this
October 19 pre-publication snapshot; Issue #999 and its linked PR carry live status.
