# Build script inventory

Observed 2026-12-27 from locked, all-feature, unfiltered Cargo metadata.
Regenerate and review with the [dependency policy](policy.md).
Names/versions identify build targets; their contents have not been certified.

Zstandard adds two build scripts to the main graph. `zstd-safe` selects the
`std` configuration on specific targets. `zstd-sys` compiles the bundled
Zstandard C library in the standard build. The report archive change leaves
the fuzz graph unchanged.

The lockfile refresh updates the `blake3` build script and adds a build
script for `constant_time_eq` in both graphs. Newer Windows support
dependencies remove the older architecture-specific build scripts from
the main graph. The vendored `rstest_macros` build script remains in
the main graph at version 0.29.1.

The December 8 security update moves `serde_json` to 1.0.157 in both graphs.
That update kept the same set of packages with build scripts.

The December 17 refresh adds build scripts for `cpufeatures` and `get-size2`
in both graphs. The main workspace also updates `libsqlite3-sys` to 0.41.0.

The December 21 updates to `cc` and `toml_edit` leave both inventories unchanged.
The Ruff parser refresh moves `ruff_unicode_names2` to 0.0.25 in both graphs.
Its build script, Unicode data and generator source are unchanged from 0.0.24.

The December 26 removal of the proof-only dependencies leaves the main
build-script list unchanged. In the fuzz workspace the removed proc macro
was the only dependency on `uuid`. The fuzz graph therefore drops the
build scripts for `wasm-bindgen` and `wasm-bindgen-shared`.

The December 26 dependency update keeps the same build-script targets.
In both graphs, `libc` adds `qtee` to the recognized target OS values and
`thiserror` keeps its build script unchanged. In the main graph, `rustix`
and `zstd-safe` also keep their scripts unchanged. The `zstd-sys` build
script checks which stack probing flags the C compiler supports and tracks
the entire WebAssembly shim directory. The bundled Zstandard 1.6.0 source
and license notices are unchanged.

Removing `humantime` reduces the main graph by one package. Neither
workspace gains or loses a build script.

Selecting only UUID v4 support removes the `wasm-bindgen` and
`wasm-bindgen-shared` build scripts from the main workspace. Disabling
the unused `proptest` bit-set strategies also removes the `borsh` build
script. The fuzz harness still uses `blake3` and `thiserror` through the
workspace crates, so removing its direct declarations leaves its inventory
unchanged.

The vendored Ruff parser omits unused heap size estimates, removing the
`get-size2` build script from both graphs. Checking scratch snapshots
locally also removes `drop_bomb`, which had no build script.

The CLI now attaches tracing spans directly to futures. Removing
`tracing-attributes` leaves the build-script inventory unchanged.

## main workspace

Graph packages: 157. Normal, build and dev dependencies included.

| Package | Version |
| --- | --- |
| blake3 | 1.8.9 |
| camino | 1.2.6 |
| cap-fs-ext | 4.0.3 |
| cap-primitives | 4.0.3 |
| cap-std | 4.0.3 |
| constant_time_eq | 0.6.2 |
| cpufeatures | 0.3.2 |
| crossbeam-deque | 0.8.8 |
| crossbeam-epoch | 0.9.21 |
| crossbeam-utils | 0.8.23 |
| getrandom | 0.4.4 |
| io-extras | 0.19.1 |
| io-lifetimes | 2.0.4 |
| io-lifetimes | 3.0.2 |
| libc | 0.2.192 |
| libsqlite3-sys | 0.41.0 |
| num-traits | 0.2.19 |
| object | 0.39.1 |
| proc-macro2 | 1.0.107 |
| psm | 0.1.32 |
| quote | 1.0.47 |
| rstest_macros | 0.29.1 |
| ruff_unicode_names2 | 0.0.25 |
| rustix | 1.1.7 |
| rustversion | 1.0.23 |
| serde | 1.0.230 |
| serde_core | 1.0.230 |
| serde_json | 1.0.157 |
| stacker | 0.1.25 |
| thiserror | 2.0.22 |
| valuable | 0.1.1 |
| zmij | 1.0.23 |
| zstd-safe | 8.5.0 |
| zstd-sys | 2.2.1+zstd.1.6.0 |

## fuzz workspace

Graph packages: 76. Normal, build and dev dependencies included.

| Package | Version |
| --- | --- |
| blake3 | 1.8.9 |
| camino | 1.2.6 |
| constant_time_eq | 0.6.2 |
| cpufeatures | 0.3.2 |
| getrandom | 0.4.4 |
| libc | 0.2.192 |
| libfuzzer-sys | 0.4.13 |
| num-traits | 0.2.19 |
| object | 0.39.1 |
| proc-macro2 | 1.0.107 |
| psm | 0.1.32 |
| quote | 1.0.47 |
| ruff_unicode_names2 | 0.0.25 |
| rustversion | 1.0.23 |
| serde | 1.0.230 |
| serde_core | 1.0.230 |
| serde_json | 1.0.157 |
| stacker | 0.1.25 |
| thiserror | 2.0.22 |
| zmij | 1.0.23 |
