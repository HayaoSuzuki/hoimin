#!/usr/bin/env bash
# Run from the repository root after npm ci and the bounded Lean build.
set -euo pipefail

root="$PWD"
graphs="$root/formal/quint/_build/report-graphs"
stats="${1:-$graphs}"
mkdir -p "$graphs" "$stats"
stats="$(cd "$stats" && pwd)"
QUINT_HOME="$(python3 -c 'from tools.verify_quint import quint_home; print(quint_home())')"
export QUINT_HOME
version="$(python3 -c 'from tools.verify_quint import APALACHE_VERSION; print(APALACHE_VERSION)')"
python3 -c 'from tools.verify_quint import install_apalache; install_apalache()'

guard() {
  local name="$1"
  shift
  python3 "$root/formal/HoiminOracle/tools/lean_resource_guard.py" \
    --timeout-seconds 20 --rss-limit-mib 2048 --sample-ms 50 \
    --stats "$stats/report-$name.json" -- "$@"
}

dump_graph() {
  local source="$1" module="$2"
  guard "$module-compile" "$root/formal/quint/node_modules/.bin/quint" compile \
    "$root/formal/quint/$source.qnt" --main="$module" --target=tlaplus \
    --init=init --step=step --invariant=Safety --apalache-version="$version" \
    --verbosity=0 > "$module.tla"
  printf 'INIT q_init\nNEXT q_step\nINVARIANT q_inv\n' > "$module.cfg"
  guard "$module-dump" java -Xmx1G -Xss4m \
    -cp "$QUINT_HOME/apalache-dist-$version/apalache/lib/apalache.jar" \
    tlc2.TLC -deadlock -workers 1 -dump dot,actionlabels "$module.dot" "$module.tla"
}

cd "$graphs"
dump_graph report_publication ReportPublication
dump_graph report_staging_budget ReportStagingBudget
dump_graph report_export ReportExport

cd "$root/formal/HoiminOracle"
guard compare lake exe generate_worker_settlement -- --check-report-graphs "$graphs"
