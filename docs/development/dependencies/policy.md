# Rust dependency policy

`deny.toml` and the **Rust dependency policy** jobs in
[dependency-audit.yml](../../../.github/workflows/dependency-audit.yml) check licenses
and sources with cargo-deny 0.22.3. Run the same commands locally:

```console
cargo deny --manifest-path Cargo.toml --workspace --all-features --locked --config deny.toml check --deny warnings licenses sources
cargo deny --manifest-path fuzz/Cargo.toml --workspace --all-features --locked --config deny.toml check --deny warnings licenses sources
```

Both lockfiles are checked without updating them. With no target filter, the
graph includes other OS/architecture dependencies, normal/build/dev dependencies
and all features. The first graph includes the math crate, core, pure Python analyzer and CLI; the second
is the separate development-only fuzz harness. The local vendored parser patch
is included in both. These are Cargo graphs, not assertions that every crate
ships in every archive. Python dependencies remain covered by uv audit and are
outside this Rust license policy.

## Dependency updates

Cargo requirements such as `"1.8"` already permit minor and patch updates
through the 1.x series. General 0.x dependencies use explicit ranges such as
`">=0.4, <1"` to permit minor updates as well. Exact versions remain recorded
in each workspace's `Cargo.lock`. Preview candidates in all three workspaces:

```console
cargo update --dry-run
cargo update --manifest-path fuzz/Cargo.toml --dry-run
cargo update --manifest-path formal/quint/connect/Cargo.toml --dry-run
```

Renovate uses the same three-day minimum release age for routine updates to
production and development dependencies. Set `minimumReleaseAge` once at the
top level of `renovate.json`. Keep manager settings
and package rules free of overrides. Apply the same 72-hour wait to manual
updates, including indirect dependencies and CI tools. Check publication
times for the versions in the final diff. Only security fixes can bypass
the wait. Document the advisory and the affected versions in the PR.

Renovate groups routine updates in one PR and schedules them on Mondays from
00:00 to 06:00 Japan time. Standalone lockfile maintenance runs in that window on
the first Monday of each month. GitHub vulnerability alerts can open separate PRs
at any time. Builds and CI use `--locked` to reproduce the committed dependency
graph.

Update the vendored Ruff parser and its exactly pinned companion crates
together so that the parser and analyzer share the same AST types. Retain the
local parser safety changes and update the source revision used in release
SBOMs. Refresh `Cargo.lock`, `fuzz/Cargo.lock` and
`formal/quint/connect/Cargo.lock` together. Run `pytest tests/test_sbom_graph_oracle.py`
to check that all three resolve the Ruff version recorded in release SBOMs.

The version ranges do not widen the license exceptions below. A new resolved
version of `libfuzzer-sys` still requires the corresponding source
review and scoped exception update.

## Optional Chrono dependency in Quint Connect

The [Quint Connect lockfile](../../../formal/quint/connect/Cargo.lock) lists
`chrono` 0.4.46 as an optional dependency of `serde_with` 3.25.0. The
verification harness uses `itf` both directly and through `quint-connect`.
`itf` selects the default features of `serde_with`, leaving `chrono_0_4`
disabled. The CLI and fuzz lockfiles contain no `chrono` package.

Auditing the verification lockfile reports the maintenance warning
[RUSTSEC-2026-0543](https://rustsec.org/advisories/RUSTSEC-2026-0543.html).
Keep the advisory visible and let Cargo manage the lockfile. When updating
the harness or its dependencies, check the active features and reverse
dependencies from the repository root.

```console
cargo tree --locked --manifest-path formal/quint/connect/Cargo.toml --all-features --target all -e features -i serde_with
cargo tree --locked --manifest-path formal/quint/connect/Cargo.toml --all-features --target all -i chrono
```

The second command currently prints an empty tree. If a dependency starts
compiling `chrono`, review the feature that enabled it and the upstream
alternatives. Retire this note when the upstream dependency graph drops it.

## Licenses and sources

Unlisted licenses and unknown registry/git sources fail. The allow-list selects
MIT or Apache-2.0 for dual-licensed dependencies, the LLVM exception where needed,
and the Unicode data licenses. It is based on these dependency graphs rather
than another project's policy. crates.io is the only allowed registry; there
are no git-source exceptions. Local paths are reviewed in repository diffs;
the source check does not prove their origin or safety.

The repository's Elastic-2.0 license is allowed only for `hoimin-core`,
`hoimin-python` and `hoimin-cli` in the 0.16 series and the private `hoimin-fuzz` 0.0.0 harness. The
harness declares the license that already governs repository code. This does
not allow unrelated ELv2 dependencies. `libfuzzer-sys` 0.4.13 has a scoped NCSA
allowance for its bundled libFuzzer. Update these bounded exceptions explicitly
when changing their versions. Private workspace packages are not blanket-skipped.

Warnings fail CI. Unused license exceptions alone are allowed because the same
policy serves two graphs with different roots; ordinary unused licenses and
sources still fail. Do not loosen the global list to resolve a single exception.
Record the crate, version range, upstream license evidence, reason and review
condition next to an exception. cargo-deny success does not fulfill attribution,
redistribution or other license obligations; see [licensing](../../user/about/licensing.md).
Existing cargo-audit remains the vulnerability check. Duplicate crate versions
are not banned here.

## Build script review

[The current inventory](build-scripts.md) lists `custom-build` targets
from locked Cargo metadata for both graphs. It includes platform-specific crates
and development dependencies. On a dependency/feature/toolchain update, regenerate
the list using `cargo metadata --locked --all-features --format-version 1`
(with `--manifest-path fuzz/Cargo.toml` for fuzz), select packages whose target
`kind` contains `custom-build`, sort by name/version and review the diff.
Update the inventory in the same PR. Metadata collection does not execute these
scripts. This policy has no build-script allow-list or custom analyzer.

Review additions/removals and why code execution during build is needed. This
manual inventory does not certify the contents of build scripts, proc macros or
dependencies. A dependency version change still needs upstream review even when
the list of script names is unchanged. Renovate updates use the same checks and
review procedure; SBOM records remain separate release evidence.

The optional Rust `contracts` feature uses repository macros and adds no
third-party contract dependency or MPL-2.0 exception. The October 12 adoption
review and preserved notice describe the removed dependency.
