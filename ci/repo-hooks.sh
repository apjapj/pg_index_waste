#!/usr/bin/env bash
# ci/repo-hooks.sh: pg_index_waste's repository-owned CI steps.
#
# PGREG_MODE=container: the checkout is inside the server's container (ci/in-container.sh), and
# make install has put every version script in place. PGREG_MODE=host: ci/job.sh drives a
# container from the host and copied only the default version script, so setup copies the rest
# (the 0.1.0 script and its update path) and the database checks run through docker exec.
set -uo pipefail
cd "$(dirname "$0")/.."
phase=${1:?usage: repo-hooks.sh setup|checks}
mode=${PGREG_MODE:-container}
if [ "$mode" = host ]; then
    c=${PGREG_CONTAINER:?PGREG_CONTAINER is required in host mode}
    target=(--docker "$c")
else
    target=(--local)
fi
case "$phase" in
    setup)
        if [ "$mode" = host ]; then
            extdir="$(docker exec "$c" pg_config --sharedir)/extension"
            for f in pg_index_waste--*.sql previous/pg_index_waste--*.sql; do
                [ -f "$f" ] || continue
                docker cp "$f" "$c:$extdir/${f##*/}" >/dev/null || exit 1
            done
        fi
        ;;
    checks)
        fail=0
        if [ "$mode" = host ]; then
            # The benchmark calls "$PSQL"; point it at the container through a one-line wrapper.
            wrap=$(mktemp)
            printf '#!/bin/sh\nexec docker exec -i -u postgres "%s" psql "$@"\n' "$c" > "$wrap"
            chmod +x "$wrap"
            PSQL="$wrap" ./scripts/bench-overhead.sh --force --rows=5 --repeat=3 || fail=1
            rm -f "$wrap"
        else
            ./scripts/bench-overhead.sh --force --rows=5 --repeat=3 || fail=1
        fi
        ./scripts/check-docs.sh || fail=1
        ./scripts/check-ci-contract.sh || fail=1
        ./scripts/check-uninstall.sh "${target[@]}" || fail=1
        ./scripts/check-upgrade.sh "${target[@]}" || fail=1
        exit "$fail"
        ;;
    *) echo "repo-hooks: unknown phase $phase" >&2; exit 2 ;;
esac
