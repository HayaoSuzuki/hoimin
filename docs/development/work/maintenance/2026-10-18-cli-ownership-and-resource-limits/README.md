# Evidence archive

The Task1–10 reports and reviews preserve the decisions made during the work.
Their original task status, initial failures and controller
measurement corrections remain intact. `execution-ledger.md` captures all rulings
and historical progress through final review. Later ledger entries supersede
earlier pending states and the incorrect initial checker-success claim.
`final-review.md` records independent whole-branch approval; `completion.md`
records controller adjudication and completion checks.

`probes/` contains bounded reproduction drivers; `observations/` contains raw
observations and the pinned input inventory. No upstream source files, binaries
or environment trees are archived. Run [fetch-analysis-inputs.py](../../../performance/probes/fetch-analysis-inputs.py)
from the repository root with `--work-dir` pointing to a fresh directory
outside Cargo's build tree. Compare its input bytes and SHA-256 values with
the archived inventory before reproducing the probes. Commands and binary identities are in the reports
and observations; script defaults alone do not identify the recorded experiment.

Run `shasum -a 256 -c SHA256SUMS` from this directory to verify the files
as published here. [SHA256SUMS.original](SHA256SUMS.original) retains the
checksums from before the documentation moved. [manifest.json](manifest.json)
describes an earlier inventory of ten reports. The original measurements and
commands are unchanged.
The root [maintenance summary](../2026-10-18-issues-971-979.md) provides the current
entry point and limits. [Acceptance reconciliation](acceptance.md) maps the
approved issue lists to their observed evidence.

[check-okf.py](probes/check-okf.py) records the catalog checks against the
repository layout at the time. [okf-audit.json](okf-audit.json) includes the
baseline findings and the results for that checkout. The script relies on the
historical source revisions and catalog layout. The checksum command above
works with this archive alone.

`task-10-fix1.json` audits all manually assembled check rows and explains the
correction to the initial checker-success receipt. Current `integration-gates.json`
uses the corrected receipts; `observations/task-10-integration-gates-original.json`
preserves the original bytes as historical evidence. The original checker logs are preserved in
`observations/`; they already failed the tuple/list baseline comparison. The fix
normalizes only representation and records the successful 18-source check.
