# Ruff parser crate 0.0.25 source snapshot for hoimin

The parser is copied from [Ruff parser crate 0.0.25](https://github.com/astral-sh/ruff/tree/9c57bfb5156c57d704518ceee4fbbc39545a5ace), commit `9c57bfb5156c57d704518ceee4fbbc39545a5ace`. Its internal crate version is `0.0.25`. Only the parser is vendored because it retains the safety adaptations below. Its aligned AST, trivia, text-size and Unicode dependencies come from crates.io version `0.0.25`; direct Ruff dependencies use exact version requirements. The main, fuzz and Quint Connect lockfiles record registry checksums. The published packages' VCS metadata identifies the same upstream commit.

The parser manifest expands upstream workspace inheritance, omits upstream test/benchmark dependencies, and explicitly lists build input patterns to exclude temporary files from sdists. It is excluded from hoimin workspace membership and has its own workspace boundary. Hoimin's integration tests exercise parsing and recovery; upstream's test harness is not packaged as a standalone suite.

Direct git dependencies were initially tried but Cargo's checkout failed on Windows at a long Ruff linter snapshot filename. Published registry dependencies avoid that checkout entirely. Source distributions retain the patched parser; rebuilding also downloads normal crates.io dependencies under the committed Cargo.lock.

## Local parser changes

- Retain the 0.0.23 behavior of shrinking the token vector after parsing. This releases unused capacity before hoimin builds a Unicode source index for files with large comments.
- Enable the upstream `stacker` feature by default. Preserve a 128 KiB red zone, 1 MiB growth segments, and a stack probe at every recursion checkpoint (zero unchecked recursion entries).
- Guard helper traversals for expression context, pre-3.9 decorators and pattern conversion, plus assignment/delete target validation.
- Preserve iterative `ast_cleanup` for speculative with/match trees, invalid keyword patterns and discarded `as` subpatterns. Hoimin retains post-parse depth-128 rejection and iterative destruction of rejected/partial trees.
- Accept either f-string or t-string middle token during interpolation recovery, retaining the mixed-string crash fix.
- Omit the `GetSize` derives and the matching `get-size` features on the AST and text-size crates. Hoimin does not use Ruff's heap size estimates.
- Check scratch snapshot restoration locally in debug builds. Both the empty and nonempty paths mark the snapshot as restored. Dropping an unrestored snapshot panics unless the thread is already unwinding. Release builds omit the flag and drop check.

These protections are checked by the `analysis_depth` integration suite and `hoimin-python` depth/reclamation tests. Dynamic stack growth is subject to platform support and allocation availability; it is not a total memory bound.

## Source and license verification

The external Ruff packages are unmodified registry releases from the pinned upstream commit. Parser source changes are limited to the adaptations above. The original upstream fixtures under `resources/` predate this refresh and are not a supported test harness; hoimin owns the executable regression suite.

The parser retains the upstream MIT license. External Unicode packages retain their original MIT/Apache and Unicode notices. `ruff_python_parser/LICENSE` combines Ruff's full license/third-party notices with the Unicode notices so the wheel and standalone archive license path also carries the relevant dependency notices.

CI runs workspace formatting/Clippy, standalone parser formatting, and `cargo clippy --locked -p ruff_python_parser --lib --no-deps -- -D warnings`. Release SBOMs identify the vendored parser with this upstream revision and the hoimin source commit, with a pinned reference and digest for this document. External Ruff components retain their captured registry package identities and metadata.
