# Local ITF patch for Quint Connect

This directory contains the source, example, tests and [Apache-2.0
license](LICENSE) from [itf 0.4.0](https://crates.io/crates/itf/0.4.0).
The [upstream revision](https://github.com/informalsystems/itf-rs/tree/801cde96cc8f90aba2a9f46f366c9727d8a930d4)
is recorded in `.cargo_vcs_info.json`. The SHA-256 of the published
`itf-0.4.0.crate` is
`5d620b7b3d17650581da9208d1240baaff4ee33decff1c7782bdb9b4cab71c20`.

Only the [Quint Connect workspace](../../formal/quint/connect/Cargo.toml)
overrides the registry package. Both the harness and `quint-connect` read
ITF traces without the extra Serde field adapters.

## Changes relative to the published crate

- `Cargo.toml` starts from `Cargo.toml.orig`. It disables publication and
  makes `serde_with` optional. The generated manifest, upstream lockfile
  and CI configuration are omitted.
- `src/de.rs` enables the helper module and its exports only with the
  `serde_with` feature. The trace reader and value deserializer stay available.
- `tests/regression.rs` and `tests/sum_types.rs` apply the same condition to
  the six tests that use those adapters and their supporting types.
- `src/de/deserializer.rs` makes the borrowed lifetime on `Unexpected<'_>`
  explicit to match the receiver.
- `README.md` links to this note and the local example fixture.

## Verification and removal

Run both configurations from the repository root. The second command also
checks the original collection, option and result adapters.

```console
cargo test --manifest-path vendor/itf/Cargo.toml --no-default-features
cargo test --manifest-path vendor/itf/Cargo.toml --all-features
```

Standalone tests resolve their own ignored `vendor/itf/Cargo.lock`, which
can include optional dependencies. The harness uses the committed
`formal/quint/connect/Cargo.lock`. Follow the
[dependency policy](../../docs/development/dependencies/policy.md#itf-in-quint-connect)
to check that graph. Remove this override and the workspace exclusion once
the published ITF reader works without pulling in the adapters through
either dependency path.
