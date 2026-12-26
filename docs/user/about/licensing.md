# Licensing

Starting with the commit that introduces [LICENSE](../../../LICENSE), hoimin is licensed
under the Elastic License 2.0 (ELv2, SPDX: `Elastic-2.0`). Releases built from
that commit or its descendants use ELv2. This change does not alter permissions
already granted for earlier versions.

You may use hoimin for commercial work, including running it locally or in
internal CI to test your company's software. You may also use it to test a SaaS
product you develop. These uses remain subject to the terms in LICENSE.

Providing third parties with access to a substantial set of hoimin's features
as a hosted or managed service requires separate permission from the licensor.
For example, a service that lets customers upload code or connect repositories
and run hoimin's mutation testing requires that permission, whether the service
is paid or free. Contact the [maintainer](https://github.com/HayaoSuzuki) to
discuss such use.

These examples explain the policy; the full terms in LICENSE govern use.
hoimin is source-available under ELv2, which is not an OSI-approved open-source
license. Third-party components retain their own licenses, including the
[vendored Ruff Python parser](../../../vendor/ruff_python_parser/LICENSE)
and the [Zstandard report codec](../../../licenses/zstandard.txt).

Dependency changes follow the [Rust dependency policy](../../development/dependencies/policy.md).
Its allow-list check does not replace the license terms or redistribution duties.

The optional Rust `contracts` feature uses hoimin's own standard-library macros
under ELv2. The external MPL-2.0 `contracts` crate is no longer a dependency.
The [preserved third-party notice](../../../licenses/contracts-MPL-2.0.txt) and dated
adoption review document its former use.

Python release maintenance uses returns 0.29.0 (BSD-3-Clause) and deal 4.24.6
(MIT) from the locked internal-tooling group. These packages retain their own
distribution notices and are not dependencies of the shipped CLI or wheels.

## Creusot verification dependencies

Hoimin no longer depends on Creusot. The [third-party notice](../../development/work/reports/budget-arithmetic-proofs/creusot-LGPL-2.1-or-later.txt)
and [archived review](../../development/work/reports/2026-10-19-issue-999-creusot-adoption.md)
document the former use of the verifier and its generated proof artifacts.
