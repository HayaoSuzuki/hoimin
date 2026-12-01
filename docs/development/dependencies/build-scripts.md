# Build script inventory

Observed 2026-12-01 from locked, all-feature, unfiltered Cargo metadata.
Regenerate and review with the [dependency policy](policy.md).
Names/versions identify build targets; their contents have not been certified.

Zstandard adds two build scripts to the main graph. `zstd-safe` selects the
`std` configuration on specific targets. `zstd-sys` compiles the bundled
Zstandard C library in the standard build. The report archive change leaves
the fuzz graph unchanged.

## main workspace

Graph packages: 210. Normal, build and dev dependencies included.

| Package | Version |
| --- | --- |
| blake3 | 1.8.7 |
| borsh | 1.8.1 |
| camino | 1.2.6 |
| cap-fs-ext | 4.0.3 |
| cap-primitives | 4.0.3 |
| cap-std | 4.0.3 |
| crossbeam-deque | 0.8.8 |
| crossbeam-epoch | 0.9.21 |
| crossbeam-utils | 0.8.23 |
| getrandom | 0.4.3 |
| io-extras | 0.19.0 |
| io-lifetimes | 2.0.4 |
| io-lifetimes | 3.0.1 |
| libc | 0.2.191 |
| libsqlite3-sys | 0.40.0 |
| num-traits | 0.2.19 |
| object | 0.39.1 |
| proc-macro2 | 1.0.107 |
| psm | 0.1.32 |
| quote | 1.0.47 |
| rstest_macros | 0.28.0 |
| ruff_unicode_names2 | 0.0.22 |
| rustix | 1.1.6 |
| rustversion | 1.0.23 |
| serde | 1.0.229 |
| serde_core | 1.0.229 |
| serde_json | 1.0.154 |
| stacker | 0.1.25 |
| thiserror | 2.0.21 |
| valuable | 0.1.1 |
| wasm-bindgen | 0.2.130 |
| wasm-bindgen-shared | 0.2.130 |
| windows_aarch64_gnullvm | 0.52.6 |
| windows_aarch64_gnullvm | 0.53.1 |
| windows_aarch64_msvc | 0.52.6 |
| windows_aarch64_msvc | 0.53.1 |
| windows_i686_gnu | 0.52.6 |
| windows_i686_gnu | 0.53.1 |
| windows_i686_gnullvm | 0.52.6 |
| windows_i686_gnullvm | 0.53.1 |
| windows_i686_msvc | 0.52.6 |
| windows_i686_msvc | 0.53.1 |
| windows_x86_64_gnu | 0.52.6 |
| windows_x86_64_gnu | 0.53.1 |
| windows_x86_64_gnullvm | 0.52.6 |
| windows_x86_64_gnullvm | 0.53.1 |
| windows_x86_64_msvc | 0.52.6 |
| windows_x86_64_msvc | 0.53.1 |
| zmij | 1.0.23 |
| zstd-safe | 8.4.0 |
| zstd-sys | 2.2.0+zstd.1.6.0 |

## fuzz workspace

Graph packages: 108. Normal, build and dev dependencies included.

| Package | Version |
| --- | --- |
| blake3 | 1.8.7 |
| camino | 1.2.6 |
| getrandom | 0.4.3 |
| libc | 0.2.191 |
| libfuzzer-sys | 0.4.13 |
| num-traits | 0.2.19 |
| object | 0.39.1 |
| proc-macro2 | 1.0.107 |
| psm | 0.1.32 |
| quote | 1.0.47 |
| ruff_unicode_names2 | 0.0.22 |
| rustversion | 1.0.23 |
| serde | 1.0.229 |
| serde_core | 1.0.229 |
| serde_json | 1.0.154 |
| stacker | 0.1.25 |
| thiserror | 2.0.21 |
| wasm-bindgen | 0.2.130 |
| wasm-bindgen-shared | 0.2.130 |
| zmij | 1.0.23 |
