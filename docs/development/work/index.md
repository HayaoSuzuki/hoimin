# Development records

These records retain the scope, revision, environment and results of individual
tasks. Use the [development guides](../index.md) for maintained procedures and the
[knowledge catalog](../knowledge/index.md) for current explanations and evidence boundaries.

| Category | Records |
| --- | --- |
| Designs | [Original designs](designs/) and the [design catalog](../knowledge/references/design-documents.md) |
| Implementation plans | [Plans](plans/) |
| Reviews | [Reviews](reviews/) |
| Verification and investigations | [Reports](reports/) and the [audit/report catalog](../knowledge/references/audit-documents.md) |
| Code and behavioral audits | [Audits](audits/) |
| Issue and CI maintenance | [Maintenance records](maintenance/) |
| Dated performance evidence | [Measurements](performance/) |
| Documentation reorganization | [Layout and verification plan](documentation-layout/plan.md) |

Keep a task's design, plan, review and durable evidence together in
`docs/development/work/<topic>/`. Name the directory after the subject, as in
[mutation-based fault localization](mutation-based-fault-localization/README.md).
Record issue numbers and links in the documents. Keep reusable conclusions in
the owning guide or knowledge concept.

Keep the report, measurements and supporting files needed to interpret a result
under `docs/`. Run new measurements in a fresh directory outside Cargo's
`target/` so that `cargo clean` leaves them intact. Copy the evidence you intend
to keep into the topic directory and link it from the report.

In archived measurements, `<work-dir>` stands for the original local working
directory. Timings, exit codes and binary hashes retain their recorded values.
Historical source hashes identify the inputs used at the time. Where a file's
paths or links have changed, the archive documents how to check the current
copy separately.
