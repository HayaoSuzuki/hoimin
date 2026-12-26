# Documentation publication

The documentation site is <https://hayaosuzuki.github.io/hoimin/>. It represents
main, with the source commit shown on each page, rather than a specific release.
The site is published through GitHub Pages by the Documentation workflow.

Current user and maintainer guides, navigation, and theme controls use English.
Historical design, audit, and investigation records retain their original language.

CLI option explanations have one source: Rust doc comments reflected by Clap.
Long shared text lives in the [CLI document fragments](../../../crates/hoimin-cli/docs/).
The [generated CLI reference](../../user/reference/cli.md) publishes the same
sentences as the command help. Edit those inputs and regenerate the reference;
do not maintain another copy of the explanation in the website or usage guide.
See [CLI reference generation](contributing.md#generated-cli-reference).
The site uses the same Material theme, indigo palettes, light/dark toggle, and
hidden secondary sidebar as the [user site](https://hayaosuzuki.github.io/).
Search, code-copy controls, and navigation labels remain in English.

## Where documents belong

Start at the [documentation index](../../index.md). Keep user workflows and
public references separate from contributor procedures and development records.

| Category | Location | Content |
| --- | --- | --- |
| User guides | `docs/user/guides/` | Installation, workflows, configuration and agent integration |
| Public reference | `docs/user/reference/` | Generated CLI help, compatibility and JSON schemas |
| Product and support | `docs/user/about/` | Product principles, licensing and reporting problems |
| Contributor guides | `docs/development/guides/` | Setup, checks, test conventions, documentation and OKF maintenance |
| CI, releases and dependencies | `docs/development/ci/`, `releases/`, `dependencies/` | Maintained development procedures, grouped by responsibility |
| Architecture and performance | `docs/development/architecture/`, `performance/` | Maintained views, performance registry and executable probes |
| Knowledge | `docs/development/knowledge/` | Existing OKF contracts, decisions and evidence summaries |
| Development records | `docs/development/work/<topic>/` | A task's design, plan, reviews and durable evidence |
| Site assets | `docs/assets/` | Explicitly published styles and other site assets |

Name each task directory for its subject, such as `seeded-sampling` or
`mutation-based-fault-localization`. Keep issue numbers and links in the
record. A date can precede the subject for a chronological maintenance entry.

Update the owning page for an existing topic. Add a category directory when its
content needs a separate entry point, and link it from the audience index. Keep
current procedures in guides and link decisions in the knowledge catalog to
their evidence.

Keep each [development record](../work/index.md) self-contained. Store the
measurements and review notes it needs alongside the report. Choose an output
directory outside `target/` for new runs so that `cargo clean` cannot erase
the results. When moving historical records, preserve their scope, revisions,
measurements and original hashes. If you replace a machine-specific path with
`<work-dir>`, document it and update checksums for the published files.

When moving a file, update Markdown links, OKF source resources, generated-file
checks, schema consumers, CI selection and tool defaults that address it. Preserve
recorded source revisions and hashes: a path-only reorganization does not verify
historical claims again.

Published URLs are independent of repository locations. `PUBLICATION_PATHS` in
`tools/docs_site.py` maps reorganized sources to established site paths, and
`mkdocs.yml` addresses those staged publication paths. Keep existing mappings when
moving a published source. New pages without a legacy path use their source path.
The rendering plugin resolves each staged page back to its repository source so
relative links still resolve from the source's actual directory.

Markdown links can also start at the repository root: use
`/docs/user/guides/usage.md` for a document or `/crates/hoimin-cli/src/cli.rs`
for source code. This follows GitHub's repository-root link convention and avoids
counting parent directories when sharing or moving text. The site resolver maps
published documents to their established site URLs and pins other repository
links to the build's source commit. Queries and fragments are preserved.

These source links are distinct from `/hoimin/` URLs, which address the published
site. Raw HTML links still address rendered output paths. Relative Markdown links
remain supported. After decoding a source link, the resolver checks its resolved
target stays inside the repository; emitted local links must stay inside the site.
Removing parent components is an authoring convention, not a substitute for those
boundary checks or a sandbox for untrusted build inputs.

## Regular updates

Edit the existing Markdown in this repository and open a PR. The documentation
check builds the site and checks internal links and anchors. Download the
`documentation-site` artifact from the workflow to review its HTML. Merge the PR
after checks pass; the main workflow publishes automatically. No local deploy
command, separate content repository or publishing token is required.

The lightweight build runs on every PR, merge group and main push. This also
detects removal of source files referenced by the documentation and keeps the
published source commit current. PRs cannot publish, including fork PRs.

## Local build

Use Python 3.14 and uv from the repository root:

```console
uv sync --frozen --only-group docs --no-install-project
uv run --frozen --no-sync python -m tools.docs_site --output site
```

The helper uses a temporary source tree and builds with `mkdocs build --strict`
equivalent settings. It replaces the dedicated `site/` output on each build;
never store hand-written files there. Serve the output with any local static
server to preview it, for example `python -m http.server --directory site 8000`
and open <http://localhost:8000/>. Existing source Markdown is not rewritten.

`tools/docs_site.py` defines the publication allowlist and `mkdocs.yml` defines
navigation. Update both when adding a page. The helper also copies the explicitly
named `docs/assets/stylesheets/extra.css`; adjacent files are not published automatically.
Research, audit and knowledge pages
remain on GitHub, outside site search. Links to excluded sources are checked for
existence and point to the build's source commit on GitHub. External URL
availability is not checked during builds.

Generated HTML also checks local link targets and fragments, including raw HTML
and absolute URLs within this project site. Raw HTML links must address rendered
output paths. Use Markdown links for repository source references so the helper
can rewrite them to revision-pinned GitHub URLs.

## Publication recovery

Run **Documentation → Run workflow → main** to retry a failed deployment.
PRs and non-main manual runs can validate but cannot publish. A failed build does
not replace the published site. Publication runs cancel obsolete runs to prevent
an older build overwriting a newer one.

If repository settings need to be restored, select **Settings → Pages → Build
and deployment → Source → GitHub Actions**. Use the `github-pages` environment
and allow main deployments; any configured environment approval must be completed
before publication. The existing HayaoSuzuki.github.io site is managed independently
and requires no changes.

After a deployment or settings change, check the live landing page, search, usage and resource-limit
sections. For a content problem, correct the Markdown through a PR and merge it.
Historical version switching and rebuilding old release tags are not part of
this main-only site.
