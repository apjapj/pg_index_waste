#!/usr/bin/env bash
# check-ci-contract.sh: database-free checks for the CI release gate and version source.
set -euo pipefail
cd "$(dirname "$0")/.."
fail=0
bad() { printf '  FAIL  %s\n' "$1"; fail=1; }
ok()  { printf '  ok    %s\n' "$1"; }

required=(
    scripts/sql/install.sql scripts/sql/uninstall.sql ci/Dockerfile
    scripts/check-docs.sh scripts/check-ci-contract.sh
    test/01_index_waste.sql test/02_duplicates_bloat.sql
    test/03_pgstattuple.sql test/04_command.sql
)
for f in "${required[@]}"; do
    [ -f "$f" ] && ok "$f exists" || bad "$f is missing"
done

want=$(sed -n "s/^default_version *= *'\([^']*\)'/\1/p" pg_index_waste.control)
[ "$want" = "0.1.0" ] && ok "control says 0.1.0" || bad "control version is '$want', expected 0.1.0"
[ -f "pg_index_waste--${want}.sql" ] && ok "the control version has a release script" \
    || bad "pg_index_waste--${want}.sql is missing"

wf=.forgejo/workflows/ci.yml
if [ ! -f "$wf" ]; then
    ok "no CI workflow in this tree (a public release leaves it out); workflow checks skipped"
elif grep -q 'pg: \[15, 16, 17, "19.0"\]' "$wf" \
   && grep -q 'pg-test' "$wf"; then
    ok "the matrix uses 19.0 and the pg-test image"
else
    bad "the matrix is not 19.0/pg-test"
fi
if grep -q 'bench-overhead.sh' ci/repo-hooks.sh \
   && grep -q 'check-defects.sh' ci/in-container.sh; then
    ok "benchmark and defect replay are in CI"
else
    bad "the CI release checks are missing"
fi
if grep -q 'patch' ci/Dockerfile \
   && { [ ! -f "$wf" ] || grep -q 'nodejs patch' "$wf"; }; then
    ok "the defect image and CI prerequisite include patch"
else
    bad "the defect image or CI prerequisite does not include patch"
fi
if grep -q 'pg_index_waste--0.1.0.sql' ci/job.sh \
   || { [ -f "$wf" ] && grep -q 'got" = "0.1.0' "$wf"; }; then
    bad "CI hard-codes the 0.1.0 release file or version"
else
    ok "CI derives the release version from the control file"
fi
if [ "$fail" -eq 0 ]; then echo "CI checks passed"; else echo "CI checks failed"; fi
exit "$fail"
