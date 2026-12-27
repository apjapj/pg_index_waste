#!/usr/bin/env bash
# ci/repo-hooks.sh: pg_index_waste's repository-owned CI steps.
set -uo pipefail
cd "$(dirname "$0")/.."
phase=${1:?usage: repo-hooks.sh setup|checks}
case "$phase" in
    setup) : ;;
    checks)
        fail=0
        ./scripts/bench-overhead.sh --force --rows=5 --repeat=3 || fail=1
        ./scripts/check-docs.sh || fail=1
        ./scripts/check-ci-contract.sh || fail=1
        ./scripts/check-uninstall.sh --local || fail=1
        ./scripts/check-upgrade.sh --local || fail=1
        exit "$fail"
        ;;
    *) echo "repo-hooks: unknown phase $phase" >&2; exit 2 ;;
esac
